package app.skiff

import android.annotation.SuppressLint
import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.util.Base64
import android.util.Log
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.toArgb
import androidx.core.content.edit
import org.json.JSONArray
import org.json.JSONObject
import org.unifiedpush.android.connector.data.PushEndpoint
import java.security.PrivateKey
import kotlin.concurrent.thread

data class Display(val number: Long, val name: String)

/** One terminal on the Mac, with the folder it is in and what it runs. */
data class Shell(val number: Int, val folder: String, val command: String?, val needsUser: Boolean) {
    val name get() = if (command == null) folder else "$command · $folder"
}

/** The one to show instead of [shown], if that was closed. */
fun neighbor(shown: Int?, before: List<Shell>, now: List<Shell>): Shell? {
    val index = before.indexOfFirst { it.number == shown }
    return if (index < 0 || now.any { it.number == shown }) null else now.getOrNull(index) ?: now.lastOrNull()
}

/** Whether the Mac shows another terminal than the [asked] one, because that is gone. */
fun isAnother(asked: Int?, shown: Int) = asked != null && asked != NEW && asked != shown

private const val NEW = 0 // asks for a new terminal

data class Transfer(val name: String, val number: Int, val count: Int, val percent: Int)

enum class Shortcut(val label: String, val spoken: String) {
    App("last app", "Switch to the last app"), Mission("windows", "Show all windows on the Mac"), Search("search", "Search on the Mac"),
    Copy("copy", "Copy on the Mac"), Paste("paste", "Paste on the Mac"), Undo("undo", "Undo on the Mac");

    fun messages(): List<JSONObject> {
        fun key(name: String) = listOf(JSONObject().put("t", "key").put("s", name).put("m", JSONArray(listOf("cmd"))))
        fun code(code: Int, isDown: Boolean, held: List<String>) = JSONObject().put("t", "code").put("c", code).put("on", isDown).put("m", JSONArray(held))
        return when (this) {
            // macOS only switches when the Command key itself is let go.
            App -> listOf(code(COMMAND, true, listOf("cmd")), code(TAB, true, listOf("cmd")), code(TAB, false, listOf("cmd")), code(COMMAND, false, emptyList()))
            Mission -> listOf(JSONObject().put("t", "do").put("s", "mission"))
            Search -> key("space")
            Copy -> key("c")
            Paste -> key("v")
            Undo -> key("z")
        }
    }

    private companion object { const val COMMAND = 55; const val TAB = 48 } // the Mac's key codes
}

/** A message over 256 KB closes the connection, and line breaks and quotes take more room in one. */
fun fitsMessage(text: String) = JSONObject.quote(text).toByteArray().size <= 250_000

/** Keeps Android from showing what was copied. This is ClipDescription.EXTRA_IS_SENSITIVE, which only Android 13 and up has. */
fun ClipData.markSecret() = apply { description.extras = PersistableBundle().apply { putBoolean("android.content.extra.IS_SENSITIVE", true) } }

class Session(private val context: Activity, fleet: Fleet, val mac: Device, val key: PrivateKey, take: Boolean, private val onEnd: (Session, why: String) -> Unit) : Link.Listener, Alerts.Listener {
    var status by mutableStateOf(Link.Status.Connecting); private set
    var stats by mutableStateOf(""); private set
    var isLate by mutableStateOf(false); private set
    var note by mutableStateOf<String?>(null)
    var modifiers by mutableStateOf(emptyList<String>()); private set
    var inTerminal by mutableStateOf(false); private set
    /** Empty if the Mac's Skiff is too old for several. */
    var shells by mutableStateOf(emptyList<Shell>()); private set
    var shell by mutableStateOf<Int?>(null); private set
    private var knowsShells = false
    private var asked: Int? = null
    @Volatile private var request = 0
    @Volatile private var isHeld = false
    var hasPicture by mutableStateOf(false); private set
    var displays by mutableStateOf(emptyList<Display>()); private set
    var display by mutableStateOf(0L); private set
    var transfer by mutableStateOf<Transfer?>(null); private set
    var hasSound by mutableStateOf(false); private set
    /** Null if the Mac's Skiff is too old to send alerts. */
    var alertKey by mutableStateOf<String?>(null); private set
    var hasAlerts by mutableStateOf(Alerts.isOn(context, mac.id)); private set
    private val settings = context.getSharedPreferences("screen", 0)
    /** Whether the Mac adds a display in the shape of this screen. Null if it can't. */
    var isShaped by mutableStateOf<Boolean?>(null); private set
    private var offersShape = false
    private var shape: Shape? = null // what the Mac was asked for
    private var room: Shape? = null
    /** Null if the Mac's Skiff is too old for it. */
    var isSmart by mutableStateOf<Boolean?>(null); private set
    private var isTurningAlertsOn = false
    private var picked: Long? = null
    private var wantsClipboard = false // the Mac may answer once, but never fill this clipboard by itself
    @Volatile private var speaker: Speaker? = null
    private var sender: FileSender? = null
    private var outbox: Shared? = null
    @Volatile private var unsent: Shared? = null
    private var terminalSize: Pair<Int, Int>? = null
    private val main = Handler(Looper.getMainLooper())
    val screen = ScreenView(context) { channel, message -> link.send(channel, message) }
    val typing = Typing(context, ::text, ::key)
    val terminal by lazy { terminalPage(context) }
    private val link: Link = Link(context, fleet, mac.id, key, take, screen.surface, this)

    /** [isDone] means that the user is done, rather than only away for a moment. */
    fun close(isDone: Boolean): Shared? {
        Alerts.listener = null
        Alerts.watching = null
        if (hasSound) hush()
        sender?.cancel()
        fun release() {
            link.close()
            screen.release()
            if (terminalSize != null) terminal.destroy()
        }
        if (isDone && link.send("control", JSONObject().put("t", "bye").put("s", "closed"))) main.postDelayed(::release, 250) // or it would never leave
        else release()
        return outbox ?: unsent
    }

    override fun onStatus(status: Link.Status) {
        this.status = status
        wantsClipboard = false
        watch()
        if (status != Link.Status.Connected) { sender?.lost(); return }
        if (note == LIMITED) note = null
        knowsShells = false
        offersShape = false; shape = null
        screen.isSmart = false
        if (inTerminal) attachTerminal()
        if (hasSound) control("sound") { put("on", true) }
        outbox?.let { outbox = null; send(it) }
    }

    override fun onStats(text: String, isLate: Boolean) { stats = text; this.isLate = isLate }
    override fun onLimited() { note = LIMITED }
    override fun onEnd(why: String) { main.post { onEnd(this, why) } }
    override fun onSound(message: ByteArray) { speaker?.put(message) }
    override fun onFiles(message: JSONObject) { sender?.answer(message) }

    override fun onMessage(message: JSONObject) {
        fun number(name: String) = message.getDouble(name).toFloat()
        when (message.optString("t")) {
            "shape" -> shaped(message.optBoolean("on"))
            "touch" -> setSmart(!settings.getBoolean(EXACT, false))
            "hit" -> screen.landed(message.getInt("n"), number("x"), number("y"))
            "caret" -> if (!inTerminal) {
                screen.follow(Area(number("x"), number("y"), number("w"), number("h")))
                if (message.optBoolean("on")) typing.open()
            }
            "screen" -> { hasPicture = true; screen.camera.fills = shape == Shape(message.getInt("w"), message.getInt("h")); screen.setMac(number("w"), number("h"), number("x"), number("y"), message.getInt("pw")) }
            "window" -> screen.show(Area(number("x"), number("y"), number("w"), number("h")))
            "note" -> { note = message.optString("s"); wantsClipboard = false }
            "clip" -> if (wantsClipboard) { wantsClipboard = false; keep(message.optString("s"), message.optBoolean("on")) }
            "terminals" -> list(message.optJSONArray("d").objects().map { Shell(it.getInt("n"), it.optString("s"), it.optString("b").ifEmpty { null }, it.optBoolean("on")) })
            "alerts" -> {
                alertKey = message.optString("s")
                if (hasAlerts) askForAlerts() else if (message.optBoolean("on")) control("alerts") { put("on", false) }
            }
            "displays" -> {
                displays = message.optJSONArray("d").objects().map { Display(it.getLong("n"), it.optString("s")) }
                display = message.optLong("n")
                picked?.let { if (it != display && displays.any { other -> other.number == it }) show(it) } // a new connection starts on the main one
            }
        }
    }

    override fun onTerminal(bytes: ByteArray) = terminal.evaluateJavascript("put('${Base64.encodeToString(bytes, Base64.NO_WRAP)}')", null)

    override fun onTerminalShown(message: JSONObject) {
        if (message.optInt("c") != request) return
        val number = message.optInt("n")
        val isLive = message.optBoolean("on")
        terminal.evaluateJavascript(if (isLive) "live()" else "replay()", null)
        if (isLive) return letTypeSoon(number)
        shell = number
        watch()
        if (isAnother(asked, number)) { isHeld = true; note = "That terminal is closed. This is another one." }
    }

    /** What the user types when a terminal ends by itself was meant for that one, so for a second it goes nowhere. */
    private fun letTypeSoon(number: Int) {
        val mine = request
        if (isHeld) main.postDelayed({ if (mine == request) { toTerminal("type") { put("n", number) }; isHeld = false } }, 1000)
    }

    private fun type(bytes: ByteArray) { if (!isHeld) link.send("terminal", bytes) }

    private fun list(now: List<Shell>) {
        val isFirst = !knowsShells
        val neighbor = neighbor(shell, shells, now)
        val isLastClosed = shells.isNotEmpty() && now.isEmpty()
        knowsShells = true
        shells = now
        when {
            !inTerminal -> {}
            isFirst -> attachTerminal()
            isLastClosed -> showTerminal(false)
            neighbor != null -> { attachTerminal(neighbor.number); isHeld = true }
        }
    }

    fun openTerminal() = attachTerminal(NEW)
    fun closeTerminal(shell: Shell) = toTerminal("close") { put("n", shell.number) }

    /** On the channel that typing takes, so that no key can end up in another terminal. Older Macs would type it into their only one. */
    private fun toTerminal(type: String, fill: JSONObject.() -> Unit) { link.send(if (knowsShells) "terminal" else "control", JSONObject().put("t", type).apply(fill)) }

    private fun control(type: String, fill: JSONObject.() -> Unit = {}) = link.send("control", JSONObject().put("t", type).apply(fill))

    fun toggle(modifier: String) { modifiers = if (modifier in modifiers) modifiers - modifier else modifiers + modifier }

    private fun text(text: String) {
        if (!fitsMessage(text)) { note = TOO_LONG; return }
        if (modifiers.isNotEmpty() && text.length == 1) return key(text, emptyList())
        if (inTerminal) type(text.replace("\n", "\r").toByteArray()) else control("text") { put("s", text) }
    }

    fun key(name: String, held: List<String> = emptyList()) {
        val all = (modifiers + held).distinct()
        modifiers = emptyList()
        if (inTerminal) type(Typing.terminalBytes(name, all)) else control("key") { put("s", name).put("m", JSONArray(all)) }
    }

    fun run(shortcut: Shortcut) = shortcut.messages().forEach { link.send("control", it) }
    fun lock() { control("do") { put("s", "lock") } }
    fun fitWindow() { control("fit") { put("w", screen.camera.aspect) } }

    fun show(display: Long) {
        picked = display
        control("display") { put("n", display) }
    }

    private fun setSmart(on: Boolean) { isSmart = on; screen.isSmart = on; control("touch") { put("on", on) } }
    fun toggleSmart() { settings.edit { putBoolean(EXACT, isSmart == true) }; setSmart(isSmart != true) }

    /** The Mac first says that it can. After that, "off" is news only if it was asked for a display. */
    private fun shaped(isOn: Boolean) {
        val hasFailed = !isOn && shape != null
        if (hasFailed) keepShape(false)
        offersShape = true
        if (isShaped == null || hasFailed) isShaped = settings.getBoolean(SHAPED + mac.id, false)
        askForShape()
    }

    private fun keepShape(on: Boolean) = settings.edit { if (on) putBoolean(SHAPED + mac.id, true) else remove(SHAPED + mac.id) }

    fun toggleShape() {
        val on = isShaped != true
        keepShape(on)
        isShaped = on
        picked = null
        if (on) askForShape() else { shape = null; room = null; control("shape") { put("on", false) } }
    }

    /** The part of the screen that a display could fill, whenever that has settled. */
    fun setRoom(shape: Shape?) { room = shape; askForShape() }

    private fun askForShape() {
        val room = room ?: return
        if (!offersShape || isShaped != true || shape?.isLike(room) == true) return
        shape = room
        control("shape") { put("on", true).put("w", room.width).put("h", room.height) }
    }

    private val audio = context.getSystemService(AudioManager::class.java)
    private val focus = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN).setAudioAttributes(Speaker.KIND).setOnAudioFocusChangeListener({ change ->
        when (change) {
            AudioManager.AUDIOFOCUS_LOSS -> if (hasSound) { toggleSound(); note = "The Mac's sound is off, because another app is playing now." }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> speaker?.isMuted = true
            AudioManager.AUDIOFOCUS_GAIN -> speaker?.isMuted = false
        }
    }, main).build()

    fun toggleSound() {
        if (hasSound) hush()
        else if (audio.requestAudioFocus(focus) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) { hasSound = true; speaker = Speaker() }
        else { note = "Another app is using the sound right now, for example a call. Try again after it."; return }
        control("sound") { put("on", hasSound) }
    }

    private fun hush() {
        hasSound = false
        speaker?.close(); speaker = null
        audio.abandonAudioFocusRequest(focus)
    }

    private fun askForAlerts() { Alerts.listener = this; alertKey?.let { Alerts.start(context, mac.id, it) } }

    fun turnAlertsOn() {
        isTurningAlertsOn = true
        askForAlerts()
    }

    fun turnAlertsOff() {
        Alerts.stop(context, mac.id)
        hasAlerts = false
        control("alerts") { put("on", false) }
        note = "Alerts from ${mac.name} are off."
    }

    override fun onAddress(mac: String, address: PushEndpoint) {
        val keys = address.pubKeySet
        if (mac != this.mac.id || keys == null) return
        val isSent = control("alerts") { put("on", true).put("s", address.url).put("m", JSONArray(listOf(keys.pubKey, keys.auth))) }
        if (!isTurningAlertsOn) return
        if (!isSent) return onNoAddress(mac)
        isTurningAlertsOn = false
        hasAlerts = true
        note = "This ${context.here} now tells you when a long command ends or a program needs you."
    }

    override fun onNoAddress(mac: String) {
        if (mac != this.mac.id || !isTurningAlertsOn) return
        isTurningAlertsOn = false
        Alerts.stop(context, mac)
        note = "Alerts couldn't be turned on. They need the internet, and Google Play services or an app such as ntfy."
    }

    private fun watch() {
        val seen = AlertPlace(mac.id, shell).takeIf { inTerminal && status == Link.Status.Connected }
        Alerts.watching = seen
        if (seen != null) Alerts.clear(context, seen)
    }

    private val clipboard get() = context.getSystemService(ClipboardManager::class.java)

    fun askForClipboard() { wantsClipboard = control("getclip") }
    fun sendClipboard() = sendText(clipboard.primaryClip?.getItemAt(0)?.coerceToText(context)?.toString().orEmpty())

    private fun sendText(text: String) {
        note = when {
            text.isEmpty() -> "There's no copied text on this ${context.here}. Copy some first."
            !fitsMessage(text) -> TOO_LONG
            control("clip") { put("s", text) } -> "Copied to ${mac.name}. Tap paste to use it there."
            else -> "The text didn't reach your Mac. Try again."
        }
    }

    private fun keep(text: String, isSecret: Boolean) {
        clipboard.setPrimaryClip(ClipData.newPlainText("Skiff", text).apply { if (isSecret) markSecret() })
        note = "Copied from ${mac.name}."
    }

    fun send(shared: Shared) {
        if (outbox != null || transfer != null && shared.text == null) note = "Skiff is still sending your other files. Wait until they're done, then try again."
        else if (status != Link.Status.Connected) outbox = shared.agreed()
        else if (shared.text != null) sendText(shared.text)
        else sendFiles(shared.files)
    }

    fun cancelTransfer() { sender?.cancel() }

    private fun sendFiles(files: List<Uri>) {
        val sender = FileSender({ bytes, isPiece -> link.send("files", bytes, isPiece) }, { link.waiting("files") })
        this.sender = sender
        transfer = Transfer("", 1, files.size, 0)
        unsent = Shared(files, null, isAgreed = true)
        thread(name = "files") {
            var arrived = 0
            var name = ""
            val problem = try {
                for (n in 0 until 100) if (link.canSend("files")) break else Thread.sleep(50) // it opens right after the connection
                for (file in files) {
                    val (title, size) = sender.describe(context.contentResolver, file)
                    var percent = -1
                    name = FileSender.open(context.contentResolver, file).use { stream ->
                        sender.send(title, size, stream) { sent ->
                            val now = if (size > 0) (sent * 100 / size).toInt() else 100
                            if (now != percent) { percent = now; main.post { transfer = Transfer(title, arrived + 1, files.size, now) } }
                        }
                    }
                    arrived++
                    unsent = Shared(files.drop(arrived), null, isAgreed = true)
                }
                null
            } catch (e: Problem) { e.message } catch (e: Exception) {
                Log.e("Skiff", "Could not send a file", e)
                "Skiff couldn't read the file. Save it on this ${context.here} first, then send it from there."
            }
            main.post {
                transfer = null
                unsent = null
                note = when {
                    problem != null -> if (files.size > 1) "$arrived of ${files.size} files arrived. $problem" else problem
                    files.size == 1 -> "“$name” is in the Downloads folder on ${mac.name}."
                    else -> "${files.size} files are in the Downloads folder on ${mac.name}."
                }
            }
        }
    }

    fun showTerminal(on: Boolean, number: Int? = null) {
        inTerminal = on
        if (number != null) shell = number
        watch()
        if (on) attachTerminal() else toTerminal("terminal") { put("on", false) }
    }

    private fun attachTerminal(number: Int? = shell) {
        val (cols, rows) = terminalSize ?: return
        request++
        asked = number
        isHeld = false
        terminal.evaluateJavascript("${if (knowsShells) "leave" else "clear"}($request)", null) // the Mac replays the recent output
        toTerminal("terminal") { put("on", true).putOpt("n", number).put("c", request).put("w", cols).put("h", rows) }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun terminalPage(context: Context) = WebView(context).apply {
        settings.javaScriptEnabled = true // only ever runs the page inside this app
        settings.allowContentAccess = false
        layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT) // otherwise the page thinks it has no height
        isFocusable = false // typing goes to our own keyboard view
        setBackgroundColor(TERMINAL.toArgb())
        addJavascriptInterface(
            object {
                @JavascriptInterface fun ready(cols: Int, rows: Int) { post { terminalSize = cols to rows; if (inTerminal) attachTerminal() } }
                @JavascriptInterface fun write(text: String, request: Int) { if (request == this@Session.request) type(text.toByteArray()) }
                @JavascriptInterface fun resize(cols: Int, rows: Int) {
                    post { if (terminalSize != null) { terminalSize = cols to rows; toTerminal("resize") { put("w", cols).put("h", rows) } } }
                }
            },
            "skiff",
        )
        loadUrl("file:///android_asset/terminal.html")
    }

    private companion object {
        const val EXACT = "exact"
        const val SHAPED = "shaped "
        const val TOO_LONG = "The text you copied is too long to send. Copy a shorter part."
        const val LIMITED = "These two networks don't let your devices connect directly, and today's time for going around that is used up. Put both on the same Wi-Fi, or try again tomorrow."
    }
}
