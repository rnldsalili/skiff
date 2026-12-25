package app.skiff

import org.json.JSONObject
import java.io.IOException
import java.net.BindException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * Listens on this device and carries what arrives there to the same port of the Mac. The messages are described in Tunnel.swift.
 * [isOurs] tells whether a connection comes from Skiff itself, because every other app can reach these ports too.
 */
class Tunnel(private val send: (ByteArray) -> Boolean, private val waiting: () -> Long, private val isOurs: (client: SocketAddress, server: SocketAddress) -> Boolean) {
    private val actor = Executors.newSingleThreadExecutor { Thread(it, "tunnel") }
    private val lines = ConcurrentHashMap<Int, Line>()
    private val numbers = AtomicInteger()
    private val doors = ConcurrentHashMap<Int, Door>()
    @Volatile private var isConnected = false
    @Volatile private var isClosed = false
    private var total = 0L // on this connection, only on the actor

    private class Door(val sockets: List<ServerSocket>) { val port get() = sockets[0].localPort }

    private fun act(body: () -> Unit) { try { actor.execute(body) } catch (_: RejectedExecutionException) {} }

    fun connected() = act { total = 0; isConnected = true }
    fun lost() { isConnected = false; lines.values.forEach { it.close(tells = false) } }

    fun close() {
        isClosed = true
        lost()
        doors.values.forEach { door -> door.sockets.forEach { runCatching(it::close) } }
        actor.shutdown()
    }

    /** The port on this device that leads to that [port] of the Mac, or null if it isn't open. */
    fun portFor(port: Int) = doors[port]?.port
    fun isDoor(port: Int) = doors.values.any { it.port == port }

    /** The same number if possible, because pages mention their own address. */
    @Synchronized fun open(port: Int): Int {
        doors[port]?.let { return it.port }
        val sockets = (if (port >= 1024) listen(port) else null) ?: (0 until 20).firstNotNullOfOrNull { listen(0) } ?: throw IOException("No free port")
        doors[port] = Door(sockets)
        for (socket in sockets) thread(name = "door $port", isDaemon = true) { while (!isClosed) { try { accept(socket.accept(), port) } catch (_: IOException) { if (socket.isClosed) break } } }
        return sockets[0].localPort
    }

    /** On both addresses that "localhost" can mean, or another app could take the one that is left and pose as the Mac. */
    private fun listen(port: Int): List<ServerSocket>? {
        val first = try { door("127.0.0.1", port) } catch (_: IOException) { return null }
        return try { listOf(first, door("::1", first.localPort)) } catch (_: IOException) {
            if (hasNoSixth) listOf(first) else { first.close(); null }
        }
    }

    private val hasNoSixth by lazy { runCatching { door("::1", 0).close() }.isFailure }
    private fun door(address: String, port: Int) = ServerSocket().apply {
        try { bind(InetSocketAddress(InetAddress.getByName(address), port), 50) } catch (e: BindException) { close(); throw e }
    }

    private fun accept(socket: Socket, port: Int) {
        if (!isConnected || lines.size >= MOST || !isOurs(socket.remoteSocketAddress, socket.localSocketAddress)) { socket.close(); return }
        socket.tcpNoDelay = true
        Line(numbers.incrementAndGet(), socket).start(port)
    }

    /** Comes on WebRTC's own thread, which must not wait for anything. */
    fun take(bytes: ByteArray) = act {
        if (bytes.size < 5) return@act
        val message = ByteBuffer.wrap(bytes)
        val kind = message.get()
        val number = message.getInt()
        if (kind == DATA) { total += message.remaining(); tell(GOT, 0, ByteBuffer.allocate(8).putLong(total).array()) }
        val line = lines[number] ?: return@act
        when (kind) {
            DATA -> line.put(bytes.copyOfRange(5, bytes.size))
            END -> line.put(ByteArray(0))
            RESET -> line.close(tells = false)
            CREDIT -> if (message.remaining() >= 4) line.grant(message.getInt())
        }
    }

    private fun tell(kind: Byte, number: Int, rest: ByteArray = ByteArray(0), count: Int = rest.size) =
        send(ByteBuffer.allocate(5 + count).put(kind).putInt(number).put(rest, 0, count).array())

    private inner class Line(private val number: Int, private val socket: Socket) {
        private val inbox = LinkedBlockingQueue<ByteArray>()
        private val lock = Object()
        // Only with the lock:
        private var credit = ROOM
        private var unread = 0
        private var ended = 0 // both sides have to
        private var isDone = false

        fun start(port: Int) {
            lines[number] = this
            tell(OPEN, number, ByteBuffer.allocate(2).putShort(port.toShort()).array())
            thread(name = "from page", isDaemon = true) { run(::read) }
            thread(name = "to page", isDaemon = true) { run(::write) }
            if (!isConnected) close(tells = false)
        }

        private fun run(body: () -> Unit) { try { body() } catch (_: IOException) { close() } catch (_: InterruptedException) { close() } }

        private fun read() {
            val piece = ByteArray(PIECE)
            val stream = socket.getInputStream()
            while (true) {
                val count = stream.read(piece)
                if (count < 0) { tell(END, number); return end() }
                synchronized(lock) { while (credit < count && !isDone) lock.wait(); credit -= count; if (isDone) return }
                while (waiting() > CROWDED && isConnected) Thread.sleep(3) // typing takes the same way
                if (!tell(DATA, number, piece, count)) return close()
            }
        }

        private fun write() {
            var owed = 0
            val stream = socket.getOutputStream()
            while (true) {
                val piece = inbox.take()
                if (synchronized(lock) { isDone }) return
                if (piece.isEmpty()) { socket.shutdownOutput(); return end() }
                stream.write(piece)
                synchronized(lock) { unread -= piece.size }
                owed += piece.size
                if (owed >= ROOM / 4) { tell(CREDIT, number, ByteBuffer.allocate(4).putInt(owed).array()); owed = 0 }
            }
        }

        fun put(bytes: ByteArray) {
            if (synchronized(lock) { unread += bytes.size; unread > ROOM }) return close()
            inbox.put(bytes)
        }

        fun grant(count: Int) = synchronized(lock) { credit = (credit.toLong() + count.coerceAtLeast(0)).coerceAtMost(ROOM.toLong()).toInt(); lock.notifyAll() }

        private fun end() { if (synchronized(lock) { ++ended == 2 }) close(tells = false) }

        fun close(tells: Boolean = true) {
            synchronized(lock) { if (isDone) return; isDone = true; lock.notifyAll() }
            lines.remove(number)
            inbox.clear()
            inbox.put(ByteArray(0))
            runCatching(socket::close)
            if (tells) tell(RESET, number)
        }
    }

    companion object {
        const val OPEN: Byte = 1
        const val DATA: Byte = 2
        const val END: Byte = 3
        const val RESET: Byte = 4
        const val CREDIT: Byte = 5
        const val GOT: Byte = 6
        const val ROOM = 262_144
        const val MOST = 100
        private const val PIECE = 16_384
        private const val CROWDED = 65_536L
    }
}

/** An address on the Mac itself. Others aren't for Skiff to open. */
data class WebAddress(val port: Int, val path: String = "/", val isSecure: Boolean = false) {
    fun url(port: Int) = "${if (isSecure) "https" else "http"}://localhost:$port$path"

    companion object {
        private val FORM = Regex("""(?:(https?)://)?(?:(localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1?])(?::(\d{1,5}))?|:?(\d{1,5}))([/?#][^\s\\]*)?""", RegexOption.IGNORE_CASE)
        private val LOCAL = setOf("localhost", "127.0.0.1", "[::1]", "0.0.0.0", "[::]")

        /** From what the user typed or tapped, such as 5173, localhost:5173 or http://127.0.0.1:5173/page. */
        fun parse(text: String): WebAddress? {
            val (scheme, host, port, bare, path) = FORM.matchEntire(text.trim())?.destructured ?: return null
            val number = (port + bare).ifEmpty { if (scheme.isEmpty()) return null else if (scheme.equals("https", true)) "443" else "80" }.toInt()
            if (number !in 1..65535 || host.isEmpty() && scheme.isNotEmpty()) return null
            return WebAddress(number, if (path.startsWith("/")) path else "/$path", scheme.equals("https", true))
        }

        /** The port of this device that a page wants to reach, or null if it goes elsewhere. */
        fun localPort(scheme: String?, host: String?, port: Int): Int? =
            if (host?.lowercase() !in LOCAL) null else if (port > 0) port else if (scheme == "https" || scheme == "wss") 443 else 80
    }
}

/** A program on the Mac that waits for connections. */
data class MacPort(val port: Int, val program: String, val folder: String?) {
    companion object {
        fun list(message: JSONObject) = message.optJSONArray("ports").objects().map { MacPort(it.optInt("port"), shownName(it.optString("name")), it.optString("folder").ifEmpty { null }?.let(::shownName)) }.filter { it.port in 1..65535 }
    }
}
