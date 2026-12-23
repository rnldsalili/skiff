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

/** Decodes straight to our own surface in low-latency mode. WebRTC's decoder adds a copy and offers no such mode. */
class Decoder(private val surface: Surface) : VideoDecoder {
    private var codec: MediaCodec? = null
    private var output: Thread? = null
    private var callback: VideoDecoder.Callback? = null
    private val tags = ConcurrentHashMap<Long, Pair<Int, Long>>() // by time in microseconds
    @Volatile private var failed = false

    override fun getImplementationName() = "Skiff MediaCodec"

    override fun initDecode(settings: VideoDecoder.Settings, callback: VideoDecoder.Callback): VideoCodecStatus {
        this.callback = callback
        return start(settings.width, settings.height)
    }

    private fun start(width: Int, height: Int): VideoCodecStatus = try {
        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, if (width > 0) width else 1080, if (height > 0) height else 2400).apply { // only a first guess: the video itself says
            setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // real time
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 2_000_000)
        }
        val codec = fast?.let { MediaCodec.createByCodecName(it.name) } ?: MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        this.codec = codec
        codec.configure(format, surface, null, 0)
        codec.start()
        failed = false
        output = thread(name = "decoder-output", priority = Thread.MAX_PRIORITY) { drain(codec) }
        VideoCodecStatus.OK
    } catch (e: Exception) {
        Log.e("Skiff", "Decoder did not start", e)
        release()
        if (fast == null) VideoCodecStatus.ERROR else { fast = null; start(width, height) }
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
        fast = null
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
        private val all = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { !it.isEncoder && MediaFormat.MIMETYPE_VIDEO_AVC in it.supportedTypes }
        /** Some chips have a separate decoder that holds no frames back, but Android doesn't choose it by itself. Null if there is none, or once it failed. */
        @Volatile internal var fast = all.find {
            val abilities = it.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
            it.isHardwareAccelerated && abilities.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency) && !abilities.isFeatureRequired(MediaCodecInfo.CodecCapabilities.FEATURE_SecurePlayback)
        }

        /** How far a picture must shrink for this device to decode it at full speed. Cheap tablets often have more pixels than their decoder takes. */
        fun limit(width: Float, height: Float): Float {
            val video = (fast ?: all.firstOrNull())?.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)?.videoCapabilities ?: return 1f
            fun fits(w: Float, h: Float) =
                video.areSizeAndRateSupported(w.toInt() / video.widthAlignment * video.widthAlignment, h.toInt() / video.heightAlignment * video.heightAlignment, 60.0)
            return generateSequence(1f) { it * 0.95f }.takeWhile { it > 0.3f }
                .firstOrNull { fits(width * it, height * it) || fits(height * it, width * it) } ?: 1f
        }
    }

    class Factory(private val surface: Surface) : VideoDecoderFactory {
        override fun createDecoder(info: VideoCodecInfo) = Decoder(surface)
        override fun getSupportedCodecs() = arrayOf(
            VideoCodecInfo("H264", mapOf("profile-level-id" to "640c34", "packetization-mode" to "1", "level-asymmetry-allowed" to "1"), emptyList()),
        )
    }
}
