package app.skiff

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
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
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.foundation.text.TextAutoSize
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.onClick
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

@OptIn(ExperimentalLayoutApi::class)
@Composable
fun SessionScreen(session: Session, others: List<Device>, onSwitch: (Device) -> Unit, onPickFiles: () -> Unit, onAlerts: () -> Unit, onStay: (minutes: Int) -> Unit, onWake: (() -> Unit)?, onClose: () -> Unit) {
    var dockHeight by remember { mutableIntStateOf(0) }
    var hasMore by remember { mutableStateOf(false) }
    val seen = LocalContext.current.getSharedPreferences("hints", 0)
    var hasHints by remember { mutableStateOf(!seen.contains("gestures")) }
    var screenSize by remember { mutableStateOf(IntSize.Zero) }
    val window = LocalWindowInfo.current.containerSize
    val density = LocalDensity.current.density
    val isTyping = WindowInsets.isImeVisible
    // The keyboard and the writing box come and go too often to follow them, and while the device turns, its sizes change several times.
    LaunchedEffect(screenSize, dockHeight, isTyping, session.writing.isOpen, session.inTerminal, session.isShaped) {
        if (session.isShaped != true || isTyping || session.writing.isOpen || session.inTerminal) return@LaunchedEffect
        delay(800)
        session.setRoom(Shape.of(screenSize.width, screenSize.height - dockHeight, minOf(window.width, window.height), density))
    }
    LaunchedEffect(isTyping) { if (!isTyping) session.screen.forgetText() }
    val hasTabs = session.shells.isNotEmpty() && !(isShort() && WindowInsets.isImeVisible)
    val aboveDock = Modifier.padding(bottom = with(LocalDensity.current) { dockHeight.toDp() })
    val isConnected = session.status == Link.Status.Connected
    val hasContent = session.hasPicture || session.inTerminal
    val mac = session.mac.name
    BackHandler(onBack = onClose)
    // Without a picture the note says what the Mac still needs, so it stays.
    LaunchedEffect(session.note, hasContent) { if (session.note != null && hasContent) { delay(5000); session.note = null } }

    Box(Modifier.fillMaxSize().background(if (session.inTerminal) TERMINAL else Color.Black)) {
        // Without a layer of its own, every move of the pointer draws the buttons again.
        // Without the exclusion, moving the pointer in from the edge counts as Back, which ends the session.
        // A display of this shape has its menu bar at the edge, where the camera would hide a part of it.
        AndroidView({ session.screen }, Modifier.fillMaxSize().then(if (session.isShaped == true) Modifier.windowInsetsPadding(WindowInsets.displayCutout) else Modifier).onSizeChanged { screenSize = it }.graphicsLayer().then(if (session.hasPicture && !session.inTerminal) Modifier.systemGestureExclusion() else Modifier))
        AndroidView({ session.typing }, Modifier.size(1.dp))
        if (session.inTerminal) {
            key(session.terminal) { AndroidView({ session.terminal }, Modifier.fillMaxSize().background(TERMINAL).windowInsetsPadding(WindowInsets.displayCutout).then(aboveDock)
                .padding(top = if (hasTabs) TABS else 0.dp).padding(horizontal = 6.dp)) }
            if (hasTabs) Tabs(session, Modifier.align(Alignment.TopCenter).windowInsetsPadding(WindowInsets.displayCutout.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Top)))
        }
        val showing = session.showing
        if (showing != null) return@Box ShowToAgent(session, showing)
        if (hasContent) {
            val message = session.note ?: when (session.status) {
                Link.Status.Connecting -> "Connecting to $mac…"
                Link.Status.MacOffline -> "$mac went offline. This reconnects by itself."
                else -> null
            }
            Column(aboveDock.align(Alignment.BottomCenter), horizontalAlignment = Alignment.CenterHorizontally) {
                if (message != null) Toast(message, isWaiting = session.note == null)
                session.transfer?.let { Sending(it, "Sending to $mac", session::cancelTransfer) }
                Getting(session.macFiles, mac)
            }
        } else when (session.status) {
            Link.Status.MacOffline -> Sea("Waiting for $mac", session.note ?: "It's asleep, offline or can't be controlled right now. This connects by itself when it's back.", Boat.Anchored) {
                SailButton("Cancel", onClick = onClose)
                if (onWake != null) QuietButton("Wake it through another Mac", onWake)
            }
            Link.Status.Connected -> Sea("Connected", session.note ?: "Waiting for the picture…", Boat.Sailing, aboveDock) {}
            else -> {
                var isSlow by remember { mutableStateOf(false) } // a Mac that just fell asleep still counts as online
                LaunchedEffect(Unit) { delay(8000); isSlow = true }
                Sea("Connecting to $mac", session.note, Boat.Sailing) {
                    SailButton("Cancel", onClick = onClose)
                    if (isSlow && onWake != null) QuietButton("Wake it through another Mac", onWake)
                }
            }
        }
        if (isConnected || hasContent) {
            Surface(
                Modifier.align(Alignment.BottomCenter).fillMaxWidth().onSizeChanged { dockHeight = it.height; session.screen.setCovered(it.height) },
                shape = RoundedCornerShape(topStart = 20.dp, topEnd = 20.dp),
            ) {
                Column(Modifier.imePadding().windowInsetsPadding(WindowInsets.navigationBars.union(WindowInsets.displayCutout).only(WindowInsetsSides.Horizontal + WindowInsetsSides.Bottom))) {
                    if (session.writing.isOpen) WritingBox(session)
                    if (!session.writing.isOpen || !WindowInsets.isImeVisible) Dock(session, { hasMore = true }, onClose)
                }
            }
        }
        FilesScreen(session.macFiles, mac, isConnected, session.note)
        WebScreen(session.web, mac, isConnected, session.note)
        if (hasHints && session.hasPicture && !session.inTerminal) Hints(aboveDock) { hasHints = false; seen.edit().putBoolean("gestures", true).apply() }
    }
    if (hasMore && !session.isAway) More(session, others, onSwitch, onPickFiles, onAlerts, onStay, { hasHints = true }) { hasMore = false }
}

@Composable
private fun Card(modifier: Modifier = Modifier, content: @Composable () -> Unit) =
    Surface(modifier.padding(horizontal = 16.dp, vertical = 8.dp), shape = RoundedCornerShape(16.dp), color = DOCK_KEY, contentColor = DOCK_TEXT, content = content)

@Composable
fun Toast(message: String, isWaiting: Boolean) = Card(Modifier.semantics { liveRegion = LiveRegionMode.Polite }) {
    Row(Modifier.padding(horizontal = 18.dp, vertical = 14.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
        if (isWaiting) CircularProgressIndicator(Modifier.size(20.dp), color = HULL, strokeWidth = 2.5.dp)
        Text(message, style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
fun Sending(transfer: Transfer, title: String, onCancel: () -> Unit) = Card(Modifier.widthIn(max = 460.dp)) {
    Row(Modifier.padding(start = 18.dp, end = 8.dp), Arrangement.spacedBy(10.dp), Alignment.CenterVertically) {
        Column(Modifier.weight(1f).padding(vertical = 14.dp), Arrangement.spacedBy(8.dp)) {
            val which = if (transfer.count > 1) " (${transfer.number} of ${transfer.count})" else ""
            Text("$title$which", style = MaterialTheme.typography.bodyMedium)
            if (transfer.name.isNotEmpty()) Text(transfer.name, color = DOCK_QUIET, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.labelSmall)
            LinearProgressIndicator({ transfer.percent / 100f }, Modifier.fillMaxWidth(), color = HULL, trackColor = DOCK_EDGE)
        }
        TextButton(onCancel) { Text("Cancel", color = SAIL) }
    }
}

private val GESTURES = listOf(
    "Slide one finger" to "Move the pointer", "Tap, double-tap" to "Click, double-click", "Hold, then move" to "Drag",
    "Tap with two fingers" to "Right-click", "Slide two fingers" to "Scroll", "Pinch" to "Zoom in or out",
    "Fit window" to "Reshape the Mac's front window to fit here", "Terminal" to "Type commands instead of using the screen",
)

@Composable
private fun Tabs(session: Session, modifier: Modifier) {
    var closing by remember { mutableStateOf<Shell?>(null) }
    val scroll = rememberLazyListState()
    val shown = session.shells.indexOfFirst { it.number == session.shell }
    LaunchedEffect(shown, session.shells.size) { if (shown >= 0) scroll.animateScrollToItem(shown) }
    Row(modifier.fillMaxWidth().height(TABS).background(DOCK), verticalAlignment = Alignment.CenterVertically) {
        LazyRow(Modifier.weight(1f).selectableGroup(), scroll, PaddingValues(start = 8.dp), horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
            items(session.shells, { it.number }) { shell ->
                val isShown = shell.number == session.shell
                Row(
                    Modifier.height(40.dp).clip(RoundedCornerShape(12.dp)).background(if (isShown) DOCK_KEY else Color.Transparent)
                        .selectable(isShown, role = Role.Tab) { if (!isShown) session.showTerminal(true, shell.number) }.padding(start = 12.dp, end = if (isShown) 0.dp else 12.dp),
                    Arrangement.spacedBy(7.dp), Alignment.CenterVertically,
                ) {
                    if (shell.needsUser) Box(Modifier.semantics { contentDescription = "Has news" }) { Dot(HULL) }
                    Text(shell.name, Modifier.widthIn(max = 170.dp), if (isShown) DOCK_TEXT else DOCK_QUIET, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.labelMedium)
                    if (isShown) IconButton({ if (shell.command == null) session.closeTerminal(shell) else closing = shell }, Modifier.size(40.dp)) {
                        Icon(painterResource(R.drawable.close), "Close this terminal", Modifier.size(16.dp), DOCK_QUIET)
                    }
                }
            }
        }
        IconButton(session::openTerminal) { Icon(painterResource(R.drawable.plus), "New terminal", Modifier.size(22.dp), DOCK_TEXT) }
    }
    closing?.takeIf { !session.isAway }?.let { shell ->
        Dialog("Close this terminal?", "Close", { session.closeTerminal(shell); closing = null }, { closing = null }) { Text("${shell.command} is still running in it and will be stopped.") }
    }
}

@Composable
private fun Hints(modifier: Modifier, onDone: () -> Unit) {
    Box(Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.55f)).pointerInput(Unit) { detectTapGestures { onDone() } })
    Box(modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing), Alignment.Center) {
        Card(Modifier.widthIn(max = 420.dp).pointerInput(Unit) { detectTapGestures {} }) {
            Column(Modifier.verticalScroll(rememberScrollState()).padding(20.dp), Arrangement.spacedBy(10.dp)) {
                Text("Your screen is a trackpad", Modifier.semantics { heading() }, style = MaterialTheme.typography.titleMedium)
                for ((gesture, effect) in GESTURES) Row(Modifier.semantics(mergeDescendants = true) {}, Arrangement.spacedBy(12.dp)) {
                    Text(gesture, Modifier.weight(1f), style = MaterialTheme.typography.bodyMedium)
                    Text(effect, Modifier.weight(1f), color = DOCK_QUIET, style = MaterialTheme.typography.bodyMedium)
                }
                Spacer(Modifier.height(2.dp))
                SailButton("Got it", onClick = onDone)
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun Dock(session: Session, onMore: () -> Unit, onClose: () -> Unit) {
    val isTyping = WindowInsets.isImeVisible
    val window = LocalConfiguration.current
    val isShort = isShort()
    if (window.screenWidthDp >= 840 && !isShort) return Row(
        Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically,
    ) {
        Actions(session, isTyping, isWide = true, showsLabels = true, onMore = onMore, onClose = onClose)
        Keys(Modifier.weight(1f)) {
            if (!session.inTerminal) { Shortcuts(session); Spacer(Modifier.width(10.dp)) }
            TypingKeys(session)
        }
        Stats(session, Modifier.padding(horizontal = 8.dp))
    }
    if (isTyping || session.inTerminal) {
        Row(Modifier.fillMaxWidth().padding(top = 8.dp), verticalAlignment = Alignment.CenterVertically) {
            Keys(Modifier.weight(1f)) { TypingKeys(session) }
            if (isTyping) Action(R.drawable.write, "Write a longer text", true, Modifier.width(48.dp), showsLabel = false) { session.writing.isOpen = true }
            if (isTyping) Action(R.drawable.keyboard_hide, "Hide keyboard", true, Modifier.width(56.dp), showsLabel = false) { session.typing.close() }
        }
    }
    if (isTyping) return if (session.isLate) Stats(session, Modifier.fillMaxWidth().padding(vertical = 6.dp)) else Spacer(Modifier.height(8.dp))
    if (isShort) return Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 4.dp), Arrangement.spacedBy(2.dp), Alignment.CenterVertically) {
        Actions(session, false, isWide = true, showsLabels = false, onMore = onMore, onClose = onClose)
        if (session.inTerminal) Spacer(Modifier.weight(1f)) else Keys(Modifier.weight(1f)) { Shortcuts(session) }
        Stats(session, Modifier.padding(end = 8.dp))
    }
    if (!session.inTerminal) Keys(Modifier.fillMaxWidth().padding(top = 8.dp)) { Shortcuts(session) }
    val isWide = window.screenWidthDp >= 600
    Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp).padding(top = 6.dp), Arrangement.spacedBy(4.dp), Alignment.CenterVertically) {
        Actions(session, false, isWide, showsLabels = true, if (isWide) Modifier else Modifier.weight(1f), onMore, onClose)
    }
    Stats(session, Modifier.fillMaxWidth().padding(top = 2.dp, bottom = 8.dp))
}

@Composable
private fun Actions(session: Session, isTyping: Boolean, isWide: Boolean, showsLabels: Boolean, each: Modifier = Modifier, onMore: () -> Unit, onClose: () -> Unit) {
    if (isTyping) Action(R.drawable.keyboard_hide, "Keyboard", isWide, each, showsLabels) { session.typing.close() }
    else Action(R.drawable.keyboard, "Keyboard", isWide, each, showsLabels, session::openKeyboard)
    if (!session.inTerminal) Action(R.drawable.fit, "Fit window", isWide, each, showsLabels, session::fitWindow)
    if (session.inTerminal) Action(R.drawable.write, "Write", isWide, each, showsLabels) { session.writing.isOpen = !session.writing.isOpen }
    if (session.inTerminal) Action(R.drawable.laptop, "Screen", isWide, each, showsLabels) { session.showTerminal(false) }
    else Action(R.drawable.terminal, "Terminal", isWide, each, showsLabels) { session.showTerminal(true) }
    Action(R.drawable.more, "More", isWide, each, showsLabels, onMore)
    Action(R.drawable.close, "Close", isWide, each, showsLabels, onClose)
}

@Composable
private fun Keys(modifier: Modifier, content: @Composable RowScope.() -> Unit) =
    Row(modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 10.dp), Arrangement.spacedBy(6.dp), content = content)

@Composable
private fun Shortcuts(session: Session) {
    for (shortcut in Shortcut.entries) Key(shortcut.label, shortcut.spoken, isBroad = true) { session.run(shortcut) }
    Key("write", "Write a longer text", session.writing.isOpen, isBroad = true) { session.writing.isOpen = !session.writing.isOpen }
    if (session.canShow) Key("show", "Show this to a coding agent", isBroad = true, onClick = session::startShowing)
    Key("sound", "The Mac's sound", session.hasSound, isBroad = true, onClick = session::toggleSound)
    // From here, only the Mac's password gets back in.
    var isAsking by remember { mutableStateOf(false) }
    LaunchedEffect(isAsking) { delay(3000); isAsking = false }
    Spacer(Modifier.width(18.dp))
    Key(if (isAsking) "lock?" else "lock", if (isAsking) "Tap again to lock the Mac" else "Lock the Mac", isMarked = isAsking, isBroad = true) {
        if (isAsking) session.lock()
        isAsking = !isAsking
    }
}

@Composable
private fun TypingKeys(session: Session) {
    for ((label, name, spoken) in MODIFIERS) Key(label, spoken, name in session.modifiers) { session.toggle(name) }
    for ((label, name, spoken) in KEYS) {
        if (name in REPEATING) RepeatingKey(label, spoken, session, name) else Key(label, spoken) { session.key(name) }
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

private val LABEL_SIZE = TextAutoSize.StepBased(6.sp, 13.sp, 0.5.sp)
private val ARROW_SIZE = TextAutoSize.StepBased(6.sp, 18.sp, 0.5.sp)

@Composable
private fun Key(label: String, spoken: String, isHeld: Boolean? = null, isMarked: Boolean = isHeld == true, isBroad: Boolean = false, onClick: () -> Unit) =
    Keycap(label, spoken, isMarked, isBroad, if (isHeld == null) Modifier.clickable(role = Role.Button, onClick = onClick) else Modifier.toggleable(isHeld, role = Role.Switch) { onClick() })

@Composable
private fun RepeatingKey(label: String, spoken: String, session: Session, name: String) {
    val scope = rememberCoroutineScope()
    var isDown by remember { mutableStateOf(false) }
    Keycap(label, spoken, isDown, false, Modifier.semantics { role = Role.Button; onClick { session.key(name); true } }.pointerInput(session, name) {
        detectTapGestures(onPress = {
            val held = session.modifiers // the first press lets go of them
            var hasRepeated = false
            isDown = true
            val repeating = scope.launch { delay(400); hasRepeated = true; while (true) { session.key(name, held); delay(60) } }
            val isTap = tryAwaitRelease()
            repeating.cancel()
            isDown = false
            if (isTap && !hasRepeated) session.key(name)
        })
    })
}

@Composable
private fun Keycap(label: String, spoken: String, isMarked: Boolean, isBroad: Boolean, button: Modifier) {
    val shape = RoundedCornerShape(10.dp)
    Box(
        Modifier.semantics { contentDescription = spoken }.clip(shape).background(if (isMarked) HULL else DOCK_EDGE).then(button)
            .padding(bottom = 3.dp).background(if (isMarked) SAIL else DOCK_KEY, shape).size(width = if (isBroad) 62.dp else 48.dp, height = 45.dp).padding(horizontal = 4.dp),
        Alignment.Center,
    ) {
        Text(label, color = if (isMarked) INK else DOCK_TEXT, autoSize = if (label.length == 1) ARROW_SIZE else LABEL_SIZE, fontFamily = FontFamily.Default, maxLines = 1)
    }
}

@Composable
private fun Stats(session: Session, modifier: Modifier = Modifier) {
    val isConnected = session.status == Link.Status.Connected
    Row(modifier, Arrangement.spacedBy(7.dp, Alignment.CenterHorizontally), Alignment.CenterVertically) {
        Dot(if (isConnected && !session.isLate) FRESH else STALE)
        Text(if (isConnected) session.stats else "Not connected", color = DOCK_QUIET, maxLines = 1, style = MaterialTheme.typography.labelSmall)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun More(session: Session, others: List<Device>, onSwitch: (Device) -> Unit, onPickFiles: () -> Unit, onAlerts: () -> Unit, onStay: (minutes: Int) -> Unit, onHints: () -> Unit, onDone: () -> Unit) {
    ModalBottomSheet(onDone, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Column(Modifier.verticalScroll(rememberScrollState()).padding(horizontal = 12.dp).padding(bottom = 16.dp)) {
            Text(session.mac.name, Modifier.padding(horizontal = 12.dp, vertical = 6.dp).semantics { heading() }, style = MaterialTheme.typography.titleMedium)
            val then = { action: () -> Unit -> { action(); onDone() } }
            Item(R.drawable.clip_send, "Send clipboard", "Puts what you copied here on the Mac", then(session::sendClipboard))
            Item(R.drawable.clip_get, "Get clipboard", "Puts what you copied on the Mac here", then(session::askForClipboard))
            if (session.canShow && !session.inTerminal) Item(R.drawable.show, "Show to an agent", "Draw on what you see and send it to a program in a terminal", then(session::startShowing))
            Item(R.drawable.file, "Send files", "They go to the Downloads folder on the Mac", then(onPickFiles))
            if (session.macFiles.isAvailable) Item(R.drawable.folder, "Files on the Mac", "Open or save them here", then { session.typing.close(); session.macFiles.show() })
            if (session.web.isAvailable) Item(R.drawable.globe, "Website on the Mac", "Opens an address such as localhost:5173 here", then { session.typing.close(); session.web.show() })
            Item(R.drawable.sound, if (session.hasSound) "Turn sound off" else "Turn sound on", if (session.hasSound) "Stops playing the Mac's sound here" else "Plays the Mac's sound here", then(session::toggleSound))
            if (session.alertKey != null) Item(R.drawable.bell, if (session.hasAlerts) "Turn alerts off" else "Turn alerts on", "For the terminal, when a long command ends or a program needs you", then(onAlerts))
            if (session.canOpenBrowser) Item(R.drawable.browser, "Browser", "Opens the Mac's own browser on this screen, with its tabs and sign-ins", then(session::openBrowser))
            if (session.isShaped != null) Item(R.drawable.phone, if (session.isShaped == true) "Turn ${LocalContext.current.here} display off" else "Use a ${LocalContext.current.here} display", "An extra Mac display in the shape of this screen, with bigger text", then(session::toggleShape))
            if (session.isSmart != null) Item(R.drawable.hand, if (session.isSmart == true) "Turn smart touch off" else "Turn smart touch on", "Taps find the button next to them, and the keyboard opens in text fields", then(session::toggleSmart))
            if (session.displays.size > 1) {
                Title("Choose a display")
                for (display in session.displays) Choice(display.name, display.number == session.display, then { session.show(display.number) })
            }
            if (others.isNotEmpty()) {
                Title("Switch to")
                for (mac in others) Item(R.drawable.laptop, mac.name, if (mac.busy.isEmpty()) "Online" else "In use. Tap to take over") { onDone(); onSwitch(mac) }
            }
            if (session.canStay) {
                val context = LocalContext.current
                val chosen = if (Stay.isVisible(context)) Stay.minutes(context) else 0
                Title("When you leave Skiff")
                for (minutes in Stay.CHOICES) Choice(if (minutes == 0) "Disconnect" else "Stay connected for $minutes minutes", minutes == chosen, then { onStay(minutes) })
            }
            Title("Help")
            Item(R.drawable.hand, "Gestures and buttons", "How to use this screen", then(onHints))
        }
    }
}

@Composable
fun Title(text: String) = Text(text, Modifier.padding(start = 12.dp, top = 14.dp, bottom = 2.dp).semantics { heading() }, color = DOCK_QUIET, style = MaterialTheme.typography.labelMedium)

@Composable
private fun Item(icon: Int, title: String, detail: String, onClick: () -> Unit) = Row(
    Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).clickable(role = Role.Button, onClick = onClick).padding(horizontal = 12.dp, vertical = 10.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
) {
    Icon(painterResource(icon), null, Modifier.size(24.dp), DOCK_TEXT)
    Column {
        Text(title, style = MaterialTheme.typography.bodyMedium)
        Text(detail, color = DOCK_QUIET, style = MaterialTheme.typography.labelSmall)
    }
}

@Composable
private fun Choice(title: String, isChosen: Boolean, onClick: () -> Unit) = Row(
    Modifier.fillMaxWidth().clip(RoundedCornerShape(14.dp)).selectable(isChosen, role = Role.RadioButton, onClick = onClick).heightIn(min = 48.dp).padding(horizontal = 12.dp),
    Arrangement.spacedBy(16.dp), Alignment.CenterVertically,
) {
    Box(Modifier.size(24.dp), Alignment.Center) { Box(Modifier.size(14.dp).background(if (isChosen) HULL else DOCK_KEY, CircleShape)) }
    Text(title, style = MaterialTheme.typography.bodyMedium)
}

private val TABS = 48.dp
private val MODIFIERS = listOf(Triple("cmd", "cmd", "Command"), Triple("opt", "alt", "Option"), Triple("ctrl", "ctrl", "Control"), Triple("shift", "shift", "Shift"))
private val KEYS = listOf(
    Triple("esc", "escape", "Escape"), Triple("tab", "tab", "Tab"), Triple("←", "left", "Left"), Triple("↓", "down", "Down"),
    Triple("↑", "up", "Up"), Triple("→", "right", "Right"), Triple("⌫", "delete", "Delete"), Triple("del", "forwarddelete", "Forward delete"),
    Triple("home", "home", "Home"), Triple("end", "end", "End"), Triple("pg↑", "pageup", "Page up"), Triple("pg↓", "pagedown", "Page down"),
)
private val REPEATING = setOf("left", "down", "up", "right", "delete", "forwarddelete")
