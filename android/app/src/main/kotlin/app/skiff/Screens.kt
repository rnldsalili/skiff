package app.skiff

import android.text.format.DateUtils
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.delay

/** Covers the Mac's screen and keeps touches from it. */
@Composable
private fun Cover(content: @Composable ColumnScope.() -> Unit) =
    Surface(Modifier.fillMaxSize(), color = DOCK, contentColor = DOCK_TEXT) { Column(Modifier.safeDrawingPadding(), content = content) }

@Composable
private fun Bar(title: String, detail: String?, onBack: () -> Unit, onClose: () -> Unit, more: @Composable RowScope.() -> Unit = {}) = Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
    IconButton(onBack) { Icon(painterResource(R.drawable.back), "Back", Modifier.size(24.dp), DOCK_TEXT) }
    Column(Modifier.weight(1f).padding(horizontal = 6.dp, vertical = 8.dp)) {
        Text(title, Modifier.semantics { heading() }, maxLines = 1, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.titleMedium)
        if (detail != null) Text(detail, color = DOCK_QUIET, maxLines = 1, overflow = TextOverflow.StartEllipsis, style = MaterialTheme.typography.labelSmall)
    }
    more()
    IconButton(onClose) { Icon(painterResource(R.drawable.close), "Close", Modifier.size(24.dp), DOCK_TEXT) }
}

@Composable
private fun Words(text: String, isWaiting: Boolean = false) = Row(Modifier.fillMaxWidth().padding(24.dp).semantics { liveRegion = LiveRegionMode.Polite }, Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
    if (isWaiting) CircularProgressIndicator(Modifier.size(20.dp), color = HULL, strokeWidth = 2.5.dp)
    Text(text, style = MaterialTheme.typography.bodyMedium)
}

@Composable
fun Getting(files: MacFiles, mac: String) {
    files.transfer?.let { Sending(it, if (files.isInCloud) "$mac is getting it from iCloud" else "Getting from $mac", files::cancel) }
}

@Composable
fun FilesScreen(files: MacFiles, mac: String, isConnected: Boolean, note: String?) {
    if (!files.isOpen) return
    val folder = files.folder
    BackHandler(onBack = files::back)
    Cover {
        Bar(folder?.path?.let { shownName(it.substringAfterLast('/')).takeIf { _ -> it != "/" } ?: mac } ?: "Files on $mac", folder?.path?.let(::shownPath), files::back, files::hide) {
            if (folder?.path != null) TextButton({ files.look(null) }) { Text("Places", color = SAIL) }
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            val problem = files.problem
            when {
                !isConnected && folder == null -> Words("Connecting to $mac…", isWaiting = true)
                problem != null -> Column {
                    Words(problem)
                    TextButton(files::back, Modifier.padding(horizontal = 12.dp)) { Text("Go back", color = SAIL) }
                }
                folder == null && files.isSlow -> Words("$mac is taking a while. Look at its screen: it may be asking whether Skiff may open this folder.", isWaiting = true)
                folder == null -> Words("Opening…", isWaiting = true)
                folder.items.isEmpty() -> Words(if (files.showsHidden) "This folder is empty." else "There's nothing to see in this folder.")
                else -> Items(files, folder)
            }
        }
        note?.let { Toast(it, isWaiting = false) }
        Getting(files, mac)
        val count = files.chosen.size
        Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 6.dp), Arrangement.spacedBy(8.dp), Alignment.CenterVertically) {
            if (count == 0) {
                Text("Tap files to choose them", Modifier.weight(1f).padding(horizontal = 8.dp), color = DOCK_QUIET, style = MaterialTheme.typography.labelSmall)
                if (folder?.path != null) TextButton(files::toggleHidden) { Text(if (files.showsHidden) "Hide hidden files" else "Show hidden files", color = SAIL) }
            } else {
                Text(if (count == 1) "1 file" else "$count files", Modifier.weight(1f).padding(horizontal = 8.dp), style = MaterialTheme.typography.bodyMedium)
                if (count == 1) TextButton({ files.get(isToOpen = true) }) { Text("Open", color = SAIL) }
                TextButton({ files.get(isToOpen = false) }) { Text("Save to Downloads", color = SAIL) }
            }
        }
    }
}

private fun shownPath(path: String) = path.split('/').joinToString("/") { if (it.isEmpty()) "" else shownName(it) }.ifEmpty { "/" }

@Composable
private fun Items(files: MacFiles, folder: MacFolder) {
    val context = LocalContext.current
    val scroll = key(folder.path) { rememberLazyListState() }
    val isNearEnd by remember(folder.path) { derivedStateOf { scroll.layoutInfo.run { (visibleItemsInfo.lastOrNull()?.index ?: 0) > totalItemsCount - 50 } } }
    LaunchedEffect(isNearEnd, folder.next) { if (isNearEnd) files.more() }
    LazyColumn(Modifier.fillMaxSize(), scroll) {
        items(folder.items) { item ->
            val isChosen = item in files.chosen
            val detail = when (item.kind) {
                "terminal" -> "Where the terminal is"
                "package" -> "Package"
                "broken" -> "This link leads nowhere"
                "other" -> "Can't be opened"
                "file" -> listOfNotNull(Formatter.formatShortFileSize(context, item.size), DateUtils.formatDateTime(context, item.at * 1000, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_ALL), if (item.isInCloud) "In iCloud" else null).joinToString(" · ")
                else -> null
            }
            val tap = when {
                item.isFolder -> Modifier.clickable(role = Role.Button) { files.look(item.path) }
                item.isFile -> Modifier.toggleable(isChosen, role = Role.Checkbox) { files.toggle(item) }
                else -> Modifier
            }
            Row(Modifier.fillMaxWidth().background(if (isChosen) DOCK_KEY else DOCK).then(tap).heightIn(min = 52.dp).padding(horizontal = 18.dp, vertical = 8.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
                val icon = if (isChosen) R.drawable.check else if (item.kind == "terminal") R.drawable.terminal else if (item.isFolder) R.drawable.folder else R.drawable.file
                Icon(painterResource(icon), if (item.isFolder) "Folder" else null, Modifier.size(24.dp), if (isChosen) HULL else if (item.isFolder || item.isFile) DOCK_TEXT else DOCK_QUIET)
                Column {
                    Text(shownName(item.name), maxLines = 2, overflow = TextOverflow.MiddleEllipsis, style = MaterialTheme.typography.bodyMedium)
                    if (detail != null) Text(detail, color = DOCK_QUIET, style = MaterialTheme.typography.labelSmall)
                }
            }
        }
        if (folder.next != null) item { Words("Loading more…", isWaiting = true) }
    }
}

@Composable
fun WebScreen(web: Web, mac: String, isConnected: Boolean, note: String?) {
    if (!web.isOpen) return
    BackHandler(onBack = web::back)
    val page = web.page
    Cover {
        note?.let { Toast(it, isWaiting = false) }
        if (page == null) return@Cover PortPicker(web, mac, isConnected)
        Bar(web.address.removePrefix("http://").ifEmpty { "Opening…" }, null, web::back, web::hide) {
            IconButton(web::reload) { Icon(painterResource(R.drawable.reload), "Load again", Modifier.size(24.dp), DOCK_TEXT) }
        }
        if (web.progress < 100) LinearProgressIndicator({ web.progress / 100f }, Modifier.fillMaxWidth(), color = HULL, trackColor = DOCK_EDGE)
        web.wanted?.let { port ->
            Column(Modifier.fillMaxWidth().background(DOCK_KEY).padding(horizontal = 18.dp, vertical = 10.dp)) {
                Text("This page also wants port $port on $mac.", Modifier.semantics { liveRegion = LiveRegionMode.Polite }, style = MaterialTheme.typography.bodyMedium)
                Row {
                    TextButton({ web.allow(port) }) { Text("Allow", color = SAIL) }
                    TextButton({ web.refuse(port) }) { Text("Don't allow", color = SAIL) }
                }
            }
        }
        Box(Modifier.weight(1f).fillMaxWidth()) {
            key(page) { AndroidView({ page }, Modifier.fillMaxSize()) }
            web.problem?.let {
                Column(Modifier.fillMaxSize().background(DOCK)) {
                    Words(it)
                    TextButton(web::reload, Modifier.padding(horizontal = 12.dp)) { Text("Try again", color = SAIL) }
                }
            }
        }
    }
}

@Composable
private fun PortPicker(web: Web, mac: String, isConnected: Boolean) {
    var text by rememberSaveable { mutableStateOf("") }
    val typed = WebAddress.parse(text)
    val open = { typed?.let(web::visit) ?: Unit }
    LaunchedEffect(isConnected) { while (isConnected) { web.look(); delay(3000) } }
    Bar("Website on $mac", null, web::back, web::hide)
    OutlinedTextField(
        text, { text = it }, Modifier.fillMaxWidth().padding(horizontal = 18.dp, vertical = 6.dp), singleLine = true, label = { Text("Port or address, such as 5173") },
        isError = text.isNotBlank() && typed == null, supportingText = if (text.isNotBlank() && typed == null) { { Text("Only addresses on the Mac itself work here, such as localhost:5173.") } } else null,
        trailingIcon = { TextButton(open, enabled = typed != null) { Text("Open", color = if (typed != null) SAIL else DOCK_QUIET) } },
        keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Uri, imeAction = ImeAction.Go), keyboardActions = KeyboardActions(onGo = { open() }),
    )
    val ports = web.ports
    when {
        ports == null || !isConnected -> Words(if (isConnected) "Looking for websites…" else "Connecting to $mac…", isWaiting = true)
        ports.isEmpty() -> Words("No program on $mac is waiting for visitors right now. Start your website there, for example in the terminal.")
        else -> {
            Title("Waiting for visitors now")
            LazyColumn(Modifier.fillMaxWidth()) {
                items(ports) { port ->
                    Row(Modifier.fillMaxWidth().clickable(role = Role.Button) { web.visit(WebAddress(port.port)) }.heightIn(min = 52.dp).padding(horizontal = 18.dp, vertical = 8.dp), Arrangement.spacedBy(16.dp), Alignment.CenterVertically) {
                        Icon(painterResource(R.drawable.globe), null, Modifier.size(24.dp), DOCK_TEXT)
                        Column {
                            Text("localhost:${port.port}", style = MaterialTheme.typography.bodyMedium)
                            Text(listOfNotNull(port.program, port.folder).joinToString(" · "), color = DOCK_QUIET, style = MaterialTheme.typography.labelSmall)
                        }
                    }
                }
            }
        }
    }
}
