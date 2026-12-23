package app.skiff

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Process
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.TreeMap
import kotlin.concurrent.thread

/** Puts sound packets back in order. Holds the first few back so that small delays stay unheard, and drops what comes too late. */
class PacketOrder {
    private val waiting = TreeMap<Int, ByteArray>()
    private var last: Int? = null
    private var silent = 0
    private var isFilling = true

    fun put(message: ByteArray) {
        if (message.size <= 4) return
        val number = ByteBuffer.wrap(message).int
        val step = number - (last ?: (number - 1))
        if (step <= -RESTART) { waiting.clear(); last = null; isFilling = true } // the Mac started counting again
        else if (step <= 0) return
        waiting[number] = message.copyOfRange(4, message.size)
        if (waiting.size <= MOST) return
        while (waiting.size > HELD) waiting.pollFirstEntry() // catch up, so that sound never falls behind the picture
        last = waiting.firstKey() - 1
    }

    /** The next packet to play, [SILENCE] in place of a lost one so that the rest stays on time, or null while there are too few. */
    fun take(): ByteArray? {
        if (isFilling && waiting.size < HELD) return null
        val number = waiting.firstEntry()?.key ?: return null
        isFilling = false
        val before = last ?: (number - 1)
        if (number - before > 1 && silent < HELD) { silent++; last = before + 1; return SILENCE }
        silent = 0
        last = number
        return waiting.remove(number)
    }

    /** Playing ran dry, so it holds a few back again. */
    fun refill() { isFilling = true }

    companion object {
        /** 20 ms of nothing, as Opus. */
        val SILENCE = byteArrayOf(0xFC.toByte(), 0xFF.toByte(), 0xFE.toByte())
        private const val HELD = 3; private const val MOST = 10; private const val RESTART = 250 // packets of 20 ms
    }
}

/** Plays the Mac's sound until it is closed. */
class Speaker {
    @Volatile var isMuted = false
    private val order = PacketOrder()
    private val lock = Object()
    private val player = thread(name = "sound") {
        Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
        try { play() } catch (_: InterruptedException) {} catch (e: Exception) { Log.e("Skiff", "Sound stopped", e) }
    }

    fun put(message: ByteArray) = synchronized(lock) { order.put(message); lock.notify() }
    fun close() = player.interrupt()

    private fun next(): ByteArray = synchronized(lock) {
        val since = System.nanoTime()
        while (true) {
            order.take()?.let { return it }
            if (System.nanoTime() - since < BUFFER * 1_000_000L) lock.wait(BUFFER) else { order.refill(); lock.wait() } // a silent Mac sends nothing
        }
        @Suppress("UNREACHABLE_CODE") ByteArray(0)
    }

    private fun play() {
        val codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        val track = AudioTrack.Builder()
            .setAudioAttributes(KIND)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(RATE).setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_OUT_STEREO).build())
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .setBufferSizeInBytes(maxOf(AudioTrack.getMinBufferSize(RATE, AudioFormat.CHANNEL_OUT_STEREO, AudioFormat.ENCODING_PCM_16BIT), RATE / 1000 * BUFFER.toInt() * 4))
            .build()
        try {
            codec.configure(MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, RATE, 2).apply {
                setByteBuffer("csd-0", HEAD)
                for (name in listOf("csd-1", "csd-2")) setByteBuffer(name, ByteBuffer.allocate(8)) // skip nothing at the start
            }, null, null, 0)
            codec.start()
            track.play()
            val info = MediaCodec.BufferInfo()
            var time = 0L
            while (!Thread.interrupted()) {
                val packet = next()
                val input = codec.dequeueInputBuffer(20_000)
                if (input >= 0) {
                    codec.getInputBuffer(input)!!.put(packet)
                    codec.queueInputBuffer(input, 0, packet.size, time, 0)
                    time += 20_000
                }
                while (true) {
                    val output = codec.dequeueOutputBuffer(info, 0)
                    if (output == MediaCodec.INFO_TRY_AGAIN_LATER) break
                    if (output < 0) continue
                    val sound = codec.getOutputBuffer(output)!!
                    sound.position(info.offset).limit(info.offset + info.size)
                    track.setVolume(if (isMuted) 0f else 1f)
                    track.write(sound, info.size, AudioTrack.WRITE_BLOCKING) // sets the pace
                    codec.releaseOutputBuffer(output, false)
                }
            }
        } finally {
            codec.release()
            track.release()
        }
    }

    companion object {
        val KIND: AudioAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build()
        private const val RATE = 48000
        private const val BUFFER = 40L // ms
        /** The header an Opus file would start with, which Android's decoder insists on: version 1, two channels, nothing to skip. */
        private val HEAD: ByteBuffer get() = ByteBuffer.allocate(19).order(ByteOrder.LITTLE_ENDIAN).put("OpusHead".toByteArray()).put(1).put(2).putShort(0).putInt(RATE).putShort(0).put(0).apply { flip() }
    }
}
