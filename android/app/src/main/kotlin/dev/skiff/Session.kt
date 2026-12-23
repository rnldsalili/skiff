package dev.skiff

import android.annotation.SuppressLint
import android.content.Context
import android.util.Base64
import android.view.ViewGroup
import android.webkit.JavascriptInterface
import android.webkit.WebView
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.isImeVisible
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject

/** Everything that lives from Connect to Disconnect. */
class Session(context: Context, pairing: Pairing) : Link.Listener {
    var status by mutableStateOf(Link.Status.Connecting); private set
    var stats by mutableStateOf(""); private set
    var isLate by mutableStateOf(false); private set
    var note by mutableStateOf<String?>(null)
    var modifiers by mutableStateOf(emptyList<String>()); private set
    var inTerminal by mutableStateOf(false); private set
    var hasPicture by mutableStateOf(false); private set
    val screen = ScreenView(context) { channel, message -> link.send(channel, message) }
    val typing = Typing(context, ::text, ::key)
    private val link: Link = Link(context, pairing, screen.surface, this)
    private var terminalSize: Pair<Int, Int>? = null
    val terminal by lazy { terminalPage(context) }

    fun close() {
        link.close()
        screen.release()
        if (terminalSize != null) terminal.destroy()
    }

    override fun onStatus(status: Link.Status) {
        this.status = status
        if (status == Link.Status.Connected && inTerminal) attachTerminal()
    }

    override fun onStats(text: String, isLate: Boolean) { stats = text; this.isLate = isLate }

    override fun onMessage(message: JSONObject) {
        fun number(name: String) = message.getDouble(name).toFloat()
        when (message.getString("t")) {
            "screen" -> { hasPicture = true; screen.setMac(number("w"), number("h"), number("x"), number("y"), message.getInt("pw")) }
            "window" -> screen.show(Area(number("x"), number("y"), number("w"), number("h")))
            "note" -> note = message.getString("s")
        }
    }

    override fun onTerminal(bytes: ByteArray) = terminal.evaluateJavascript("put('${Base64.encodeToString(bytes, Base64.NO_WRAP)}')", null)

    fun toggle(modifier: String) { modifiers = if (modifier in modifiers) modifiers - modifier else modifiers + modifier }

    private fun text(text: String) {
        if (modifiers.isNotEmpty() && text.length == 1) return key(text, emptyList())
        if (inTerminal) link.send("terminal", text.replace("\n", "\r").toByteArray()) else link.send("control", JSONObject().put("t", "text").put("s", text))
    }

    fun key(name: String, held: List<String> = emptyList()) {
        val all = (modifiers + held).distinct()
        modifiers = emptyList()
        if (inTerminal) return link.send("terminal", Typing.terminalBytes(name, all))
        link.send("control", JSONObject().put("t", "key").put("s", name).put("m", JSONArray(all)))
    }

    fun fitWindow() = link.send("control", JSONObject().put("t", "fit").put("w", screen.camera.aspect))

    fun showTerminal(on: Boolean) {
        inTerminal = on
        if (on) attachTerminal() else link.send("control", JSONObject().put("t", "terminal").put("on", false))
    }

    /** Waits for the page to know its size, so programs draw correctly from the start. */
    private fun attachTerminal() {
        val (cols, rows) = terminalSize ?: return
        terminal.evaluateJavascript("term.reset()", null) // the Mac replays the recent output
        link.send("control", JSONObject().put("t", "terminal").put("on", true).put("w", cols).put("h", rows))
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
                @JavascriptInterface fun write(text: String) = link.send("terminal", text.toByteArray())
                @JavascriptInterface fun resize(cols: Int, rows: Int) {
                    post { if (terminalSize != null) { terminalSize = cols to rows; link.send("control", JSONObject().put("t", "resize").put("w", cols).put("h", rows)) } }
                }
            },
            "skiff",
        )
        loadUrl("file:///android_asset/terminal.html")
    }
}

@Composable
fun SessionScreen(session: Session, onClose: (String?) -> Unit) {
    var dockHeight by remember { mutableIntStateOf(0) }
    val aboveDock = Modifier.padding(bottom = with(LocalDensity.current) { dockHeight.toDp() })
    val isConnected = session.status == Link.Status.Connected
    val hasContent = session.hasPicture || session.inTerminal
    LaunchedEffect(session.status) {
        if (session.status == Link.Status.NotPaired) onClose("Your Mac no longer accepts this pairing. Forget it and scan the code again.")
        if (session.status == Link.Status.Replaced) onClose("Another device connected to your Mac.")
    }
    // Without a picture the note says what the Mac still needs, so it stays.
    LaunchedEffect(session.note, hasContent) { if (session.note != null && hasContent) { delay(5000); session.note = null } }

    Box(Modifier.fillMaxSize().background(if (session.inTerminal) TERMINAL else Color.Black)) {
        AndroidView({ session.screen }, Modifier.fillMaxSize())
        AndroidView({ session.typing }, Modifier.size(1.dp))
        if (session.inTerminal) {
            AndroidView({ session.terminal }, Modifier.fillMaxSize().background(TERMINAL).windowInsetsPadding(WindowInsets.displayCutout).then(aboveDock).padding(horizontal = 6.dp))
        }
        if (hasContent) {
            val message = session.note ?: when (session.status) {
                Link.Status.Connecting -> "Connecting to your Mac…"
                Link.Status.MacOffline -> "Your Mac went offline. This reconnects by itself."
                else -> null
            }
            if (message != null) Toast(message, isWaiting = session.note == null, aboveDock.align(Alignment.BottomCenter))
        } else when (session.status) {
            Link.Status.MacOffline -> Sea("Waiting for your Mac", "It’s asleep, offline or not running Skiff. This connects by itself when it’s back.", Boat.Anchored) { SailButton("Cancel") { onClose(null) } }
            Link.Status.Connected -> Sea("Connected", session.note ?: "Waiting for the picture…", Boat.Sailing, aboveDock) {}
            else -> Sea("Connecting to your Mac", null, Boat.Sailing) { SailButton("Cancel") { onClose(null) } }
        }
        if (isConnected || hasContent) {
            Surface(
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().onSizeChanged { dockHeight = it.height; session.screen.setCovered(it.height) },
                shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
            ) {
                Column(Modifier.imePadding().windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.displayCutout).only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom))) { Dock(session, onClose) }
            }
        }
    }
}

@Composable
private fun Toast(message: String, isWaiting: Boolean, modifier: Modifier) {
    Surface(modifier.padding(16.dp), shape = RoundedCornerShape(16.dp), color = DOCK_KEY, contentColor = DOCK_TEXT) {
        Row(Modifier.padding(horizontal = 18.dp, vertical = 14.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
            if (isWaiting) CircularProgressIndicator(Modifier.size(20.dp), color = HULL, strokeWidth = 2.5.dp)
            Text(message, style = MaterialTheme.typography.bodyMedium)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Dock(session: Session, onClose: (String?) -> Unit) {
    val isTyping = WindowInsets.isImeVisible
    val window = LocalConfiguration.current
    // On a tablet or desktop everything fits in one row, which leaves the Mac more height.
    if (window.screenWidthDp >= 840 && window.screenHeightDp >= 480) return Row(
        Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
    ) {
        Actions(session, isTyping, isWide = true, Modifier, onClose)
        Keys(session, Modifier.weight(1f))
        Stats(session, Modifier.padding(horizontal = 8.dp))
    }
    val isWide = window.screenWidthDp > window.screenHeightDp || window.screenWidthDp >= 600
    if (isTyping || session.inTerminal) {
        Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Keys(session, Modifier.weight(1f))
            // While typing, this replaces the buttons below, so more of the Mac stays in sight.
            if (isTyping) Action(R.drawable.keyboard_hide, "Hide keyboard", isWide, Modifier.width(56.dp), showsLabel = false) { session.typing.close() }
        }
    }
    if (isTyping) return if (session.isLate) Stats(session, Modifier.fillMaxWidth().padding(vertical = 6.dp)) else Spacer(Modifier.height(8.dp))
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp).padding(top = 6.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        Actions(session, isTyping, isWide, if (isWide) Modifier else Modifier.weight(1f), onClose)
        if (isWide) { Spacer(Modifier.weight(1f)); Stats(session, Modifier.padding(end = 12.dp)) }
    }
    if (!isWide) Stats(session, Modifier.fillMaxWidth().padding(top = 2.dp, bottom = 8.dp))
}

@Composable
private fun Actions(session: Session, isTyping: Boolean, isWide: Boolean, each: Modifier, onClose: (String?) -> Unit) {
    if (isTyping) Action(R.drawable.keyboard_hide, "Keyboard", isWide, each) { session.typing.close() }
    else Action(R.drawable.keyboard, "Keyboard", isWide, each) { session.typing.open() }
    if (!session.inTerminal) Action(R.drawable.fit, "Fit window", isWide, each, onClick = session::fitWindow)
    if (session.inTerminal) Action(R.drawable.laptop, "Screen", isWide, each) { session.showTerminal(false) }
    else Action(R.drawable.terminal, "Terminal", isWide, each) { session.showTerminal(true) }
    Action(R.drawable.close, "Close", isWide, each) { onClose(null) }
}

@Composable
private fun Keys(session: Session, modifier: Modifier) {
    Row(modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp), Arrangement.spacedBy(6.dp)) {
        for ((label, name, spoken) in MODIFIERS) Key(label, spoken, name in session.modifiers) { session.toggle(name) }
        for ((label, name, spoken) in KEYS) Key(label, spoken, null) { session.key(name) }
    }
}

@Composable
private fun Action(icon: Int, label: String, isWide: Boolean, modifier: Modifier = Modifier, showsLabel: Boolean = true, onClick: () -> Unit) {
    val content = @Composable {
        Icon(painterResource(icon), if (showsLabel) null else label, Modifier.size(24.dp), DOCK_TEXT)
        if (showsLabel) Text(label, maxLines = 1, autoSize = LABEL_SIZE, style = MaterialTheme.typography.labelMedium)
    }
    val button = modifier.clip(RoundedCornerShape(14.dp)).clickable(role = Role.Button, onClick = onClick).heightIn(min = 48.dp)
    if (isWide) Row(button.padding(horizontal = 12.dp), Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) { content() }
    else Column(button.padding(vertical = 8.dp), Arrangement.spacedBy(3.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) { content() }
}

// Very large text settings would otherwise cut the words off.
private val LABEL_SIZE = TextAutoSize.StepBased(6.sp, 13.sp, 0.5.sp)
private val ARROW_SIZE = TextAutoSize.StepBased(6.sp, 18.sp, 0.5.sp)

/** A keycap. [isHeld] is null for keys that can't be held down. */
@Composable
private fun Key(label: String, spoken: String, isHeld: Boolean?, onClick: () -> Unit) {
    val shape = RoundedCornerShape(10.dp)
    val button = if (isHeld == null) Modifier.clickable(role = Role.Button, onClick = onClick) else Modifier.toggleable(isHeld, role = Role.Switch) { onClick() }
    Box(
        Modifier.semantics { contentDescription = spoken }.clip(shape).background(if (isHeld == true) HULL else DOCK_EDGE).then(button)
            .padding(bottom = 3.dp).background(if (isHeld == true) SAIL else DOCK_KEY, shape).size(width = 48.dp, height = 45.dp),
        Alignment.Center,
    ) {
        Text(label, color = if (isHeld == true) INK else DOCK_TEXT, autoSize = if (label.length == 1) ARROW_SIZE else LABEL_SIZE, fontFamily = FontFamily.Default, maxLines = 1)
    }
}

@Composable
private fun Stats(session: Session, modifier: Modifier = Modifier) {
    val isConnected = session.status == Link.Status.Connected
    val dot = if (isConnected && !session.isLate) Color(0xFF62D29A) else Color(0xFFFFB63D)
    Row(modifier, Arrangement.spacedBy(7.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) {
        Box(Modifier.size(7.dp).background(dot, CircleShape))
        Text(if (isConnected) session.stats else "Not connected", color = DOCK_QUIET, maxLines = 1, style = MaterialTheme.typography.labelSmall)
    }
}

private val MODIFIERS = listOf(Triple("cmd", "cmd", "Command"), Triple("opt", "alt", "Option"), Triple("ctrl", "ctrl", "Control"), Triple("shift", "shift", "Shift"))
private val KEYS = listOf(
    Triple("esc", "escape", "Escape"), Triple("tab", "tab", "Tab"), Triple("←", "left", "Left"), Triple("↓", "down", "Down"),
    Triple("↑", "up", "Up"), Triple("→", "right", "Right"), Triple("del", "forwarddelete", "Forward delete"),
    Triple("home", "home", "Home"), Triple("end", "end", "End"), Triple("pg↑", "pageup", "Page up"), Triple("pg↓", "pagedown", "Page down"),
)
