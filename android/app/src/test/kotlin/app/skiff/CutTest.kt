package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class CutTest {
    private fun phoneDisplay() = Camera().apply { setPhone(1080f, 2400f); fills = true; setCovered(400f); setMac(600f, 1110f, 300f, 0f) }
    private fun desktop(zoom: Float) = Camera().apply { setPhone(1080f, 2400f); setCovered(200f); setMac(1512f, 982f, 700f, 500f); pinch(zoom, 540f, 1100f, 0f, 0f) }
    private fun Camera.cut(usual: Float = 1f) = cut(2f, usual) { true }

    private fun assertExact(cut: Cut) {
        assertEquals(cut.across.toFloat(), cut.area.w * 2, 0f)
        assertEquals(cut.down.toFloat(), cut.area.h * 2, 0f)
        for (start in listOf(cut.area.x, cut.area.y)) assertEquals("starts on a whole pixel", 0f, start * 2 % 1, 0f)
    }

    private fun assertCovers(camera: Camera, area: Area) {
        val seen = camera.visible!!
        assertTrue("$area has $seen", area.x <= seen.x + 0.02f && area.y <= seen.y + 0.02f && area.x + area.w >= seen.x + seen.w - 0.02f && area.y + area.h >= seen.y + seen.h - 0.02f)
    }

    @Test fun aDisplayMadeForThisPhoneArrivesPixelForPixel() {
        val camera = phoneDisplay()
        val cut = camera.cut()
        assertEquals(1200, cut.across)
        assertExact(cut)
        assertCovers(camera, cut.area)
    }

    @Test fun soItDoesOnAPhoneWithFinerPixels() {
        val camera = Camera().apply { setPhone(1440f, 3120f); fills = true; setCovered(500f); setMac(600f, 1090f, 300f, 0f) }
        val cut = camera.cut(0.75f)
        assertEquals(1200, cut.across)
        assertExact(cut)
    }

    @Test fun aWholeDesktopIsStillMadeSmaller() {
        val camera = desktop(1f)
        assertEquals(Cut(camera.seen, 1080, 2400), camera.cut())
    }

    @Test fun zoomedInItComesWithAMarginThatStaysOnTheScreen() {
        val camera = desktop(3.3f)
        for (move in listOf(0f to 0f, 5000f to 0f, 0f to 5000f, -9000f to -9000f)) {
            camera.movePointer(move.first, move.second)
            val cut = camera.cut()
            assertExact(cut)
            assertCovers(camera, cut.area)
            assertTrue("no margin beyond the edge", cut.area.x >= 0 && cut.area.x + cut.area.w <= 1512)
        }
    }

    @Test fun theSizeOfThePictureNeverFollowsTheZoom() {
        for (camera in listOf(phoneDisplay(), desktop(1f))) {
            val sizes = (0..60).map { camera.pinch(1.04f, 500f, 900f, 0f, 0f); camera.cut().let { cut -> assertCovers(camera, cut.area); cut.across to cut.down } }
            assertEquals(1, sizes.toSet().size)
        }
    }

    @Test fun aPhoneThatCannotDecodeMoreGetsNoMore() {
        val camera = phoneDisplay()
        assertEquals(Cut(camera.seen, 1080, 2400), camera.cut(2f, 1f) { false })
    }
}
