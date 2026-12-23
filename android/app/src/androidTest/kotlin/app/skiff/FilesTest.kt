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
import org.webrtc.VideoCodecStatus
import org.webrtc.VideoDecoder
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** An app that lists every size as 0, and its columns in an order of its own. */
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

/** Uses this device's own codecs. */
@RunWith(AndroidJUnit4::class)
class MediaTest {
    /** A few black pictures as H.264. */
    private fun video(): List<ByteArray> {
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        codec.configure(MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 320, 240).apply {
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

    @Test fun theUsualDecoderStepsInAndLetsGoAtOnce() {
        System.loadLibrary("jingle_peerconnection_so")
        Decoder.fast = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.first { !it.isEncoder && MediaFormat.MIMETYPE_AUDIO_AAC in it.supportedTypes } // it can't decode video
        val decoder = Decoder(Surface(SurfaceTexture(false)))
        val arrived = CountDownLatch(1)
        assertEquals(VideoCodecStatus.OK, decoder.initDecode(VideoDecoder.Settings(1, 320, 240)) { _, _, _ -> arrived.countDown() })
        assertNull(Decoder.fast)
        for ((n, piece) in video().withIndex()) {
            val image = EncodedImage.builder().setBuffer(ByteBuffer.allocateDirect(piece.size).put(piece).apply { flip() }, null).setEncodedWidth(320).setEncodedHeight(240)
                .setCaptureTimeNs(n * 33_000_000L).setFrameType(EncodedImage.FrameType.VideoFrameKey).createEncodedImage()
            assertEquals(VideoCodecStatus.OK, decoder.decode(image, null))
        }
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
