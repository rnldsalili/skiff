package app.skiff

import android.content.ContentProvider
import android.content.ContentResolver
import android.content.ContentValues
import android.content.pm.ProviderInfo
import android.database.MatrixCursor
import android.graphics.SurfaceTexture
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.OpenableColumns
import android.view.Surface
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.webrtc.EncodedImage
import org.webrtc.MediaConstraints
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.VideoCodecStatus
import org.webrtc.VideoDecoder
import java.io.File
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class OddFiles : ContentProvider() {
    override fun onCreate() = true
    override fun query(uri: Uri, columns: Array<out String>?, filter: String?, values: Array<out String>?, order: String?) =
        MatrixCursor(arrayOf("_id", OpenableColumns.SIZE, OpenableColumns.DISPLAY_NAME)).apply { addRow(arrayOf(7L, 0L, "Report.pdf")) }

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        val bytes = ByteArray(40_000)
        if (uri.lastPathSegment == "saved") return ParcelFileDescriptor.open(File(context!!.cacheDir, "odd").apply { writeBytes(bytes) }, ParcelFileDescriptor.MODE_READ_ONLY)
        return openPipeHelper(uri, "application/pdf", null, bytes) { out, _, _, _, all -> ParcelFileDescriptor.AutoCloseOutputStream(out).use { it.write(all) } }
    }

    override fun getType(uri: Uri) = "application/pdf"
    override fun insert(uri: Uri, values: ContentValues?) = null
    override fun delete(uri: Uri, filter: String?, values: Array<out String>?) = 0
    override fun update(uri: Uri, new: ContentValues?, filter: String?, values: Array<out String>?) = 0
}

@RunWith(AndroidJUnit4::class)
class FilesTest {
    private val files = OddFiles().apply { attachInfo(InstrumentationRegistry.getInstrumentation().targetContext, ProviderInfo().apply { authority = "odd" }) }
    private fun describe(kind: String) = FileSender({ _, _ -> true }, { 0 }).describe(ContentResolver.wrap(files), Uri.parse("content://odd/$kind"))

    @Test fun aSavedFileTellsItsOwnSize() = assertEquals("Report.pdf" to 40_000L, describe("saved"))
    @Test fun aStreamIsCounted() = assertEquals("Report.pdf" to 40_000L, describe("stream"))
}

@RunWith(AndroidJUnit4::class)
class MediaTest {
    private val unfit = DecoderChoice(named(MediaFormat.MIMETYPE_AUDIO_AAC), true) { _, _ -> true }
    private fun named(type: String) = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.first { !it.isEncoder && type in it.supportedTypes }.name

    private fun video(type: String): List<ByteArray> {
        val codec = MediaCodec.createEncoderByType(type)
        codec.configure(MediaFormat.createVideoFormat(type, 320, 240).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatYUV420Flexible)
            setInteger(MediaFormat.KEY_BIT_RATE, 500_000); setInteger(MediaFormat.KEY_FRAME_RATE, 30); setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
        }, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
        for (n in 0 until 5) codec.queueInputBuffer(codec.dequeueInputBuffer(-1), 0, 320 * 240 * 3 / 2, n * 33_000L, if (n == 4) MediaCodec.BUFFER_FLAG_END_OF_STREAM else 0)
        val info = MediaCodec.BufferInfo()
        val pieces = mutableListOf<ByteArray>()
        while (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM == 0) {
            val index = codec.dequeueOutputBuffer(info, 1_000_000)
            if (index < 0) continue
            if (info.size > 0) pieces += ByteArray(info.size).also { codec.getOutputBuffer(index)!!.apply { position(info.offset) }.get(it) }
            codec.releaseOutputBuffer(index, false)
        }
        codec.release()
        return pieces
    }

    private fun images(type: String) = video(type).mapIndexed { n, piece ->
        EncodedImage.builder().setBuffer(ByteBuffer.allocateDirect(piece.size).put(piece).apply { flip() }, null).setEncodedWidth(320).setEncodedHeight(240)
            .setCaptureTimeNs(n * 33_000_000L).setFrameType(EncodedImage.FrameType.VideoFrameKey).createEncodedImage()
    }

    @Test fun hevcIsShownAndGivenUpOnceItFails() {
        System.loadLibrary("jingle_peerconnection_so")
        Decoder.hevc = DecoderChoice(named(MediaFormat.MIMETYPE_VIDEO_HEVC), true) { _, _ -> true }
        val broken = AtomicInteger()
        val factory = Decoder.Factory(Surface(SurfaceTexture(false))) { broken.incrementAndGet() }
        val offered = factory.supportedCodecs
        assertEquals(listOf("H265", "H264"), offered.map { it.name })
        val good = factory.createDecoder(offered[0])
        val arrived = CountDownLatch(1)
        assertEquals(VideoCodecStatus.OK, good.initDecode(VideoDecoder.Settings(1, 320, 240)) { _, _, _ -> arrived.countDown() })
        for (image in images(MediaFormat.MIMETYPE_VIDEO_HEVC)) assertEquals(VideoCodecStatus.OK, good.decode(image, null))
        assertTrue(arrived.await(5, TimeUnit.SECONDS))
        good.release()
        assertEquals(0, broken.get())

        Decoder.hevc = unfit
        assertEquals(VideoCodecStatus.ERROR, factory.createDecoder(offered[0]).initDecode(VideoDecoder.Settings(1, 320, 240)) { _, _, _ -> })
        assertEquals(1, broken.get())
        assertEquals(listOf("H264"), factory.supportedCodecs.map { it.name })
        Decoder.prepare(1080f, 2400f)
        assertNull("not again while the app runs", Decoder.hevc)
    }

    /** What this device answers to a Mac that offers both. */
    private fun answer(factory: PeerConnectionFactory): List<String> {
        val done = CountDownLatch(1)
        var text = ""
        val offer = listOf("v=0", "o=- 1 2 IN IP4 127.0.0.1", "s=-", "t=0 0", "a=group:BUNDLE 0", "m=video 9 UDP/TLS/RTP/SAVPF 96 98", "c=IN IP4 0.0.0.0", "a=rtcp:9 IN IP4 0.0.0.0",
            "a=ice-ufrag:abcd", "a=ice-pwd:abcdefghijklmnopqrstuvwx", "a=fingerprint:sha-256 " + List(32) { "AB" }.joinToString(":"), "a=setup:actpass", "a=mid:0", "a=sendonly", "a=rtcp-mux",
            "a=rtpmap:96 H265/90000", "a=fmtp:96 level-id=156;profile-id=1;tier-flag=0;tx-mode=SRST", "a=rtpmap:98 H264/90000", "a=fmtp:98 level-asymmetry-allowed=1;packetization-mode=1;profile-level-id=640c34", "a=ssrc:1 cname:a", "")
        val peer = factory.createPeerConnection(PeerConnection.RTCConfiguration(emptyList()).apply { sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN }, Proxy.newProxyInstance(javaClass.classLoader, arrayOf(PeerConnection.Observer::class.java)) { _, _, _ -> null } as PeerConnection.Observer)!!
        open class Step : SdpObserver {
            override fun onCreateSuccess(description: SessionDescription) { text = description.description; done.countDown() }
            override fun onSetSuccess() {}
            override fun onCreateFailure(error: String) { text = error; done.countDown() }
            override fun onSetFailure(error: String) { text = error; done.countDown() }
        }
        peer.setRemoteDescription(object : Step() { override fun onSetSuccess() = peer.createAnswer(Step(), MediaConstraints()) }, SessionDescription(SessionDescription.Type.OFFER, offer.joinToString("\r\n")))
        assertTrue(done.await(5, TimeUnit.SECONDS))
        peer.dispose()
        return Regex("a=rtpmap:\\d+ (\\w+)/").findAll(text).map { it.groupValues[1] }.toList().ifEmpty { listOf(text) }
    }

    @Test fun theNextAnswerLeavesOutHevcThatFailed() {
        PeerConnectionFactory.initialize(PeerConnectionFactory.InitializationOptions.builder(InstrumentationRegistry.getInstrumentation().targetContext).createInitializationOptions())
        Decoder.hevc = DecoderChoice(named(MediaFormat.MIMETYPE_VIDEO_HEVC), true) { _, _ -> true }
        val factory = PeerConnectionFactory.builder().setVideoDecoderFactory(Decoder.Factory(Surface(SurfaceTexture(false))) {}).createPeerConnectionFactory()
        assertEquals(listOf("H265", "H264"), answer(factory))
        Decoder.hevc = null
        assertEquals(listOf("H264"), answer(factory))
        factory.dispose()
    }

    @Test fun theUsualDecoderStepsInAndLetsGoAtOnce() {
        System.loadLibrary("jingle_peerconnection_so")
        Decoder.fast = unfit
        val decoder = Decoder(Surface(SurfaceTexture(false)))
        val arrived = CountDownLatch(1)
        assertEquals(VideoCodecStatus.OK, decoder.initDecode(VideoDecoder.Settings(1, 320, 240)) { _, _, _ -> arrived.countDown() })
        assertNull(Decoder.fast)
        for (image in images(MediaFormat.MIMETYPE_VIDEO_AVC)) assertEquals(VideoCodecStatus.OK, decoder.decode(image, null))
        assertTrue(arrived.await(5, TimeUnit.SECONDS))
        SystemClock.sleep(200) // now it waits for a frame that never comes
        val from = SystemClock.uptimeMillis()
        decoder.release()
        assertTrue(SystemClock.uptimeMillis() - from < 500)
        assertTrue(Thread.getAllStackTraces().keys.none { it.name == "decoder-output" })
    }

    @Test fun soundSleepsWhileTheMacIsSilent() {
        val speaker = Speaker()
        val player = Thread.getAllStackTraces().keys.first { it.name == "sound" }
        fun put(from: Int) = repeat(5) { speaker.put(ByteBuffer.allocate(7).putInt(from + it).put(PacketOrder.SILENCE).array()) }
        for (from in listOf(0, 5)) {
            put(from)
            SystemClock.sleep(1000)
            assertEquals("until the next packet, without a time limit", Thread.State.WAITING, player.state)
        }
        speaker.close()
        player.join(1000)
        assertTrue(!player.isAlive)
    }
}
