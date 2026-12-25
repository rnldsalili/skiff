package app.skiff

import android.text.format.DateUtils
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color.Companion.Transparent
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

/** Everything the list of devices can ask for. */
interface Actions {
    fun connect(device: Device)
    /** The Mac that could wake or unlock this one, if any. */
    fun helper(device: Device): Device?
    fun wake(device: Device)
    fun canUnlock(device: Device): Boolean
    fun askToUnlock(device: Device)
    fun approve(device: Device)
    fun decline(device: Device)
    fun rename(device: Device, name: String)
    fun remove(device: Device)
    fun leave()
    fun lookForUpdate()
    fun deleteAccount()
}

/** The devices of this group: first who wants in, then the Macs, then everything else. */
@Composable
fun DeviceList(fleet: Fleet, self: String, isPublished: Boolean, actions: Actions) {
    var asked by remember { mutableStateOf<Question?>(null) }
    for (asking in fleet.asking) Asking(asking.device, actions) { asked = Question.Approve(asking.device) }
    val (macs, others) = fleet.devices.partition(Device::isMac)
    for (device in (macs + others).sortedByDescending { it.id != self && it.isMac }) {
        val isTrusted = device.id in fleet.trusted
        val status = when {
            device.id == self -> "This device"
            !isTrusted -> "Not approved yet"
            !fleet.isOnline -> ""
            device.isMac && device.isReady && device.busy.isNotEmpty() && device.busy != self -> "In use by ${fleet.find(device.busy)?.name ?: "another device"}"
            device.online -> if (device.isMac && !device.host) "Online, but can't be controlled. Turn that on in its Skiff menu" else "Online"
            System.currentTimeMillis() - device.seen < DateUtils.MINUTE_IN_MILLIS -> "Last seen just now"
            device.seen > 0 -> "Last seen ${DateUtils.getRelativeTimeSpanString(device.seen, System.currentTimeMillis(), DateUtils.MINUTE_IN_MILLIS).toString().replaceFirstChar(Char::lowercase)}"
            else -> "Offline"
        }
        val helper = if (device.isMac && device.id != self && isTrusted && fleet.isOnline && !device.online) actions.helper(device) else null
        val isUsed = status.startsWith("In use")
        val dot = if (device.id == self || !fleet.isOnline) null else if (!isTrusted || isUsed) STALE else if (device.online && (device.host || !device.isMac)) FRESH else DOCK_QUIET
        Paper {
            Row(Modifier.padding(start = 16.dp, top = 10.dp, bottom = 10.dp, end = 4.dp), Arrangement.spacedBy(14.dp), Alignment.CenterVertically) {
                Icon(painterResource(if (device.isMac) R.drawable.laptop else R.drawable.phone), if (device.isMac) "Mac" else "Android device", Modifier.size(26.dp), LocalContentColor.current)
                Column(Modifier.weight(1f).semantics(mergeDescendants = true) {}) {
                    Text(device.name, maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleMedium)
                    if (status.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy(7.dp), verticalAlignment = Alignment.CenterVertically) {
                        dot?.let { Dot(it) }
                        Text(status, style = MaterialTheme.typography.labelSmall)
                    }
                    if (device.id == self) { Text("Check code", style = MaterialTheme.typography.labelSmall); CheckCode(self, MaterialTheme.typography.labelSmall) }
                }
                when {
                    device.id == self || !fleet.isOnline -> {}
                    !isTrusted -> SmallButton("Approve", "Approve ${device.name}") { asked = Question.Approve(device) }
                    device.isMac && device.isReady -> if (isUsed) SmallButton("Take over", "Take over ${device.name}") { actions.connect(device) } else SmallButton("Connect", "Connect to ${device.name}") { actions.connect(device) }
                    helper != null -> SmallButton("Wake", "Wake ${device.name}") { actions.wake(device) }
                }
                Menu(device, fleet.isOnline, isSelf = device.id == self, isPublished, actions::lookForUpdate, if (helper != null && actions.canUnlock(device)) { { actions.askToUnlock(device) } } else null) { asked = it }
            }
        }
    }
    asked?.let { question -> Ask(question, actions) { asked = null } }
}

@Composable
private fun Asking(device: Device, actions: Actions, onApprove: () -> Unit) = Paper {
    Column(Modifier.padding(16.dp), Arrangement.spacedBy(6.dp)) {
        Text("“${device.name}” wants to join your devices", style = MaterialTheme.typography.titleMedium)
        Text("It could then control your Macs. Approve it only if you just signed in on it yourself.", style = MaterialTheme.typography.bodyMedium)
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SmallButton("Approve", "Approve ${device.name}", onApprove)
            TextButton({ actions.decline(device) }, Modifier.semantics { contentDescription = "Decline ${device.name}" }) { Text("Decline", color = INK) }
        }
    }
}

@Composable
fun CheckCode(id: String, style: TextStyle = MaterialTheme.typography.titleMedium) = Text(
    Crypto.check(id), Modifier.semantics { contentDescription = Crypto.check(id).toList().joinToString(" ") }, // letter by letter, as people compare it
    fontFamily = FontFamily.Monospace, style = style,
)

/** The other half of the check: the new device now shows the code of the one that let it in. */
@Composable
fun OwnCode(name: String, self: String, onDone: () -> Unit) = Dialog("Now look at “$name”", "Done", onDone, onDone, canCancel = false) {
    Text("It asks whether this ${LocalContext.current.here} let it in. Confirm it there if it shows this code:")
    CheckCode(self)
}

/** Another app started this while a Mac is connected. */
@Composable
fun AskToSend(shared: Shared, mac: String, onSend: () -> Unit, onDone: () -> Unit) = Dialog("Send ${shared.title} to “$mac”?", "Send", onSend, onDone) {
    if (shared.text != null) Text(shared.text, maxLines = 6, overflow = TextOverflow.Ellipsis)
}

@Composable
fun SmallButton(text: String, spoken: String, onClick: () -> Unit) = Button(
    onClick, Modifier.heightIn(min = 48.dp).semantics { contentDescription = spoken }, shape = RoundedCornerShape(14.dp),
    colors = ButtonDefaults.buttonColors(HULL, INK), contentPadding = PaddingValues(horizontal = 16.dp),
) { Text(text, style = MaterialTheme.typography.labelLarge) }

private sealed class Question(val device: Device) {
    class Rename(device: Device) : Question(device)
    class Approve(device: Device) : Question(device)
    class Remove(device: Device) : Question(device)
    class Leave(device: Device) : Question(device)
    class DeleteAccount(device: Device) : Question(device)
}

@Composable
private fun Menu(device: Device, isOnline: Boolean, isSelf: Boolean, isPublished: Boolean, onUpdate: () -> Unit, onUnlock: (() -> Unit)?, onAsk: (Question) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    val here = LocalContext.current.here
    @Composable fun item(text: String, needsLine: Boolean, action: () -> Unit) =
        DropdownMenuItem({ Text(text, style = MaterialTheme.typography.bodyMedium) }, { isOpen = false; action() }, enabled = isOnline || !needsLine)
    Box {
        IconButton({ isOpen = true }) { Icon(painterResource(R.drawable.dots), "More for ${device.name}", tint = LocalContentColor.current) }
        DropdownMenu(isOpen, { isOpen = false }) {
            if (onUnlock != null) item("Unlock after a restart", true, onUnlock)
            item("Rename", true) { onAsk(Question.Rename(device)) }
            if (!isSelf) item("Remove", true) { onAsk(Question.Remove(device)) }
            else {
                if (isPublished) item("Check for updates", false, onUpdate)
                item("Remove this $here", false) { onAsk(Question.Leave(device)) }
                if (isPublished) item("Delete account", true) { onAsk(Question.DeleteAccount(device)) }
            }
        }
    }
}

@Composable
private fun Ask(question: Question, actions: Actions, onDone: () -> Unit) {
    val device = question.device
    when (question) {
        is Question.Rename -> {
            var name by remember { mutableStateOf(device.name) }
            val save = { Membership.clean(name).let { if (it.isNotEmpty()) actions.rename(device, it) }; onDone() }
            Dialog("Rename “${device.name}”", "Save", save, onDone) { SailField(name, "Name", save, KeyboardCapitalization.Words) { name = it } }
        }
        is Question.Approve -> Dialog("Approve “${device.name}”?", "Approve", { actions.approve(device); onDone() }, onDone) {
            Text("It can then control your Macs. Approve it only if it's yours, and it shows this code:"); CheckCode(device.id)
        }
        is Question.Remove -> Dialog("Remove “${device.name}”?", "Remove", { actions.remove(device); onDone() }, onDone) {
            Text("It can no longer connect to your Macs, and is disconnected if it's in use now. Passkeys that you added on it stop working too. To use it again, pair it again.")
        }
        is Question.Leave -> Dialog("Remove this ${LocalContext.current.here} from your devices?", "Remove", { actions.leave(); onDone() }, onDone) {
            Text("It can then no longer control your Macs, until you pair it again.")
        }
        is Question.DeleteAccount -> Dialog("Delete your account?", "Delete", { actions.deleteAccount(); onDone() }, onDone) {
            Text("This disconnects all of your devices and deletes everything that Skiff's service knows about you, including your passkeys. To use Skiff again, you start from the beginning.")
        }
    }
}

@Composable
fun Dialog(title: String, action: String, onAction: () -> Unit, onDone: () -> Unit, canCancel: Boolean = true, content: @Composable () -> Unit) = AlertDialog(
    onDone, { TextButton(onAction) { Text(action, color = SAIL) } }, dismissButton = { if (canCancel) TextButton(onDone) { Text("Cancel", color = DOCK_TEXT) } },
    title = { Text(title, style = MaterialTheme.typography.titleMedium) }, text = {
        LocalView.current.rootView.filterTouchesWhenObscured = true
        Column(Modifier.fillMaxWidth(), Arrangement.spacedBy(10.dp)) { content() }
    },
)

@Composable
fun SailField(text: String, label: String, onDone: () -> Unit, capitals: KeyboardCapitalization = KeyboardCapitalization.None, onChange: (String) -> Unit) = TextField(
    text, onChange, Modifier.fillMaxWidth(), label = { Text(label) }, singleLine = true, shape = RoundedCornerShape(16.dp),
    keyboardOptions = KeyboardOptions(capitalization = capitals, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { onDone() }),
    colors = sailColors(),
)

@Composable
fun sailColors() = TextFieldDefaults.colors(
    focusedTextColor = INK, unfocusedTextColor = INK, focusedContainerColor = SAIL, unfocusedContainerColor = SAIL, cursorColor = HULL,
    focusedLabelColor = INK, unfocusedLabelColor = INK, focusedIndicatorColor = Transparent, unfocusedIndicatorColor = Transparent,
)
