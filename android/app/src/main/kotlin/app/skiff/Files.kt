package app.skiff

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.provider.OpenableColumns
import androidx.core.content.IntentCompat
import org.json.JSONObject
import java.io.IOException
import java.io.InputStream
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** What another app handed over through the Share menu, or what the user picked in Skiff itself. Only once [isAgreed] may it leave without asking. */
class Shared(val files: List<Uri>, val text: String?, val isAgreed: Boolean = false) {
    val title get() = if (text != null) "your text" else if (files.size == 1) "your file" else "your ${files.size} files"
    fun agreed() = Shared(files, text, isAgreed = true)

    companion object {
        fun from(intent: Intent): Shared? {
            val files = when (intent.action) {
                Intent.ACTION_SEND -> listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
                Intent.ACTION_SEND_MULTIPLE -> IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
                else -> return null
            }.filter { it.scheme == ContentResolver.SCHEME_CONTENT } // a file: path could point into this app's own storage
            val text = if (files.isEmpty()) intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.ifBlank { null } else null
            return if (files.isEmpty() && text == null) null else Shared(files, text)
        }
    }
}

/** Something the user can read and act on. */
class Problem(text: String) : IOException(text)

/** Sends one file at a time: a line that names it, its pieces, a line that ends it. Then the Mac answers. Runs on its own thread. */
class FileSender(private val send: (bytes: ByteArray, isPiece: Boolean) -> Boolean, private val waiting: () -> Long) {
    private val answers = LinkedBlockingQueue<JSONObject>()
    @Volatile private var isCancelled = false

    fun answer(message: JSONObject) = answers.put(message)
    fun lost() = answers.put(JSONObject().put("k", "failed").put("why", LOST))
    fun cancel() { isCancelled = true }

    /** Returns the name the file got on the Mac. */
    fun send(name: String, size: Long, file: InputStream, onSent: (Long) -> Unit = {}): String {
        answers.clear()
        push(JSONObject().put("k", "file").put("name", name).put("size", size).toString().toByteArray(), false)
        val piece = ByteArray(PIECE)
        var sent = 0L
        while (true) {
            answers.poll()?.let { return result(it) } // the Mac gave up early, for example because its disk is full
            if (isCancelled) push(CANCEL, false)
            stopIfCancelled()
            if (waiting() > ROOM) { Thread.sleep(5); continue }
            val count = try { file.read(piece) } catch (e: IOException) { push(CANCEL, false); throw e }
            if (count < 0) break
            push(piece.copyOf(count), true)
            sent += count
            onSent(sent)
        }
        push(END, false)
        return result(answers.poll(60, TimeUnit.SECONDS) ?: throw Problem("Your Mac didn't say that it arrived. Look in its Downloads folder."))
    }

    /** A file's name and size. The size that apps list can be wrong, so it comes from the file itself, by counting if need be. */
    fun describe(files: ContentResolver, uri: Uri): Pair<String, Long> {
        val name = files.query(uri, null, null, null, null)?.use { row ->
            row.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 && row.moveToFirst() }?.let(row::getString)
        }
        val size = files.openAssetFileDescriptor(uri, "r")?.use { source ->
            source.length.takeIf { it >= 0 } ?: source.createInputStream().use { file ->
                val piece = ByteArray(PIECE)
                generateSequence { stopIfCancelled(); file.read(piece).takeIf { it >= 0 } }.sumOf(Int::toLong)
            }
        }
        return (name ?: uri.lastPathSegment ?: "File") to (size ?: throw IOException("Nothing to open"))
    }

    private fun stopIfCancelled() { if (isCancelled) throw Problem("Sending was cancelled.") }

    private fun push(bytes: ByteArray, isPiece: Boolean) { if (!send(bytes, isPiece)) throw Problem(LOST) }

    private fun result(answer: JSONObject): String {
        if (answer.optString("k") != "saved") throw Problem(answer.optString("why").ifEmpty { "Your Mac couldn't save the file. Try again." })
        return answer.optString("name")
    }

    companion object {
        const val PIECE = 16384
        private const val ROOM = 262_144L - PIECE
        private const val LOST = "The connection was lost. Try again once you're connected."
        private val END = "{\"k\":\"end\"}".toByteArray()
        private val CANCEL = "{\"k\":\"cancel\"}".toByteArray()

        fun open(files: ContentResolver, uri: Uri) = files.openInputStream(uri) ?: throw IOException("Nothing to open")
    }
}
