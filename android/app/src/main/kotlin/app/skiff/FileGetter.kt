package app.skiff

import org.json.JSONObject
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.TimeUnit

/** Where a file from the Mac goes. Nobody else sees it before [finish]. */
interface Place {
    fun add(bytes: ByteArray)
    /** Lets go of the file, which goes on with the next [add]. */
    fun pause()
    /** Returns the address to open it by. */
    fun finish(): String
    fun discard()
}

/** One file on its way from the Mac. It keeps what has arrived, so that it can go on after a lost connection. */
class Incoming(val path: String, val name: String, val isToOpen: Boolean, private val newPlace: (size: Long) -> Place) {
    private var place: Place? = null
    private var version: String? = null
    private val digest = MessageDigest.getInstance("SHA-256")
    private var got = 0L
    private var size = 0L
    val percent get() = if (size > 0) (got * 100 / size).toInt() else 0

    fun request(id: Int): JSONObject = JSONObject().put("k", "get").put("id", id).put("path", path).putOpt("v", version).put("from", got)

    fun begin(answer: JSONObject) {
        val from = answer.getLong("from")
        if (from != got || answer.getString("v") != version) {
            discard()
            if (from != 0L) throw Problem(DAMAGED)
        }
        version = answer.getString("v")
        size = answer.getLong("size")
        if (place == null) place = newPlace(size)
    }

    fun add(bytes: ByteArray) {
        val place = place ?: return
        if (got + bytes.size > size) throw Problem(DAMAGED)
        place.add(bytes)
        digest.update(bytes)
        got += bytes.size
    }

    fun finish(hash: String): String {
        val place = place
        if (place == null || got != size || digest.digest().joinToString("") { "%02x".format(it) } != hash) throw Problem(DAMAGED)
        return place.finish()
    }

    fun pause() { runCatching { place?.pause() } }

    fun discard() {
        runCatching { place?.discard() }
        place = null
        version = null
        got = 0
        digest.reset()
    }

    private companion object { const val DAMAGED = "It didn't arrive in one piece. Try again." }
}

/** The end of the channel "browse" on this side. Everything here happens on one thread of its own. */
class FileGetter(private val send: (bytes: ByteArray, isBinary: Boolean) -> Boolean, private val listener: Listener) {
    interface Listener {
        /** An answer about a folder. */
        fun onFolder(answer: JSONObject)
        fun onProgress(file: Incoming, number: Int, count: Int, isInCloud: Boolean)
        fun onArrived(file: Incoming, address: String)
        fun onDone(arrived: Int, count: Int, last: String, problem: String?)
    }

    private val actor = Executors.newSingleThreadExecutor { Thread(it, "getter") }
    private val waiting = ArrayDeque<Incoming>()
    private var isConnected = false
    private var total = 0L // on this connection
    private var current = 0 // the request that is underway, or 0
    private var ids = 0
    private var count = 0
    private var arrived = 0
    private var percent = -1
    private var problem: String? = null
    private var last = ""

    private fun act(body: () -> Unit) { try { actor.execute(body) } catch (_: RejectedExecutionException) {} }

    fun connected() = act { isConnected = true; total = 0; next() }

    fun lost() = act {
        isConnected = false
        current = 0
        waiting.firstOrNull()?.pause()
    }

    fun get(files: List<Incoming>) = act {
        waiting += files
        count += files.size
        if (current == 0) next()
    }

    fun cancel() = act {
        say(JSONObject().put("k", "stop").put("id", current))
        waiting.forEach(Incoming::discard)
        waiting.clear()
        problem = if (count == 1) "The file was cancelled." else "The rest was cancelled."
        done()
    }

    /** Returns what hasn't arrived yet, unless the user [isDone]. */
    fun close(isDone: Boolean): List<Incoming> {
        val left = actor.submit<List<Incoming>> {
            isConnected = false
            current = 0
            waiting.toList().onEach { if (isDone) it.discard() else it.pause() }
        }
        actor.shutdown()
        return if (isDone) emptyList() else runCatching { left.get(2, TimeUnit.SECONDS) }.getOrDefault(emptyList())
    }

    fun take(bytes: ByteArray, isBinary: Boolean) = act {
        if (isBinary) {
            total += bytes.size
            if (current != 0) attempt { waiting.first().run { add(bytes); if (percent != this@FileGetter.percent) tell() } }
            send(ByteBuffer.allocate(8).putLong(total).array(), true)
        } else {
            val answer = JSONObject(String(bytes))
            val id = answer.optInt("id")
            if (id < 0) listener.onFolder(answer) else if (id == current && id != 0) attempt { heard(answer) }
        }
    }

    /** Requests about folders have negative numbers. */
    fun ask(request: JSONObject) = act { say(request) }

    private fun say(message: JSONObject) = send(message.toString().toByteArray(), false)

    private fun next() {
        current = 0
        val file = waiting.firstOrNull() ?: return done()
        if (!isConnected) return
        current = ++ids
        tell()
        say(file.request(current))
    }

    private fun tell(isInCloud: Boolean = false) {
        val file = waiting.first()
        percent = file.percent
        listener.onProgress(file, count - waiting.size + 1, count, isInCloud)
    }

    private fun heard(answer: JSONObject) {
        val file = waiting.first()
        when (answer.optString("k")) {
            "cloud" -> tell(isInCloud = true)
            "file" -> { file.begin(answer); tell() }
            "end" -> {
                listener.onArrived(file, file.finish(answer.getString("hash")))
                arrived++
                last = file.name
                waiting.removeFirst()
                next()
            }
            "failed" -> throw Problem(answer.optString("why"))
        }
    }

    /** One file that can't be had doesn't keep the others from coming. */
    private fun attempt(body: () -> Unit) {
        try { body() } catch (e: Exception) {
            say(JSONObject().put("k", "stop").put("id", current))
            val file = waiting.removeFirst()
            file.discard()
            val why = (e as? Problem)?.message ?: if (e is IOException || e is SecurityException || e is IllegalStateException) "It couldn't be saved here." else "Something went wrong. Try again."
            if (problem == null) problem = "“${shownName(file.name)}”: $why"
            next()
        }
    }

    private fun done() {
        current = 0
        if (count > 0) listener.onDone(arrived, count, last, problem)
        count = 0; arrived = 0; percent = -1; problem = null; last = ""
    }
}

private val HIDDEN = setOf(CharCategory.CONTROL, CharCategory.FORMAT, CharCategory.LINE_SEPARATOR, CharCategory.PARAGRAPH_SEPARATOR, CharCategory.PRIVATE_USE, CharCategory.UNASSIGNED)

/** Without characters that nobody sees or that turn the name around. The Mac keeps a slash as a colon. */
fun shownName(name: String) = name.filter { it.category !in HIDDEN }.replace(':', '/').ifBlank { "Without a name" }

/** The Mac chose this name, so here it must stay a plain name that no file system takes for a path or refuses. */
fun safeName(name: String): String {
    val plain = name.filter { it.category !in HIDDEN }.map { if (it in "/\\:*?\"<>|") '-' else it }.joinToString("").trimStart('.', ' ').trimEnd('.', ' ')
    val ending = plain.substringAfterLast('.', "").takeIf { it.length in 1..15 }?.let { ".$it" }.orEmpty()
    var stem = plain.removeSuffix(ending)
    while ((stem + ending).toByteArray().size > 200) stem = stem.dropLast(if (stem.last().isLowSurrogate()) 2 else 1)
    return if (stem.isBlank()) "File$ending" else stem + ending
}
