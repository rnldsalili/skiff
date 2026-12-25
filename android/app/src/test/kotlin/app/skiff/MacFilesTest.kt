package app.skiff

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

class MacFilesTest : FileGetter.Listener {
    private class Shelf(private val isFull: Boolean = false) : Place {
        val bytes = ByteArrayOutputStream()
        var isFinished = false
        var isGone = false
        var pauses = 0
        override fun add(bytes: ByteArray) { if (isFull) throw IOException("full"); this.bytes.write(bytes) }
        override fun pause() { pauses++ }
        override fun finish(): String { isFinished = true; return "content://1" }
        override fun discard() { isGone = true }
    }

    private val asked = LinkedBlockingQueue<JSONObject>()
    private val acks = LinkedBlockingQueue<Long>()
    private val folders = LinkedBlockingQueue<JSONObject>()
    private val arrivals = LinkedBlockingQueue<String>()
    private val done = LinkedBlockingQueue<List<Any?>>()
    private val getter = FileGetter({ bytes, isBinary -> if (isBinary) acks.put(ByteBuffer.wrap(bytes).getLong()) else asked.put(JSONObject(String(bytes))); true }, this)

    override fun onFolder(answer: JSONObject) = folders.put(answer)
    override fun onProgress(file: Incoming, number: Int, count: Int, isInCloud: Boolean) {}
    override fun onArrived(file: Incoming, address: String) = arrivals.put(file.name)
    override fun onDone(arrived: Int, count: Int, last: String, problem: String?) = done.put(listOf(arrived, count, last, problem))
    @After fun close() { runCatching { getter.close(isDone = true) } }

    private fun <T> LinkedBlockingQueue<T>.next(): T = poll(5, TimeUnit.SECONDS) ?: throw AssertionError("nothing came")
    private fun words(vararg pairs: Pair<String, Any>) = getter.take(JSONObject(mapOf(*pairs)).toString().toByteArray(), false)
    private fun hash(bytes: ByteArray) = MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
    private fun file(name: String, shelves: MutableList<Shelf>, isFull: Boolean = false) = Incoming("/Users/x/$name", name, false) { Shelf(isFull).also(shelves::add) }
    private val bytes = ByteArray(50_000) { (it * 7).toByte() }

    @Test fun severalFilesArriveOneAfterAnother() {
        val shelves = mutableListOf<Shelf>()
        getter.connected()
        getter.get(listOf(file("a", shelves), file("b", shelves)))
        for (name in listOf("a", "b")) {
            val ask = asked.next()
            assertEquals("get", ask.getString("k")); assertEquals("/Users/x/$name", ask.getString("path")); assertEquals(0L, ask.getLong("from")); assertFalse(ask.has("v"))
            val id = ask.getInt("id")
            words("k" to "file", "id" to id, "size" to bytes.size, "v" to "1", "from" to 0)
            getter.take(bytes.copyOf(30_000), true)
            getter.take(bytes.copyOfRange(30_000, 50_000), true)
            words("k" to "end", "id" to id, "hash" to hash(bytes))
        }
        assertEquals(listOf(2, 2, "b", null), done.next())
        assertEquals(listOf(30_000L, 50_000L, 80_000L, 100_000L), acks.toList())
        for (shelf in shelves) { assertTrue(shelf.isFinished); assertArrayEquals(bytes, shelf.bytes.toByteArray()) }
    }

    @Test fun aLostConnectionGoesOnWhereItStopped() {
        val shelves = mutableListOf<Shelf>()
        getter.connected()
        getter.get(listOf(file("a", shelves)))
        words("k" to "file", "id" to asked.next().getInt("id"), "size" to bytes.size, "v" to "1", "from" to 0)
        getter.take(bytes.copyOf(30_000), true)
        getter.lost()
        getter.connected()
        val again = asked.next()
        assertEquals(30_000L, again.getLong("from")); assertEquals("1", again.getString("v"))
        words("k" to "file", "id" to again.getInt("id"), "size" to bytes.size, "v" to "1", "from" to 30_000)
        getter.take(bytes.copyOfRange(30_000, 50_000), true)
        words("k" to "end", "id" to again.getInt("id"), "hash" to hash(bytes))
        assertEquals(listOf(1, 1, "a", null), done.next())
        assertArrayEquals(bytes, shelves.single().bytes.toByteArray())
        assertEquals(1, shelves.single().pauses)
        assertEquals("each connection counts for itself", listOf(30_000L, 20_000L), acks.toList())
    }

    @Test fun whatIsLeftMovesToTheNextSession() {
        val shelves = mutableListOf<Shelf>()
        getter.connected()
        getter.get(listOf(file("a", shelves), file("b", shelves)))
        words("k" to "file", "id" to asked.next().getInt("id"), "size" to bytes.size, "v" to "1", "from" to 0)
        getter.take(bytes.copyOf(10_000), true)
        val left = getter.close(isDone = false)
        assertEquals(listOf("a", "b"), left.map { it.name })
        assertEquals(10_000L, left[0].request(1).getLong("from"))
        assertFalse(shelves.single().isGone)
        getter.connected()
        getter.take(bytes, true)
    }

    @Test fun aFileThatChangedStartsOver() {
        val shelves = mutableListOf<Shelf>()
        val file = file("a", shelves)
        file.begin(JSONObject("""{"size":50000,"v":"1","from":0}"""))
        file.add(ByteArray(9_000))
        file.begin(JSONObject("""{"size":50000,"v":"2","from":0}"""))
        assertTrue(shelves[0].isGone)
        file.add(bytes)
        file.finish(hash(bytes))
        assertArrayEquals(bytes, shelves[1].bytes.toByteArray())
    }

    @Test fun oneBadFileDoesNotStopTheOthers() {
        val shelves = mutableListOf<Shelf>()
        getter.connected()
        getter.get(listOf(file("refused", shelves), file("full", shelves, isFull = true), file("damaged", shelves), file("too long", shelves), file("good", shelves)))
        words("k" to "failed", "id" to asked.next().getInt("id"), "why" to "Not allowed.")
        fun start(): Int { var ask = asked.next(); while (ask.getString("k") != "get") ask = asked.next(); return ask.getInt("id").also { words("k" to "file", "id" to it, "size" to bytes.size, "v" to "1", "from" to 0) } }
        start(); getter.take(bytes, true)
        start().let { getter.take(bytes, true); words("k" to "end", "id" to it, "hash" to hash(ByteArray(3))) }
        start(); getter.take(bytes + 1, true)
        start().let { getter.take(bytes, true); words("k" to "end", "id" to it, "hash" to hash(bytes)) }
        assertEquals(listOf(1, 5, "good", "“refused”: Not allowed."), done.next())
        assertEquals(listOf("good"), arrivals.toList())
        assertEquals(listOf(true, true, true, false), shelves.map { it.isGone })
    }

    @Test fun cancellingRemovesWhatCameAndIgnoresTheRest() {
        val shelves = mutableListOf<Shelf>()
        getter.connected()
        getter.get(listOf(file("a", shelves)))
        val id = asked.next().getInt("id")
        words("k" to "file", "id" to id, "size" to bytes.size, "v" to "1", "from" to 0)
        getter.take(bytes.copyOf(1_000), true)
        getter.cancel()
        assertEquals(listOf(0, 1, "", "The file was cancelled."), done.next())
        assertEquals("stop", asked.next().getString("k"))
        getter.take(ByteArray(500), true)
        words("k" to "end", "id" to id, "hash" to "x")
        assertEquals(1_000L, acks.next()); assertEquals("the Mac still has to hear about it", 1_500L, acks.next())
        assertTrue(shelves.single().isGone)
        getter.get(listOf(file("b", shelves)))
        assertEquals("/Users/x/b", asked.next().getString("path"))
    }

    @Test fun answersAboutFoldersPassBy() {
        words("k" to "list", "id" to -3)
        assertEquals(-3, folders.next().getInt("id"))
    }

    @Test fun namesFromTheMacStayPlainNames() {
        val cases = mapOf(
            "Report.pdf" to "Report.pdf", "../../etc/passwd" to "-..-etc-passwd", "a:b\\c.txt" to "a-b-c.txt", ".bashrc" to "bashrc", "..." to "File", "" to "File", "\u202Egpj.exe" to "gpj.exe",
            "two\nlines\u0000.txt" to "twolines.txt", "Größe 👋.txt" to "Größe 👋.txt", ".pdf" to "pdf", " . x . " to "x", "what?*<>|\".md" to "what------.md", "/" to "-", "archive.tar.gz" to "archive.tar.gz",
        )
        for ((name, safe) in cases) assertEquals(name, safe, safeName(name))
        val long = safeName("👋".repeat(100) + ".jpeg")
        assertTrue(long.toByteArray().size <= 200 && long.endsWith("👋.jpeg"))
        assertTrue(safeName("x".repeat(900)).length == 200)
        assertEquals("a/b", shownName("a:b"))
        assertEquals("exe.txt", shownName("exe\u202E.txt\n"))
    }
}
