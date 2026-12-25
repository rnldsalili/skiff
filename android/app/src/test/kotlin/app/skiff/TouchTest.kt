package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TouchTest {
    private fun zoomed() = Camera().apply { setPhone(1080f, 2400f); setCovered(200f); setMac(1512f, 982f, 100f, 100f); pinch(4f, 0f, 1100f, 0f, 0f) }

    @Test fun theViewFollowsTheTextOnlyWhenItHasTo() {
        val camera = zoomed()
        val shown = camera.seen
        camera.reveal(Area(shown.x + shown.w / 2, shown.y + shown.h / 2, 1f, 16f))
        assertEquals("in sight already", shown, camera.seen)
        camera.reveal(Area(1200f, 700f, 1f, 16f))
        val moved = camera.seen
        assertTrue(moved.x < 1200 && moved.x + moved.w > 1200)
        assertTrue("the pointer comes along", camera.pointerX >= moved.x)
        camera.reveal(Area(1210f, 700f, 1f, 16f))
        assertEquals("the next letter doesn't move it again", moved, camera.seen)
        camera.reveal(Area(1511f, 980f, 1f, 16f))
        val last = camera.seen
        camera.reveal(Area(1511f, 980f, 1f, 16f))
        assertEquals("nor does a corner that can't get any closer", last, camera.seen)
    }

    @Test fun hardlyAnyRoomDoesNotBreakIt() {
        Camera().apply { setPhone(1080f, 2400f); setCovered(2400f); setMac(600f, 1110f, 300f, 1109.5f) }.reveal(Area(20f, 1080f, 1f, 16f))
    }

    @Test fun theKeyboardDoesNotCoverTheText() {
        val camera = Camera().apply { setPhone(1080f, 2400f); setCovered(400f); setMac(600f, 1110f, 300f, 1000f) }
        camera.setCovered(1300f)
        camera.reveal(Area(20f, 1080f, 1f, 16f))
        assertTrue((1096f - camera.y) * camera.scale <= 1100.5f)
    }

    @Test fun strangePlacesDoNoHarm() {
        val camera = zoomed()
        for (area in listOf(Area(-9e9f, 9e9f, 0f, 0f), Area(0f, 0f, 1e9f, 1e9f))) camera.reveal(area)
        camera.placePointer(1e9f, -5f)
        assertEquals(1511f, camera.pointerX, 0f)
        assertEquals(0f, camera.pointerY, 0f)
        assertTrue(camera.x in 0f..1512f && camera.y in 0f..982f)
    }
}
