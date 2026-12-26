package app.skiff

import android.app.Activity
import android.content.Intent
import android.os.Build
import android.os.SystemClock
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.widget.FrameLayout
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class GestureTest {
    private val phone = InstrumentationRegistry.getInstrumentation()
    private val sent = mutableListOf<JSONObject>()
    private lateinit var view: ScreenView
    private val types get() = sent.map { it.getString("t") }

    private lateinit var activity: Activity

    /** On a real screen, because Android only runs a view's timers there. */
    @Before fun open() {
        activity = phone.startActivitySync(Intent(phone.targetContext, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        phone.runOnMainSync {
            view = ScreenView(activity) { _, message ->
                sent += message
                if (message.getString("t") == "view") view.views.arrived(message.getInt("n") and 3)
            }
            activity.addContentView(view, FrameLayout.LayoutParams(1080, 2400))
        }
        phone.waitForIdleSync()
        phone.runOnMainSync { view.setMac(1512f, 982f, 700f, 500f, 3024) }
        SystemClock.sleep(300) // a new size settles for 200 ms before the view asks for it
        phone.runOnMainSync { sent.clear() }
    }

    @After fun close() = phone.runOnMainSync { activity.finish() }

    private fun touch(vararg steps: List<Pair<Int, Int>>, holdMs: Long = 0, stepMs: Long = 10, pauseMs: Long = 0) {
        val start = SystemClock.uptimeMillis()
        var time = start
        var before = 0
        fun send(action: Int, fingers: List<Pair<Int, Int>>) = phone.runOnMainSync {
            val ids = Array(fingers.size) { MotionEvent.PointerProperties().apply { id = it; toolType = MotionEvent.TOOL_TYPE_FINGER } }
            val spots = Array(fingers.size) { MotionEvent.PointerCoords().apply { x = fingers[it].first.toFloat(); y = fingers[it].second.toFloat(); pressure = 1f; size = 1f } }
            MotionEvent.obtain(start, time, action, fingers.size, ids, spots, 0, 0, 1f, 1f, 0, 0, 0, 0).let { view.onTouchEvent(it); it.recycle() }
        }
        for (fingers in steps) {
            while (before < fingers.size) {
                send(if (before == 0) MotionEvent.ACTION_DOWN else MotionEvent.ACTION_POINTER_DOWN or (before shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), fingers.take(before + 1))
                before++
                if (before == 1 && holdMs > 0) { SystemClock.sleep(holdMs); time += holdMs }
            }
            SystemClock.sleep(pauseMs)
            time += stepMs
            send(MotionEvent.ACTION_MOVE, fingers)
        }
        for (left in before downTo 2) send(MotionEvent.ACTION_POINTER_UP or ((left - 1) shl MotionEvent.ACTION_POINTER_INDEX_SHIFT), steps.last().take(left))
        send(MotionEvent.ACTION_UP, steps.last().take(1))
    }

    private fun path(vararg from: Pair<Int, Int>, dx: Int, dy: Int) =
        Array(11) { step -> from.map { (x, y) -> x + dx * step / 10 to y + dy * step / 10 } }

    @Test fun oneFingerMovesThePointerWithoutClicking() {
        touch(*path(500 to 500, dx = 200, dy = 0))
        assertEquals(setOf("move"), types.toSet())
        assertTrue(view.camera.pointerX > 800)
        assertEquals(sent.map { it.getInt("n") }.sorted(), sent.map { it.getInt("n") })
    }

    @Test fun aSlowLinkGetsFewerPixelsUntilItIsFastAgain() {
        fun asked(waitMs: Long = 5000, change: () -> Unit): List<List<Int>> {
            phone.runOnMainSync { sent.clear(); change() }
            val end = SystemClock.uptimeMillis() + waitMs
            var views = emptyList<List<Int>>()
            while (views.isEmpty() && SystemClock.uptimeMillis() < end) {
                SystemClock.sleep(20)
                phone.runOnMainSync { views = sent.filter { it.getString("t") == "view" }.map { view -> listOf("w", "pw").map(view::getInt) } }
            }
            return views
        }
        val exact = asked { view.camera.fills = true; view.setMac(600f, 1110f, 300f, 500f, 1200) }
        assertEquals(listOf(listOf(600, 1200)), exact)
        assertEquals(listOf(listOf(600, 1080)), asked { view.isSlow = true })
        assertEquals(emptyList<List<Int>>(), asked(waitMs = 300) { view.isSlow = true })
        assertEquals(exact, asked { view.isSlow = false })
    }

    @Test fun tapsCountUpToADoubleClick() {
        touch(listOf(500 to 500)); touch(listOf(500 to 500))
        assertEquals(listOf("down", "up", "down", "up"), types)
        assertEquals(listOf(1, 1, 2, 2), sent.map { it.getInt("c") })
    }

    @Test fun onlyATapMayLandOnAButtonNextToIt() {
        view.isSmart = true
        touch(listOf(500 to 500))
        assertEquals(listOf("aim", "down", "up"), types)
        assertTrue(sent[1].getBoolean("on"))
        assertEquals(sent[0].getDouble("x"), sent[1].getDouble("x"), 0.0)
        phone.runOnMainSync { view.landed(sent[1].getInt("n"), 20f, 30f) }
        assertEquals(20f, view.camera.pointerX, 0f)
        sent.clear()
        touch(*path(500 to 500, dx = 200, dy = 0), holdMs = 600)
        assertEquals("down", types[1]); assertTrue("a drag starts exactly where it is", !sent[1].has("on"))
    }

    @Test fun holdingThenMovingDrags() {
        touch(*path(500 to 500, dx = 200, dy = 0), holdMs = 600)
        assertEquals("down", types.first()); assertEquals("up", types.last()); assertTrue("move" in types)
        assertEquals(1, types.count { it == "down" })
    }

    @Test fun twoFingerTapIsARightClick() {
        touch(listOf(400 to 500, 600 to 500))
        assertEquals(listOf("down", "up"), types)
        assertEquals("right", sent[0].getString("b"))
    }

    @Test fun twoFingersScrollTheWayTheyMove() {
        touch(*path(400 to 900, 600 to 900, dx = 0, dy = -400))
        assertEquals(setOf("scroll"), types.toSet())
        val total = sent.sumOf { it.getDouble("y") } * view.camera.scale
        assertTrue("scrolled $total", total in -401.0..-300.0)
    }

    @Test fun pinchZoomsHereAndAsksForThatPart() {
        val fit = view.camera.scale
        touch(*Array(11) { listOf(500 - it * 30 to 1200, 580 + it * 30 to 1200) }, pauseMs = 30)
        assertTrue("zoomed ${view.camera.scale / fit}", view.camera.scale > fit * 2)
        SystemClock.sleep(150)
        phone.waitForIdleSync()
        val asked = sent.last { it.getString("t") == "view" }
        assertEquals(1080 / view.camera.scale, asked.getDouble("w").toFloat(), 1f)
        assertTrue(types.toString(), types.none { it == "down" || it == "scroll" })
    }

    private fun point(action: Int, x: Int, y: Int, buttons: Int = 0, tool: Int = MotionEvent.TOOL_TYPE_MOUSE, meta: Int = 0, wheel: Float = 0f, classification: Int = 0) = phone.runOnMainSync {
        val ids = arrayOf(MotionEvent.PointerProperties().apply { id = 0; toolType = tool })
        val spots = arrayOf(MotionEvent.PointerCoords().apply { this.x = x.toFloat(); this.y = y.toFloat(); setAxisValue(MotionEvent.AXIS_VSCROLL, wheel) })
        val source = if (tool == MotionEvent.TOOL_TYPE_STYLUS) InputDevice.SOURCE_STYLUS else InputDevice.SOURCE_MOUSE
        val now = SystemClock.uptimeMillis()
        val event = if (Build.VERSION.SDK_INT >= 34) MotionEvent.obtain(now, now, action, 1, ids, spots, meta, buttons, 1f, 1f, 0, 0, source, 0, 0, classification)!!
        else MotionEvent.obtain(now, now, action, 1, ids, spots, meta, buttons, 1f, 1f, 0, 0, source, 0)
        if (action in listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_MOVE, MotionEvent.ACTION_UP)) view.onTouchEvent(event) else view.onGenericMotionEvent(event)
        event.recycle()
    }

    @Test fun aMousePointsAndClicksWhereItIs() {
        point(MotionEvent.ACTION_HOVER_MOVE, 540, 1200)
        assertEquals(listOf("move"), types)
        assertEquals("the middle of the Mac", 756f, view.camera.pointerX, 1f)
        assertEquals(491f, view.camera.pointerY, 1f)
        for (n in 1..2) { point(MotionEvent.ACTION_DOWN, 540, 1200, MotionEvent.BUTTON_PRIMARY, meta = KeyEvent.META_META_ON); point(MotionEvent.ACTION_UP, 540, 1200) }
        val clicks = sent.drop(1)
        assertEquals(listOf("down", "up", "down", "up"), clicks.map { it.getString("t") })
        assertEquals(listOf(1, 1, 2, 2), clicks.map { it.getInt("c") })
        assertEquals("cmd", clicks[0].getJSONArray("m").getString(0))
        sent.clear()
        point(MotionEvent.ACTION_DOWN, 540, 1200, MotionEvent.BUTTON_SECONDARY)
        point(MotionEvent.ACTION_MOVE, 600, 1200, MotionEvent.BUTTON_SECONDARY)
        point(MotionEvent.ACTION_UP, 600, 1200)
        assertEquals(listOf("down", "move", "up"), types)
        assertEquals("right", sent[0].getString("b"))
    }

    @Test fun wheelsScrollAndZoom() {
        point(MotionEvent.ACTION_SCROLL, 540, 1200, wheel = -1f)
        assertEquals(listOf("scroll"), types)
        assertEquals(-50.0, sent[0].getDouble("y"), 0.1)
        val before = view.camera.scale
        point(MotionEvent.ACTION_SCROLL, 540, 1200, wheel = 3f, meta = KeyEvent.META_CTRL_ON)
        assertTrue(view.camera.scale > before * 1.4f)
        assertEquals(1, types.count { it == "scroll" })
    }

    @Test fun twoFingersOnATrackpadScroll() {
        assumeTrue(Build.VERSION.SDK_INT >= 34)
        val swipe = MotionEvent.CLASSIFICATION_TWO_FINGER_SWIPE
        point(MotionEvent.ACTION_DOWN, 540, 1200, tool = MotionEvent.TOOL_TYPE_FINGER, classification = swipe)
        for (y in 1190 downTo 1100 step 10) point(MotionEvent.ACTION_MOVE, 540, y, tool = MotionEvent.TOOL_TYPE_FINGER, classification = swipe)
        assertEquals(setOf("scroll"), types.toSet())
        assertEquals(-100.0, sent.sumOf { it.getDouble("y") } * view.camera.scale, 1.0)
    }

    @Test fun aPenClicksWhereItTouches() {
        point(MotionEvent.ACTION_HOVER_MOVE, 540, 1200, tool = MotionEvent.TOOL_TYPE_STYLUS)
        point(MotionEvent.ACTION_DOWN, 540, 1200, tool = MotionEvent.TOOL_TYPE_STYLUS)
        point(MotionEvent.ACTION_UP, 540, 1200, tool = MotionEvent.TOOL_TYPE_STYLUS)
        assertEquals(listOf("move", "down", "up"), types)
    }
}
