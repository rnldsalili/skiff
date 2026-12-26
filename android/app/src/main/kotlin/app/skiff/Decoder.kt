package app.skiff

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.util.Log
import android.view.Surface
import org.webrtc.EncodedImage
import org.webrtc.JavaI420Buffer
import org.webrtc.VideoCodecInfo
import org.webrtc.VideoCodecStatus
import org.webrtc.VideoDecoder
import org.webrtc.VideoDecoderFactory
import org.webrtc.VideoFrame
import java.util.concurrent.ConcurrentHashMap
import kotlin.concurrent.thread

/** A decoder of this device. [isFast] is for those in hardware that hold no frames back. */
internal class DecoderChoice(val name: String, val isFast: Boolean, private val supports: (width: Int, height: Int) -> Boolean) {
    fun fits(width: Float, height: Float) = supports(width.toInt(), height.toInt()) || supports(height.toInt(), width.toInt())

    companion object {
        /** How far a picture has to shrink until all of [decoders] can show it 60 times a second. */
        fun limit(decoders: List<DecoderChoice>, width: Float, height: Float): Float =
            if (decoders.isEmpty()) 1f else generateSequence(1f) { it * 0.95f }.takeWhile { it > 0.3f }
                .firstOrNull { scale -> decoders.all { it.fits(width * scale, height * scale) } } ?: 1f

        /** HEVC must not cost sharpness or delay, so it needs a fast decoder that shows as many pixels as the one for H.264. */
        fun hevc(all: List<DecoderChoice>, h264: DecoderChoice?, width: Float, height: Float): DecoderChoice? {
            val scale = limit(listOfNotNull(h264), width, height)
            return all.find { it.isFast && it.fits(width * scale, height * scale) }
        }
    }
}

/** WebRTC's own decoder adds a copy and has no low-latency mode. [onBroken] comes on WebRTC's own thread when HEVC doesn't work here after all. */
class Decoder(private val surface: Surface, private val isHevc: Boolean = false, private val onBroken: () -> Unit = {}) : VideoDecoder {
    private val type = if (isHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
    private var codec: MediaCodec? = null
    private var output: Thread? = null
    private var callback: VideoDecoder.Callback? = null
    private val tags = ConcurrentHashMap<Long, Pair<Int, Long>>() // by time in microseconds
    @Volatile private var failed = false
    @Volatile private var hasShown = false

    override fun getImplementationName() = "Skiff MediaCodec"

    override fun initDecode(settings: VideoDecoder.Settings, callback: VideoDecoder.Callback): VideoCodecStatus {
        this.callback = callback
        return start(settings.width, settings.height)
    }

    private fun start(width: Int, height: Int): VideoCodecStatus = try {
        val choice = if (isHevc) hevc ?: return VideoCodecStatus.ERROR else fast
        val format = MediaFormat.createVideoFormat(type, if (width > 0) width else 1080, if (height > 0) height else 2400).apply { // a first guess: the video itself says
            setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // real time
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2_000_000)
        }
        val codec = choice?.let { MediaCodec.createByCodecName(it.name) } ?: MediaCodec.createDecoderByType(type)
        this.codec = codec
        codec.configure(format, surface, null, 0)
        codec.start()
        failed = false
        output = thread(name = "decoder-output", priority = Thread.MAX_PRIORITY) { drain(codec) }
        VideoCodecStatus.OK
    } catch (e: Exception) {
        Log.e("Skiff", "Decoder did not start", e)
        release()
        if (!isHevc && fast == null) VideoCodecStatus.ERROR else { giveUp(); start(width, height) }
    }

    private fun giveUp() {
        if (!isHevc) { fast = null; return }
        hevc = null
        hevcFailed = true
        onBroken()
    }

    override fun decode(frame: EncodedImage, info: VideoDecoder.DecodeInfo?): VideoCodecStatus {
        val codec = codec ?: return VideoCodecStatus.UNINITIALIZED
        if (failed) return restart(frame)
        return try {
            val index = codec.dequeueInputBuffer(200_000)
            if (index < 0) return restart(frame)
            val size = frame.buffer.remaining()
            codec.getInputBuffer(index)!!.put(frame.buffer)
            val time = frame.captureTimeNs / 1000
            tags[time] = (frame.rotation / 90) to frame.captureTimeNs
            codec.queueInputBuffer(index, 0, size, time, 0)
            VideoCodecStatus.OK
        } catch (e: Exception) {
            Log.e("Skiff", "Decoding failed", e)
            restart(frame)
        }
    }

    /** ERROR makes WebRTC ask the Mac for a complete picture. */
    private fun restart(frame: EncodedImage): VideoCodecStatus {
        release()
        // HEVC that worked gets a second chance, because going back to H.264 takes a new connection.
        if (hasShown && isHevc) hasShown = false else giveUp()
        start(frame.encodedWidth, frame.encodedHeight)
        return VideoCodecStatus.ERROR
    }

    private fun drain(codec: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        val nothing = JavaI420Buffer.allocate(2, 2)
        try {
            while (!Thread.interrupted()) {
                val index = codec.dequeueOutputBuffer(info, -1)
                if (index < 0) continue
                val (tag, captured) = tags.remove(info.presentationTimeUs) ?: (0 to 0L)
                // The surface passes this time on, so its last two bits carry the view tag to the renderer.
                codec.releaseOutputBuffer(index, (System.nanoTime() and 3L.inv()) or tag.toLong())
                hasShown = true
                nothing.retain()
                val frame = VideoFrame(nothing, 0, captured) // only tells WebRTC that the frame is done
                callback?.onDecodedFrame(frame, null, null)
                frame.release()
            }
        } catch (_: InterruptedException) {
        } catch (e: IllegalStateException) { // also thrown when the codec is stopped from outside
            failed = true
        } finally {
            nothing.release()
        }
    }

    override fun release(): VideoCodecStatus {
        output?.interrupt()
        runCatching { codec?.stop() } // ends the wait for the next frame
        output?.join(1000)
        output = null
        codec?.release()
        codec = null
        tags.clear()
        return VideoCodecStatus.OK
    }

    companion object {
        private fun all(type: String) = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { !it.isEncoder && type in it.supportedTypes }.map {
            val abilities = it.getCapabilitiesForType(type)
            val isOpen = !abilities.isFeatureRequired(MediaCodecInfo.CodecCapabilities.FEATURE_SecurePlayback)
            DecoderChoice(it.name, it.isHardwareAccelerated && isOpen && abilities.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) { width, height ->
                abilities.videoCapabilities?.run { areSizeAndRateSupported(width / widthAlignment * widthAlignment, height / heightAlignment * heightAlignment, 60.0) } ?: true
            }
        }

        private val h264 = all(MediaFormat.MIMETYPE_VIDEO_AVC)
        /** Some chips have a separate decoder that holds no frames back, which Android doesn't choose by itself. Null if there is none, or once it failed. */
        @Volatile internal var fast = h264.find { it.isFast }
        /** Null if this device had better get H.264. */
        @Volatile internal var hevc: DecoderChoice? = null
        @Volatile private var hevcFailed = false // for as long as the app runs, so that it isn't tried again and again

        fun prepare(width: Float, height: Float) {
            hevc = if (hevcFailed) null else DecoderChoice.hevc(all(MediaFormat.MIMETYPE_VIDEO_HEVC), fast ?: h264.firstOrNull(), width, height)
        }

        fun limit(width: Float, height: Float): Float = DecoderChoice.limit(listOfNotNull(fast ?: h264.firstOrNull(), hevc), width, height)
    }

    class Factory(private val surface: Surface, private val onBroken: () -> Unit) : VideoDecoderFactory {
        override fun createDecoder(info: VideoCodecInfo) = Decoder(surface, info.name == HEVC.name, onBroken)
        override fun getSupportedCodecs() = if (hevc != null) arrayOf(HEVC, H264) else arrayOf(H264)
    }
}

private val HEVC = VideoCodecInfo("H265", mapOf("profile-id" to "1", "tier-flag" to "0", "level-id" to "156", "tx-mode" to "SRST"), emptyList())
private val H264 = VideoCodecInfo("H264", mapOf("profile-level-id" to "640c34", "packetization-mode" to "1", "level-asymmetry-allowed" to "1"), emptyList())
