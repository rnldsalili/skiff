package app.skiff

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

class TunnelTest {
    /** Stands in for the Mac: it sends back what it gets if it [echoes], and has room again once that was read. */
    private val ports = ConcurrentHashMap<Int, Int>()
    private val resets = ConcurrentHashMap.newKeySet<Int>()
    private val credits = ConcurrentHashMap<Int, Int>()
    private val got = ConcurrentHashMap<Int, Int>()
    @Volatile private var arrived = 0L
    @Volatile private var echoes = true
    private val isOurs = AtomicBoolean(true)
    private val tunnel: Tunnel = Tunnel(::mac, { 0 }) { _, _ -> isOurs.get() }
    @After fun close() = tunnel.close()

    private fun message(kind: Byte, number: Int, rest: ByteArray = ByteArray(0)) = ByteBuffer.allocate(5 + rest.size).put(kind).putInt(number).put(rest).array()
    private fun int(value: Int) = ByteBuffer.allocate(4).putInt(value).array()

    private fun mac(bytes: ByteArray): Boolean {
        val message = ByteBuffer.wrap(bytes)
        val kind = message.get()
        val number = message.getInt()
        val rest = ByteArray(message.remaining()).also(message::get)
        when (kind) {
            Tunnel.OPEN -> ports[number] = ByteBuffer.wrap(rest).getShort().toInt() and 0xffff
            Tunnel.DATA -> {
                got.merge(number, rest.size, Int::plus)
                if (echoes) tunnel.take(message(Tunnel.DATA, number, rest))
            }
            Tunnel.END -> tunnel.take(message(Tunnel.END, number))
            Tunnel.RESET -> resets += number
            Tunnel.CREDIT -> { credits.merge(number, ByteBuffer.wrap(rest).getInt(), Int::plus); tunnel.take(message(Tunnel.CREDIT, number, rest)) }
            Tunnel.GOT -> arrived = ByteBuffer.wrap(rest).getLong()
        }
        return true
    }

    private fun wait(text: String, isDone: () -> Boolean) {
        val end = System.nanoTime() + 5_000_000_000
        while (!isDone() && System.nanoTime() < end) Thread.sleep(2)
        assertTrue(text, isDone())
    }

    private fun open(port: Int = 5173): Int { tunnel.connected(); val mine = tunnel.open(port); Thread.sleep(50); return mine }

    @Test fun carriesBothWaysOnBothAddresses() {
        val port = open(40_123)
        val bytes = ByteArray(1_000_000) { (it / 3).toByte() }
        for (address in listOf("127.0.0.1", "::1")) Socket(InetAddress.getByName(address), port).use { socket ->
            thread { socket.getOutputStream().write(bytes); socket.shutdownOutput() }
            assertArrayEquals(address, bytes, socket.getInputStream().readBytes())
        }
        assertEquals(setOf(40_123), ports.values.toSet())
        assertEquals(2_000_000L, arrived)
        assertTrue(credits.values.all { it > 700_000 })
        assertTrue(resets.isEmpty())
    }

    @Test fun otherAppsAreTurnedAway() {
        val port = open()
        isOurs.set(false)
        Socket("127.0.0.1", port).use { assertEquals(-1, runCatching { it.getInputStream().read() }.getOrDefault(-1)) }
        assertTrue("the Mac hears nothing of it", ports.isEmpty())
    }

    @Test fun aConnectionIsKnownByItsWholeAddress() {
        val seen = mutableListOf<Pair<SocketAddress, SocketAddress>>()
        val tunnel = Tunnel(::mac, { 0 }) { client, server -> synchronized(seen) { seen += client to server }; false }
        tunnel.connected()
        val port = tunnel.open(5173)
        Socket("127.0.0.1", port).use { one ->
            runCatching { one.getInputStream().read() }
            Socket().use { other ->
                other.bind(InetSocketAddress("::1", one.localPort))
                other.connect(InetSocketAddress("::1", port))
                runCatching { other.getInputStream().read() }
                assertEquals(listOf(one.localSocketAddress to one.remoteSocketAddress, other.localSocketAddress to other.remoteSocketAddress), synchronized(seen) { seen.toList() })
            }
        }
        assertNotEquals("the same port, but another app", seen[0], seen[1])
        tunnel.close()
    }

    @Test fun aTakenOrReservedPortGetsAnotherNumber() {
        for (address in listOf("127.0.0.1", "::1")) ServerSocket(0, 1, InetAddress.getByName(address)).use { other ->
            val mine = tunnel.open(other.localPort)
            assertNotEquals("someone else on $address could pose as the Mac", other.localPort, mine)
            assertEquals(mine, tunnel.portFor(other.localPort))
            assertTrue(tunnel.isDoor(mine))
        }
        assertNotEquals(80, tunnel.open(80))
        assertEquals("opens once", tunnel.open(80), tunnel.open(80))
        assertNull(tunnel.portFor(81))
    }

    @Test fun sendsNoMoreThanTheMacHasRoomFor() {
        echoes = false
        Socket("127.0.0.1", open()).use { socket ->
            thread { runCatching { socket.getOutputStream().write(ByteArray(2_000_000)) } }
            wait("fills up") { (got[1] ?: 0) > Tunnel.ROOM - 16_384 }
            Thread.sleep(100)
            assertTrue(got[1]!! <= Tunnel.ROOM)
            tunnel.take(message(Tunnel.CREDIT, 1, int(Int.MAX_VALUE)))
            tunnel.take(message(Tunnel.CREDIT, 1, int(-5)))
            wait("goes on") { got[1]!! > Tunnel.ROOM }
            Thread.sleep(100)
            assertTrue("credit has a limit too", got[1]!! <= Tunnel.ROOM * 2)
        }
    }

    @Test fun aMacThatSendsTooMuchIsCutOff() {
        Socket("127.0.0.1", open()).use {
            wait("opens") { ports.containsKey(1) }
            repeat(2_000) { tunnel.take(message(Tunnel.DATA, 1, ByteArray(16_384))) }
            wait("ends") { 1 in resets }
        }
    }

    @Test fun aLostConnectionEndsEverythingAndTheNextOneWorks() {
        val port = open()
        Socket("127.0.0.1", port).use { socket ->
            wait("opens") { ports.containsKey(1) }
            tunnel.lost()
            assertEquals(-1, runCatching { socket.getInputStream().read() }.getOrDefault(-1))
        }
        Socket("127.0.0.1", port).use { assertEquals("nothing gets in meanwhile", -1, runCatching { it.getInputStream().read() }.getOrDefault(-1)) }
        tunnel.connected()
        Thread.sleep(50)
        Socket("127.0.0.1", port).use { it.getOutputStream().write(65); assertEquals(65, it.getInputStream().read()) }
        assertEquals(1L, arrived)
    }

    @Test fun nonsenseIsIgnored() {
        val port = open()
        for (bytes in listOf(ByteArray(0), ByteArray(4), message(9, 1), message(Tunnel.DATA, 77, ByteArray(3)), message(Tunnel.CREDIT, 77), message(Tunnel.OPEN, 5, ByteArray(2)))) tunnel.take(bytes)
        Socket("127.0.0.1", port).use { it.getOutputStream().write(66); assertEquals(66, it.getInputStream().read()) }
    }

    @Test fun onlyAddressesOnTheMacItself() {
        for ((text, address) in mapOf(
            "5173" to WebAddress(5173), " :8080 " to WebAddress(8080), "localhost:3000" to WebAddress(3000), "http://localhost:5173/a?b=1#c" to WebAddress(5173, "/a?b=1#c"), "HTTPS://LocalHost:8443" to WebAddress(8443, isSecure = true),
            "http://127.0.0.1:5000/" to WebAddress(5000), "0.0.0.0:8000" to WebAddress(8000), "[::1]:4000/x" to WebAddress(4000, "/x"), "http://localhost" to WebAddress(80), "https://localhost/x" to WebAddress(443, "/x", true), "3000/admin" to WebAddress(3000, "/admin"),
            "localhost:3000?q" to WebAddress(3000, "/?q"),
        )) assertEquals(text, address, WebAddress.parse(text))
        for (bad in listOf("", "localhost", "0", "65536", "99999", "example.com:80", "http://example.com", "localhost.evil.com:80", "http://localhost:80@evil.com/", "localhost:80@evil.com", "file:///etc/hosts", "javascript:alert(1)", "http://5173", "localhost:", "192.168.1.2:80", "http://127.0.0.1.evil.com:80", "localhost:1\\@x", "intent://localhost:80")) assertNull(bad, WebAddress.parse(bad))
        assertEquals("http://localhost:40000/a", WebAddress(80, "/a").url(40000))
        assertEquals(80, WebAddress.localPort("http", "LOCALHOST", -1))
        assertEquals(3000, WebAddress.localPort("http", "[::1]", 3000))
        assertNull(WebAddress.localPort("https", "example.com", 443))
    }

    @Test fun listsWhatWaitsOnTheMac() {
        val list = MacPort.list(JSONObject("""{"k":"ports","ports":[{"port":5173,"name":"node\u202e","folder":"site"},{"port":0,"name":"x"},{"port":99999,"name":"y"},{"port":80,"name":"z"}]}"""))
        assertEquals(listOf(MacPort(5173, "node", "site"), MacPort(80, "z", null)), list)
    }
}
