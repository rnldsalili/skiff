package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DecoderTest {
    private fun decoder(name: String, isFast: Boolean, most: Int) = DecoderChoice(name, isFast) { width, height -> width <= 4096 && height <= 4096 && width * height <= most }
    private val h264 = decoder("h264", true, 1440 * 3200)

    @Test fun hevcNeedsAFastDecoderForThisScreen() {
        val slow = decoder("slow", false, 8192 * 4320)
        val small = decoder("small", true, 1080 * 1920)
        val good = decoder("good", true, 1440 * 3200)
        assertEquals("good", DecoderChoice.hevc(listOf(slow, small, good), h264, 1440f, 3200f)?.name)
        assertNull("sharpness must not suffer", DecoderChoice.hevc(listOf(slow, small), h264, 1440f, 3200f))
        assertEquals("enough for a smaller screen", "small", DecoderChoice.hevc(listOf(slow, small), h264, 1080f, 1920f)?.name)
        assertEquals("as good as H.264 is enough", "good", DecoderChoice.hevc(listOf(good), h264, 1600f, 3600f)?.name)
        assertNull(DecoderChoice.hevc(emptyList(), h264, 1080f, 1920f))
        assertNull(DecoderChoice.hevc(listOf(decoder("none", true, 0)), null, 1080f, 1920f))
    }

    @Test fun picturesFitEveryDecoderInUse() {
        assertEquals(1f, DecoderChoice.limit(emptyList(), 9000f, 9000f))
        assertEquals("either way round", 1f, DecoderChoice.limit(listOf(DecoderChoice("wide", true) { width, height -> width <= 3200 && height <= 1440 }), 1440f, 3200f))
        val alone = DecoderChoice.limit(listOf(h264), 2000f, 3000f)
        assertEquals(1440f * 3200, 2000 * alone * 3000 * alone, 500_000f)
        assertEquals(alone, DecoderChoice.limit(listOf(h264, decoder("large", true, 8192 * 4320)), 2000f, 3000f))
        assertEquals(1080f * 1920, 2000f * 3000 * DecoderChoice.limit(listOf(h264, decoder("small", true, 1080 * 1920)), 2000f, 3000f).let { it * it }, 250_000f)
    }
}
