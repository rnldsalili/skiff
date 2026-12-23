package dev.skiff

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.assertNull
import org.junit.Test

class CoreTest {
    private val pairing = Pairing("wss://example.test", ByteArray(32) { it.toByte() })

    /** The same values are checked in the Mac tests, which proves both sides agree. */
    @Test fun pairingMatchesMac() {
        assertEquals("b9522effed6db2bb2af305d35c76e2a0ca52a03b243b87ee44922937dbf73a7a", pairing.room)
        assertEquals("hi", pairing.open("dEFERQGnr2NdHK/qZs5JIMZjXD02ch2+YmOCXILJ", "mac"))
        assertNull(pairing.open("dEFERQGnr2NdHK/qZs5JIMZjXD02ch2+YmOCXILJ", "phone"))
        assertEquals("hé", pairing.open(pairing.seal("hé", "phone"), "phone"))
        assertEquals(pairing.room, Pairing.parse(pairing.code())!!.room)
        for (bad in listOf("", "https://example.com", "skiff1|wss://a|AAAA", "skiff1|javascript:x|" + pairing.code().substringAfterLast("|"))) assertNull(Pairing.parse(bad))
    }

    @Test fun cameraShowsEverythingThenFollowsThePointer() {
        val camera = Camera().apply { setPhone(1080f, 2400f); setCovered(200f); setMac(1512f, 982f, 0f, 0f) }
        assertEquals(1080f / 1512, camera.scale, 0.001f)
        assertEquals(0f, camera.x, 0.01f)
        assertEquals("centred in the free part", 1100f, (982f / 2 - camera.y) * camera.scale, 1f)
        val before = (300f / camera.scale + camera.x) to (1000f / camera.scale + camera.y)
        camera.pinch(4f, 300f, 1000f, 0f, 0f)
        assertEquals("the spot under the fingers stays put", before.first, 300f / camera.scale + camera.x, 0.5f)
        repeat(100) { camera.movePointer(200f, 200f) }
        assertEquals(1511f, camera.pointerX, 0.01f)
        assertEquals("the view followed to the far corner", 1512f, camera.x + 1080f / camera.scale, 0.5f)
        assertEquals(982f, camera.y + 2200f / camera.scale, 0.5f)
        val zoomed = camera.seen
        camera.setMac(1512f, 982f, 0f, 0f)
        assertEquals("reconnecting keeps the zoom", zoomed, camera.seen)
    }

    @Test fun aMouseReachesEveryCornerWhenZoomedIn() {
        val camera = Camera().apply { setPhone(1000f, 1100f); setCovered(100f); setMac(1500f, 1000f, 0f, 0f) }
        camera.point(500f, 0f)
        assertEquals("above the picture is its top edge", 0f, camera.pointerY, 0.01f)
        camera.pinch(3f, 500f, 500f, 0f, 0f)
        camera.point(500f, 500f)
        val middle = camera.x
        camera.point(700f, 500f)
        assertEquals("the middle does not slide the view", middle, camera.x, 0.01f)
        var last = camera.pointerX
        for (x in 710..1000 step 10) { camera.point(x.toFloat(), 500f); assertTrue(camera.pointerX > last); last = camera.pointerX }
        assertEquals(1499f, camera.pointerX, 0.01f)
        camera.point(0f, 1100f)
        assertEquals(0f, camera.pointerX, 0.01f)
        assertEquals("the buttons cover nothing", 999f, camera.pointerY, 0.01f)
    }

    @Test fun theKeyboardNeverShrinksTheMacToAThumbnail() {
        val camera = Camera().apply { setPhone(2400f, 1080f); setCovered(150f); setMac(1512f, 982f, 700f, 900f) }
        val whole = camera.seen
        for (covered in 150..930 step 60) camera.setCovered(covered.toFloat()) // it slides in
        assertEquals(1080 * 0.75f / 982, camera.scale, 0.001f)
        assertTrue("the pointer stays in sight", (900f - camera.y) * camera.scale in 0f..150f)
        for (covered in 930 downTo 150 step 60) camera.setCovered(covered.toFloat())
        assertEquals("closing it shows everything again", whole, camera.seen)
    }

    @Test fun viewsMatchFramesToRequests() {
        val views = Views()
        val areas = (1..3).map { Area(it.toFloat(), 0f, 1f, 1f) }
        assertEquals(listOf(1, 2, 3), areas.map(views::ask))
        assertNull("a fourth unanswered request could not be told apart", views.ask(areas[0]))
        assertEquals(areas[1], views.arrived(2))
        assertNotNull(views.ask(areas[0]))
        assertEquals(areas[2], views.arrived(3))
        assertEquals(areas[0], views.arrived(0))
        repeat(3) { views.ask(areas[0]) }
        views.startOver()
        assertNotNull("a new connection must be able to ask", views.ask(areas[1]))
    }

    @Test fun typingEditsOnlyWhatChanged() {
        assertEquals(0 to "lo", Typing.edit("hel", "hello"))
        assertEquals(2 to "p", Typing.edit("hello", "help"))
        assertEquals("one emoji is one delete", 1 to "😁", Typing.edit("a😀", "a😁"))
    }

    @Test fun terminalKeys() {
        assertArrayEquals(byteArrayOf(3), Typing.terminalBytes("c", listOf("ctrl")))
        assertArrayEquals("\u001b[A".toByteArray(), Typing.terminalBytes("up", emptyList()))
        assertArrayEquals("\u001bb".toByteArray(), Typing.terminalBytes("b", listOf("alt")))
    }
}
