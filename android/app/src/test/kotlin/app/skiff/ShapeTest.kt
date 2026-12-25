package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShapeTest {
    @Test fun aPhoneGetsReadableTextAndATabletItsOwnSize() {
        val upright = Shape.of(1080, 2000, 1080, 2.625f)!!
        assertEquals(Shape(600, 1110), upright)
        val lying = Shape.of(2300, 930, 1080, 2.625f)!!
        assertEquals("text keeps its size", 1080f / 600, 2300f / lying.width, 0.01f)
        assertEquals(Shape(800, 1180), Shape.of(1600, 2360, 1600, 2f))
    }

    @Test fun everyShapeIsOneTheMacTakes() {
        for ((w, h) in listOf(100 to 3000, 3000 to 100, 1 to 1, 7680 to 4320, 1080 to 300)) {
            val shape = Shape.of(w, h, minOf(w, h), 1.5f)!!
            for (side in listOf(shape.width, shape.height)) { assertTrue("$shape", side in 320..2048); assertEquals(0, side % 2) }
        }
        for ((w, h) in listOf(0 to 100, 100 to 0, 100 to -5)) assertNull(Shape.of(w, h, 100, 2f))
    }

    @Test fun smallChangesAreNotWorthANewDisplay() {
        val shape = Shape(600, 1110)
        assertTrue(shape.isLike(Shape(600, 1080)))
        assertFalse(shape.isLike(Shape(600, 1000)))
        assertFalse(shape.isLike(Shape(1110, 600)))
    }

    @Test fun aDisplayMadeForThisScreenNeverShrinksForTheKeyboard() {
        val camera = Camera().apply { setPhone(1080f, 2400f); fills = true; setCovered(400f); setMac(600f, 1110f, 300f, 1000f) }
        val before = camera.seen
        camera.setCovered(1300f)
        assertEquals(before.w, camera.seen.w, 0.01f)
        camera.setCovered(400f)
        assertEquals("and is whole again without it", before.y, camera.seen.y, 1f)
    }
}
