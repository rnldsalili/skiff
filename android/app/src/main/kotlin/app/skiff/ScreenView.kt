package app.skiff

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.opengl.EGL14
import android.opengl.EGLExt
import android.opengl.GLES11Ext
import android.opengl.GLES20
import android.opengl.GLSurfaceView
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.view.Choreographer
import android.view.HapticFeedbackConstants
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.PixelCopy
import android.view.Surface
import android.view.ViewConfiguration
import android.widget.FrameLayout
import android.widget.ImageView
import org.json.JSONArray
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sqrt

@SuppressLint("ViewConstructor")
class ScreenView(context: Context, private val send: (channel: String, message: JSONObject) -> Unit) : FrameLayout(context) {
    private val texture = SurfaceTexture(false)
    val surface = Surface(texture)
    val camera = Camera()
    internal val views = Views()
    private val picture = Picture()
    private val frames = HandlerThread("frames", Process.THREAD_PRIORITY_DISPLAY).apply { start() } // so that video doesn't wait for a busy main thread
    private val video = GLSurfaceView(context).apply {
        setEGLContextClientVersion(2)
        setEGLConfigChooser(false)
        preserveEGLContextOnPause = true
        setRenderer(picture)
        renderMode = GLSurfaceView.RENDERMODE_WHEN_DIRTY
    }
    private val pointer = ImageView(context).apply { setImageResource(R.drawable.pointer); visibility = INVISIBLE }
    private var number = 0
    private var macDensity = 2f // pixels per point
    private var wanted = false
    private val ask = Runnable { wanted = false; askForView() }
    private var asked: Cut? = null
    /** Whether fewer pixels now matter more than the Mac's own. */
    var isSlow = false
        set(value) {
            if (value == field) return
            field = value
            if (!wanted) { wanted = true; postDelayed(ask, 50) }
        }

    init {
        addView(video)
        addView(pointer, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        contentDescription = "The Mac's screen"
    }

    fun release() {
        video.onPause()
        frames.quit()
        surface.release()
        texture.release()
    }

    fun setMac(w: Float, h: Float, x: Float, y: Float, pixelsAcross: Int) {
        macDensity = pixelsAcross / w
        camera.setMac(w, h, x, y)
        views.startOver()
        asked = null
        pointer.visibility = VISIBLE
        changed(isNew = true)
        removeCallbacks(ask); ask.run()
    }

    fun setCovered(pixels: Int) {
        camera.setCovered(pixels.toFloat())
        caret?.let(camera::reveal)
        changed()
    }

    private var caret: Area? = null // where text goes, while the user types
    fun follow(text: Area) { caret = text; camera.reveal(text); changed() }
    fun forgetText() { caret = null }

    /** Whether the Mac may move a finger's tap to the button right next to it. */
    var isSmart = false
    private val reach get() = 8 * resources.displayMetrics.density / camera.scale

    /** The Mac moved the click with this [number]. By now the finger may have gone on. */
    fun landed(number: Int, x: Float, y: Float) {
        if (number != this.number - 1) return
        camera.placePointer(x, y)
        changed()
    }

    fun show(area: Area) { camera.show(area); changed(); sendMove() }
    fun showAll() { camera.showAll(); changed() }

    fun copy(area: Area, then: (Bitmap?) -> Unit) {
        val at = Rect(((area.x - camera.x) * camera.scale).roundToInt(), ((area.y - camera.y) * camera.scale).roundToInt(), 0, 0)
        at.right = minOf(width, at.left + (area.w * camera.scale).roundToInt())
        at.bottom = minOf(height, at.top + (area.h * camera.scale).roundToInt())
        runCatching {
            val picture = Bitmap.createBitmap(at.width(), at.height(), Bitmap.Config.ARGB_8888)
            PixelCopy.request(video, at, picture, { result -> then(picture.takeIf { result == PixelCopy.SUCCESS }) }, Handler(Looper.getMainLooper()))
        }.onFailure { then(null) }
    }

    override fun onSizeChanged(w: Int, h: Int, oldW: Int, oldH: Int) {
        super.onSizeChanged(w, h, oldW, oldH)
        camera.setPhone(w.toFloat(), h.toFloat())
        changed()
        // Every new size costs a complete picture, so while a window is being resized wait for the last one.
        removeCallbacks(ask); wanted = true; postDelayed(ask, 200)
    }

    private fun changed(isNew: Boolean = false) {
        if (!camera.isReady) return
        pointer.translationX = (camera.pointerX - camera.x) * camera.scale
        pointer.translationY = (camera.pointerY - camera.y) * camera.scale
        val seen = camera.seen
        if (picture.look(seen) || isNew) {
            video.requestRender()
            if (!wanted) { wanted = true; postDelayed(ask, 50) }
        }
    }

    private fun askForView() {
        if (!camera.isReady) { wanted = false; return }
        // More pixels than this costs bandwidth without making text easier to read.
        val useful = minOf(maxOf(1080f / minOf(width, height), 2.625f / resources.displayMetrics.density), macDensity / camera.fit)
        val encodable = minOf(4096f / maxOf(width, height), sqrt(4096f * 2304 / (width.toFloat() * height)))
        val most = minOf(1f, useful, encodable)
        val cut = camera.cut(macDensity, most * Decoder.limit(width * most, height * most)) { !isSlow && it <= encodable && Decoder.limit(width * it, height * it) == 1f }
        if (cut == asked) { wanted = false; return }
        val id = views.ask(cut.area) ?: run { wanted = true; postDelayed(ask, 50); return }
        asked = cut
        val area = cut.area
        send("control", JSONObject().put("t", "view").put("n", id).put("x", area.x).put("y", area.y).put("w", area.w).put("h", area.h).put("pw", cut.across).put("ph", cut.down))
    }

    private val slop = ViewConfiguration.get(context).scaledTouchSlop
    private enum class Mode { Idle, Press, Move, Drag, TwoFingers, Scroll, Zoom }
    private var mode = Mode.Idle
    private var startX = 0f
    private var startY = 0f
    private var lastX = 0f
    private var lastY = 0f
    private var startSpan = 0f
    private var lastSpan = 0f
    private var downAt = 0L
    private var lastTime = 0L
    private var lastTapAt = 0L
    private var taps = 0
    private var flingX = 0f
    private var flingY = 0f
    private val hold = Runnable {
        mode = Mode.Drag
        performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        button("down", "left", 1)
    }
    private val fling = object : Choreographer.FrameCallback {
        override fun doFrame(time: Long) {
            flingX *= 0.95f; flingY *= 0.95f
            if (hypot(flingX, flingY) < 1f) return
            scroll(flingX, flingY)
            Choreographer.getInstance().postFrameCallback(this)
        }
    }

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        // Android reports two fingers moving on a trackpad as one finger dragging, marked like this.
        val isSwipe = event.classification == MotionEvent.CLASSIFICATION_TWO_FINGER_SWIPE
        if (!isSwipe && event.classification != MotionEvent.CLASSIFICATION_PINCH && (event.isFromSource(InputDevice.SOURCE_MOUSE) || isPen(event))) return pointed(event)
        val count = event.pointerCount
        val x = (0 until count).sumOf { event.getX(it).toDouble() }.toFloat() / count
        val y = (0 until count).sumOf { event.getY(it).toDouble() }.toFloat() / count
        val span = if (count > 1) hypot(event.getX(0) - event.getX(1), event.getY(0) - event.getY(1)) else 0f
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                requestUnbufferedDispatch(event)
                Choreographer.getInstance().removeFrameCallback(fling)
                mode = if (isSwipe) Mode.Scroll else Mode.Press
                downAt = event.eventTime
                startX = x; startY = y
                flingX = 0f; flingY = 0f
                if (!isSwipe) {
                    pointer.visibility = VISIBLE
                    postDelayed(hold, 400)
                    if (isSmart) send("control", JSONObject().put("t", "aim").put("x", camera.pointerX).put("y", camera.pointerY).put("w", reach)) // now, so that the tap has no need to wait
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> if (mode == Mode.Press || mode == Mode.Move) {
                removeCallbacks(hold)
                mode = Mode.TwoFingers
                startX = x; startY = y; startSpan = span
            }
            MotionEvent.ACTION_MOVE -> moved(x, y, if (isSwipe) 1f else span, event.eventTime)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                removeCallbacks(hold)
                val isTap = event.actionMasked == MotionEvent.ACTION_UP && event.eventTime - downAt < 300
                when (mode) {
                    Mode.Drag -> button("up", "left", 1)
                    Mode.Press -> if (isTap) {
                        taps = if (downAt - lastTapAt < 300) taps + 1 else 1
                        lastTapAt = event.eventTime
                        button("down", "left", taps, isTap = isSmart); button("up", "left", taps)
                    }
                    Mode.TwoFingers -> if (isTap) { button("down", "right", 1); button("up", "right", 1) }
                    Mode.Scroll -> Choreographer.getInstance().postFrameCallback(fling)
                    else -> {}
                }
                mode = Mode.Idle
            }
        }
        // Lifting one of two fingers moves their middle, which must not count as movement.
        if (event.actionMasked != MotionEvent.ACTION_MOVE) { lastX = x; lastY = y; lastSpan = span; lastTime = event.eventTime }
        if (event.actionMasked == MotionEvent.ACTION_POINTER_UP) skipNext = true
        return true
    }

    private var skipNext = false

    private fun moved(x: Float, y: Float, span: Float, time: Long) {
        if (skipNext) { skipNext = false; lastX = x; lastY = y; lastSpan = span; return }
        val far = hypot(x - startX, y - startY) > slop
        if (mode == Mode.Press && far) { removeCallbacks(hold); mode = Mode.Move }
        if (mode == Mode.TwoFingers) {
            if (abs(span - startSpan) > slop * 2) mode = Mode.Zoom else if (far) mode = Mode.Scroll
        }
        val dx = x - lastX
        val dy = y - lastY
        when (mode) {
            Mode.Move, Mode.Drag -> {
                val speed = hypot(dx, dy) / (time - lastTime).coerceAtLeast(1) / resources.displayMetrics.density
                val gain = (0.6f + speed * 0.7f).coerceAtMost(2.2f)
                caret = null
                camera.movePointer(dx * gain, dy * gain)
                changed()
                sendMove()
            }
            Mode.Scroll -> if (span > 0) {
                flingX = flingX * 0.6f + dx * 0.4f; flingY = flingY * 0.6f + dy * 0.4f
                scroll(dx, dy)
            }
            Mode.Zoom -> if (span > 0 && lastSpan > 0) { camera.pinch(span / lastSpan, x, y, dx, dy); changed() }
            else -> return // keep the start, so a slow drift still counts
        }
        lastX = x; lastY = y; lastSpan = span; lastTime = time
    }

    private var pressed = 0

    private fun isPen(event: MotionEvent) = event.getToolType(0).let { it == MotionEvent.TOOL_TYPE_STYLUS || it == MotionEvent.TOOL_TYPE_ERASER }

    override fun onGenericMotionEvent(event: MotionEvent) = if (event.isFromSource(InputDevice.SOURCE_CLASS_POINTER)) pointed(event) else super.onGenericMotionEvent(event)

    private fun pointed(event: MotionEvent): Boolean {
        if (event.actionMasked == MotionEvent.ACTION_SCROLL) {
            val up = event.getAxisValue(MotionEvent.AXIS_VSCROLL)
            if (event.metaState and KeyEvent.META_CTRL_ON != 0) { camera.pinch(1.15f.pow(up), event.x, event.y, 0f, 0f); changed() }
            else wheel(-event.getAxisValue(MotionEvent.AXIS_HSCROLL) * WHEEL_STEP, up * WHEEL_STEP)
            return true
        }
        when (event.actionMasked) {
            MotionEvent.ACTION_HOVER_ENTER -> requestUnbufferedDispatch(InputDevice.SOURCE_CLASS_POINTER)
            MotionEvent.ACTION_HOVER_EXIT -> requestUnbufferedDispatch(InputDevice.SOURCE_CLASS_NONE)
            MotionEvent.ACTION_DOWN -> requestUnbufferedDispatch(event)
        }
        val isPen = isPen(event)
        camera.point(event.x, event.y)
        pointer.visibility = if (isPen) VISIBLE else INVISIBLE // Android draws the mouse's own
        changed()
        val now = when {
            event.actionMasked == MotionEvent.ACTION_CANCEL -> 0
            !isPen -> event.buttonState
            event.actionMasked != MotionEvent.ACTION_DOWN && event.actionMasked != MotionEvent.ACTION_MOVE -> 0
            event.buttonState and MotionEvent.BUTTON_STYLUS_PRIMARY != 0 -> MotionEvent.BUTTON_SECONDARY
            else -> MotionEvent.BUTTON_PRIMARY
        }
        if (now == pressed) sendMove()
        for ((mask, name) in BUTTONS) {
            if ((now xor pressed) and mask == 0) continue
            val isDown = now and mask != 0
            if (isDown) {
                taps = if (event.eventTime - downAt < 400 && hypot(event.x - startX, event.y - startY) < slop) taps + 1 else 1
                downAt = event.eventTime; startX = event.x; startY = event.y
            }
            button(if (isDown) "down" else "up", name, taps, Typing.held(event.metaState))
        }
        pressed = now
        return true
    }

    private fun at(type: String) = JSONObject().put("t", type).put("x", camera.pointerX).put("y", camera.pointerY).put("n", ++number)
    private var movedAt = 0L
    private val move = Runnable { movedAt = SystemClock.uptimeMillis(); send("pointer", at("move")) }
    /** At most every 4 ms. A gaming mouse reports 1000 moves a second, which would fill a slow line. */
    private fun sendMove() {
        removeCallbacks(move)
        val early = movedAt + 4 - SystemClock.uptimeMillis()
        if (early > 0) postDelayed(move, early) else move.run()
    }
    private fun button(type: String, name: String, clicks: Int, held: List<String> = emptyList(), isTap: Boolean = false) =
        send("control", at(type).put("b", name).put("c", clicks).put("m", JSONArray(held)).apply { if (isTap) put("on", true) })
    private fun scroll(dx: Float, dy: Float) = wheel(dx / camera.scale, dy / camera.scale)
    private fun wheel(x: Float, y: Float) = send("control", JSONObject().put("t", "scroll").put("x", x).put("y", y))

    private inner class Picture : GLSurfaceView.Renderer {
        private val waiting = AtomicInteger()
        private val transform = FloatArray(16)
        private var placeAt = 0
        private var transformAt = 0
        private var width = 0
        private var height = 0
        private var frame: Area? = null
        @Volatile private var seen: Area? = null
        private val corners = ByteBuffer.allocateDirect(32).order(ByteOrder.nativeOrder()).asFloatBuffer().put(floatArrayOf(0f, 0f, 1f, 0f, 0f, 1f, 1f, 1f))

        fun look(area: Area): Boolean = (seen != area).also { seen = area }

        override fun onSurfaceCreated(gl: GL10?, config: EGLConfig?) {
            val name = IntArray(1).also { GLES20.glGenTextures(1, it, 0) }[0]
            texture.attachToGLContext(name)
            for (key in intArrayOf(GLES20.GL_TEXTURE_MIN_FILTER, GLES20.GL_TEXTURE_MAG_FILTER)) {
                GLES20.glTexParameteri(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, key, GLES20.GL_LINEAR)
            }
            texture.setOnFrameAvailableListener({ waiting.incrementAndGet(); video.requestRender() }, Handler(frames.looper))
            val program = GLES20.glCreateProgram()
            for ((type, source) in listOf(GLES20.GL_VERTEX_SHADER to VERTEX, GLES20.GL_FRAGMENT_SHADER to FRAGMENT)) {
                val shader = GLES20.glCreateShader(type)
                GLES20.glShaderSource(shader, source)
                GLES20.glCompileShader(shader)
                GLES20.glAttachShader(program, shader)
            }
            GLES20.glBindAttribLocation(program, 0, "corner")
            GLES20.glLinkProgram(program)
            GLES20.glUseProgram(program)
            placeAt = GLES20.glGetUniformLocation(program, "place")
            transformAt = GLES20.glGetUniformLocation(program, "transform")
            GLES20.glEnableVertexAttribArray(0)
            GLES20.glVertexAttribPointer(0, 2, GLES20.GL_FLOAT, false, 0, corners.position(0))
        }

        override fun onSurfaceChanged(gl: GL10?, w: Int, h: Int) { width = w; height = h }

        override fun onDrawFrame(gl: GL10?) {
            // Frames queue up in order, so take them all to land on the newest.
            repeat(waiting.getAndSet(0)) {
                texture.updateTexImage()
                frame = views.arrived((texture.timestamp and 3).toInt()) ?: frame
            }
            GLES20.glClear(GLES20.GL_COLOR_BUFFER_BIT)
            val frame = frame ?: return
            val seen = seen ?: return
            texture.getTransformMatrix(transform)
            GLES20.glUniformMatrix4fv(transformAt, 1, false, transform, 0)
            GLES20.glUniform4f(placeAt, (frame.x - seen.x) / seen.w, (frame.y - seen.y) / seen.h, frame.w / seen.w, frame.h / seen.h)
            GLES20.glViewport(0, 0, width, height)
            GLES20.glDrawArrays(GLES20.GL_TRIANGLE_STRIP, 0, 4)
            // Pictures without a time wait in line, one per refresh. Of those that are due, only the newest is shown.
            EGLExt.eglPresentationTimeANDROID(EGL14.eglGetCurrentDisplay(), EGL14.eglGetCurrentSurface(EGL14.EGL_DRAW), System.nanoTime())
        }
    }

    private companion object {
        const val WHEEL_STEP = 50f // Mac points per notch
        val BUTTONS = listOf(MotionEvent.BUTTON_PRIMARY to "left", MotionEvent.BUTTON_SECONDARY to "right", MotionEvent.BUTTON_TERTIARY to "middle")
        const val VERTEX = """
            attribute vec2 corner; uniform vec4 place; uniform mat4 transform; varying vec2 at;
            void main() {
                vec2 p = place.xy + corner * place.zw;
                gl_Position = vec4(p.x * 2.0 - 1.0, 1.0 - p.y * 2.0, 0.0, 1.0);
                at = (transform * vec4(corner.x, 1.0 - corner.y, 0.0, 1.0)).xy;
            }"""
        const val FRAGMENT = """
            #extension GL_OES_EGL_image_external : require
            precision mediump float; varying vec2 at; uniform samplerExternalOES picture;
            void main() { gl_FragColor = texture2D(picture, at); }"""
    }
}
