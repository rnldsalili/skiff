package app.skiff

import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

data class Area(val x: Float, val y: Float, val w: Float, val h: Float)

/** A part of the Mac's screen, sent in [across] by [down] pixels. */
data class Cut(val area: Area, val across: Int, val down: Int)

/** Mac values are in points, phone values in pixels. */
class Camera {
    var macW = 0f; private set
    var macH = 0f; private set
    var width = 0f; private set
    private var height = 0f
    private var covered = 0f
    var scale = 1f; private set // phone pixels per Mac point
    var x = 0f; private set // the Mac point in the top left corner
    var y = 0f; private set
    var pointerX = 0f; private set
    var pointerY = 0f; private set

    val isReady get() = macW > 0 && width > 0
    val seen get() = Area(x, y, width / scale, height / scale)
    /** What the user can see of the Mac's screen now, so without what the buttons cover. */
    val visible: Area? get() {
        if (!isReady) return null
        val left = max(x, 0f)
        val top = max(y, 0f)
        return Area(left, top, min(x + width / scale, macW) - left, min(y + free / scale, macH) - top).takeIf { it.w >= 8 && it.h >= 8 }
    }
    val aspect get() = width / free
    private var lastX = 0f
    private var lastY = 0f
    private val free get() = max(1f, height - covered)
    /** Whether the Mac shows a display made for this screen, which then never shrinks for the keyboard. */
    var fills = false
    val fit get() = if (fills) width / macW else min(width / macW, max(free, height * 0.75f) / macH)

    fun setMac(w: Float, h: Float, pointerX: Float, pointerY: Float) {
        if (w == macW && h == macH) return // back after a dropped connection: keep the zoom and pointer
        macW = w; macH = h
        this.pointerX = pointerX.coerceIn(0f, w - 1); this.pointerY = pointerY.coerceIn(0f, h - 1)
        showAll()
    }

    fun setPhone(w: Float, h: Float) {
        width = w; height = h
        showAll()
    }

    fun setCovered(pixels: Float) {
        val wasFit = isReady && scale <= fit * 1.01f
        covered = pixels
        if (wasFit) showAll() else if (isReady) follow()
    }

    fun showAll() {
        if (isReady) { scale = fit; follow() }
    }

    fun show(area: Area) {
        if (!isReady) return
        scale = min(width / area.w, free / area.h).coerceIn(fit, MAX)
        x = area.x; y = area.y
        settle()
        pointerX = pointerX.coerceIn(area.x, min(area.x + area.w, macW) - 1)
        pointerY = pointerY.coerceIn(area.y, min(area.y + area.h, macH) - 1)
    }

    fun pinch(factor: Float, focusX: Float, focusY: Float, dx: Float, dy: Float) {
        if (!isReady) return
        val macX = x + (focusX - dx) / scale
        val macY = y + (focusY - dy) / scale
        scale = (scale * factor).coerceIn(fit, MAX)
        x = macX - focusX / scale; y = macY - focusY / scale
        settle()
    }

    fun movePointer(dx: Float, dy: Float) {
        if (!isReady) return
        pointerX = (pointerX + dx / scale).coerceIn(0f, macW - 1)
        pointerY = (pointerY + dy / scale).coerceIn(0f, macH - 1)
        follow()
    }

    fun point(atX: Float, atY: Float) {
        if (!isReady) return
        val spotX = atX.coerceIn(0f, width)
        val spotY = atY.coerceIn(0f, free)
        x = slide(x, lastX.coerceAtMost(width), spotX, width, macW - width / scale)
        y = slide(y, lastY.coerceAtMost(free), spotY, free, macH - free / scale)
        lastX = spotX; lastY = spotY
        settle()
        pointerX = (x + spotX / scale).coerceIn(0f, macW - 1)
        pointerY = (y + spotY / scale).coerceIn(0f, macH - 1)
    }

    fun placePointer(atX: Float, atY: Float) {
        if (!isReady) return
        pointerX = atX.coerceIn(0f, macW - 1)
        pointerY = atY.coerceIn(0f, macH - 1)
        follow()
    }

    /** Moves the view only when [area] is covered or close to an edge, and then far enough that it stays for a while. */
    fun reveal(area: Area) {
        if (!isReady) return
        fun bring(at: Float, from: Float, size: Float, seen: Float): Float {
            val margin = seen * 0.12f
            if (size > seen - 2 * margin) return if (from > at + seen - margin || from + size < at + margin) from - margin else at
            return if (from >= at + margin && from + size <= at + seen - margin) at else from + size / 2 - seen / 2
        }
        x = bring(x, area.x, area.w, width / scale)
        y = bring(y, area.y, area.h, free / scale)
        settle()
        pointerX = pointerX.coerceIn(max(x, 0f), max(max(x, 0f), min(x + width / scale, macW) - 1))
        pointerY = pointerY.coerceIn(max(y, 0f), max(max(y, 0f), min(y + free / scale, macH) - 1))
    }

    /**
     * What to ask the Mac for. Scrolling takes a multiple of the data once the Mac's pixels are scaled, so where it can this takes them as they are,
     * with some margin around what is seen. The size stays the same at every zoom, because a new one restarts the video.
     * [density] is the Mac's pixels per point, and [usual] how many pixels to ask for otherwise, for each of the phone's.
     */
    fun cut(density: Float, usual: Float, canTake: (Float) -> Boolean): Cut {
        val whole = density / fit
        val share = if (whole > usual && whole <= usual * MOST_EXTRA && canTake(whole)) whole else usual
        val across = even(width * share)
        val down = even(height * share)
        val seen = seen
        val w = across / density
        val h = down / density
        if (w > seen.w * MOST_MARGIN) return Cut(seen, across, down)
        val area = Area(start(seen.x, seen.w, w, macW, density), start(seen.y, seen.h, h, macH, density), w, h)
        return Cut(if (covers(area, seen)) area else seen, across, down)
    }

    private fun even(pixels: Float) = ceil((pixels - 0.01f) / 2).toInt() * 2

    /** On a whole pixel of the Mac, and with the margin where there is something to see. */
    private fun start(from: Float, size: Float, taken: Float, mac: Float, density: Float): Float {
        val middle = from - (taken - size) / 2
        val inside = if (taken <= mac) middle.coerceIn(0f, mac - taken) else middle
        return floor(inside * density + 0.01f) / density
    }

    private fun covers(area: Area, seen: Area): Boolean {
        fun covers(from: Float, size: Float, at: Float, length: Float, mac: Float) = from <= max(at, 0f) + 0.01f && from + size >= min(at + length, mac) - 0.01f
        return covers(area.x, area.w, seen.x, seen.w, macW) && covers(area.y, area.h, seen.y, seen.h, macH)
    }

    private fun slide(now: Float, from: Float, to: Float, room: Float, most: Float): Float {
        val zone = room / 4
        if (to > from && to > room - zone) { val start = max(from, room - zone); return now + (most - now) * (to - start) / (room - start) }
        if (to < from && to < zone) { val start = min(from, zone); return now - now * (start - to) / start }
        return now
    }

    private fun follow() {
        val edge = min(width, free) * 0.12f / scale
        x = x.coerceIn(min(pointerX + edge - width / scale, pointerX - edge), max(pointerX + edge - width / scale, pointerX - edge))
        y = y.coerceIn(min(pointerY + edge - free / scale, pointerY - edge), max(pointerY + edge - free / scale, pointerY - edge))
        settle()
    }

    private fun settle() {
        fun keep(at: Float, mac: Float, seen: Float) = if (mac <= seen) (mac - seen) / 2 else at.coerceIn(0f, mac - seen)
        x = keep(x, macW, width / scale)
        y = keep(y, macH, free / scale)
    }

    private companion object {
        const val MAX = 6f
        const val MOST_EXTRA = 1.25f // pixels in each direction. More costs too much on every new page
        const val MOST_MARGIN = 1.4f
    }
}

/** A video frame carries only two bits of its request number, so at most three requests may be unanswered. */
class Views {
    private val areas = arrayOfNulls<Area>(4)
    private var asked = 0
    private var shown = 0

    @Synchronized fun ask(area: Area): Int? {
        if (asked - shown >= 3) return null
        asked++
        areas[asked and 3] = area
        return asked
    }

    /** A new connection never answers the old one's requests. */
    @Synchronized fun startOver() { shown = asked }

    @Synchronized fun arrived(tag: Int): Area? {
        shown = asked - ((asked - tag) and 3)
        return areas[tag]
    }
}
