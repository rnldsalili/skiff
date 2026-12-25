package app.skiff

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** The size of a Mac display, in points. */
data class Shape(val width: Int, val height: Int) {
    /** A new display makes the Mac's windows jump, so a button more or less in the dock isn't worth one. */
    fun isLike(other: Shape) = abs(width - other.width) <= width * 0.04f && abs(height - other.height) <= height * 0.04f

    companion object {
        private const val NARROWEST = 600f // Mac windows are made for more room than a phone has, and few get narrower than this
        private val POSSIBLE = 320f..2048f // the Mac takes no others

        /** For a part of the screen of [width] by [height] pixels. [shortest] is the shorter side of the whole window, so that turning it keeps the size of text. */
        fun of(width: Int, height: Int, shortest: Int, density: Float): Shape? {
            if (width <= 0 || height <= 0 || shortest <= 0) return null
            val points = max(1f, NARROWEST / (shortest / density)) / density
            val (w, h) = width * points to height * points
            val fix = max(1f, POSSIBLE.start / min(w, h)) * min(1f, POSSIBLE.endInclusive / max(w, h))
            fun side(value: Float) = (value * fix).coerceIn(POSSIBLE).roundToInt() and 1.inv()
            return Shape(side(w), side(h))
        }
    }
}
