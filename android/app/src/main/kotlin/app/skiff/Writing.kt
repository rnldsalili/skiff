package app.skiff

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlin.random.Random

/** Stands for the Mac's screen where a terminal's number is expected. */
const val SCREEN = -1

/** Without what could end a paste early or press a key. */
fun plain(text: String) = text.replace("\r\n", "\n").replace(Regex("[\r\u0085\u2028\u2029]"), "\n").filter { it == '\n' || it == '\t' || !it.isISOControl() }.trimEnd()

/** Never cuts an emoji in two. */
fun pieces(text: String, most: Int): List<String> = buildList {
    var from = 0
    while (from < text.length) {
        val end = minOf(from + most, text.length)
        val to = if (end < text.length && text[end - 1].isHighSurrogate()) end - 1 else end
        add(text.substring(from, to))
        from = to
    }
}

/** Null if the program would take the first line break for Return and run half a message. Each piece is a paste of its own, because agents only recognize a picture's path when it is alone. */
fun pasted(pieces: List<String>, marksPaste: Boolean): String? {
    val clean = pieces.map(::plain).filter(String::isNotEmpty)
    if (!marksPaste) return clean.joinToString(" ").replace('\t', ' ').takeIf { '\n' !in it }
    return clean.withIndex().joinToString("") { (index, text) -> "\u001b[200~${if (index > 0) " " else ""}${text.replace('\n', '\r')}\u001b[201~" }
}

/** What isn't sent yet, for each terminal and for the Mac's screen. */
class Drafts {
    private val texts = mutableStateMapOf<Int, String>()

    operator fun get(place: Int) = texts[place].orEmpty()
    operator fun set(place: Int, text: String) { if (text.isEmpty()) texts.remove(place) else texts[place] = text }
    fun add(place: Int, text: String) { this[place] = listOf(this[place], text).filter(String::isNotEmpty).joinToString("\n") }

    /** Moves what was meant for closed terminals [to] the one that is shown. True if there was something. */
    fun rescue(open: Set<Int>, to: Int): Boolean {
        val lost = texts.keys.filter { it != SCREEN && it != to && it !in open }.sorted()
        for (place in lost) { add(to, this[place]); this[place] = "" }
        return lost.any { it != 0 }
    }

    companion object {
        private val all = HashMap<String, Drafts>()
        /** Outlives the connection, which ends each time the user looks at another app. */
        fun of(mac: String) = all.getOrPut(mac, ::Drafts)
    }
}

/** What a message needs from the connection. */
interface Wire {
    /** [SCREEN], or the number of the terminal that is shown. */
    val place: Int
    /** False while typing could end up nowhere or in another terminal. */
    val isReady: Boolean
    /** False if the Mac's Skiff is too old to say whether a message arrived. */
    val confirms: Boolean
    fun askForMode(id: Int)
    fun type(bytes: ByteArray): Boolean
    fun typeOnScreen(lines: List<String>, andReturn: Boolean): Boolean
    fun confirm(id: Int, place: Int): Boolean
    fun later(milliseconds: Long, action: () -> Unit)
    fun tell(note: String)
}

/** Sends whole messages. Until one has arrived, it stays in the box. */
class Writing(private val drafts: Drafts, private val wire: Wire) {
    private class Message(val place: Int, val pieces: List<String>, val andReturn: Boolean, val isFromBox: Boolean) { val id = Random.nextInt(1, Int.MAX_VALUE) }

    var isOpen by mutableStateOf(false)
    var isFocused = false
    private var sending by mutableStateOf<Message?>(null)
    private var waiting: Message? = null
    val isSending get() = sending != null
    var text: String
        get() = drafts[wire.place]
        set(new) { if (!isSending) drafts[wire.place] = new }

    fun send(andReturn: Boolean) {
        if (text.isNotBlank() && !isSending) begin(Message(wire.place, listOf(text), andReturn, isFromBox = true))
    }

    /** For a terminal that is about to be shown. */
    fun sendOnceShown(place: Int, pieces: List<String>, andReturn: Boolean) {
        val message = Message(place, pieces, andReturn, isFromBox = false)
        waiting = message
        wire.later(PATIENCE) { if (waiting === message) { waiting = null; fail(message, UNREACHED) } }
    }

    /** The terminal at [Wire.place] is shown and takes what is typed. */
    fun shown() {
        val message = waiting ?: return
        waiting = null
        if (message.place == wire.place) begin(message) else fail(message, GONE)
    }

    fun rescue(open: Set<Int>): Boolean {
        val place = wire.place
        sending?.let { if (it.place != SCREEN && it.place != place && it.place !in open) fail(it, GONE) }
        return drafts.rescue(open, place)
    }

    private fun begin(message: Message) {
        when {
            isSending -> return fail(message, NOT_YET, keepsOther = true)
            !message.pieces.all(::fitsMessage) -> return fail(message, TOO_LONG)
            !wire.isReady -> return fail(message, NOT_YET)
        }
        sending = message
        wire.later(PATIENCE) { if (sending === message) fail(message, UNSURE) }
        if (message.place != SCREEN) return wire.askForMode(message.id)
        val lines = message.pieces.flatMap { plain(it).replace("\t", "    ").split('\n') }
        if (wire.typeOnScreen(lines, message.andReturn)) confirm(message) else fail(message, LOST)
    }

    fun modeIs(id: Int, marksPaste: Boolean) {
        val message = sending?.takeIf { it.id == id } ?: return
        if (wire.place != message.place || !wire.isReady) return fail(message, NOT_YET)
        val paste = pasted(message.pieces, marksPaste) ?: return fail(message, ONE_LINE)
        if (!wire.type(paste.toByteArray())) return fail(message, LOST)
        if (!message.andReturn) return confirm(message)
        wire.later(RETURN_AFTER) {
            when {
                sending !== message -> {}
                wire.place != message.place -> { done(message); wire.tell(NO_RETURN) }
                wire.isReady && wire.type("\r".toByteArray()) -> confirm(message)
                else -> fail(message, UNSURE)
            }
        }
    }

    private fun confirm(message: Message) {
        if (!wire.confirms) done(message) else if (!wire.confirm(message.id, message.place)) fail(message, UNSURE)
    }

    fun confirmed(id: Int, isGood: Boolean) {
        val message = sending?.takeIf { it.id == id } ?: return
        if (isGood) done(message) else fail(message, GONE)
    }

    fun lost() { sending?.let { fail(it, UNSURE) } }

    private fun done(message: Message) {
        sending = null
        if (message.isFromBox) drafts[message.place] = ""
    }

    private fun fail(message: Message, why: String, keepsOther: Boolean = false) {
        if (!keepsOther) sending = null
        if (!message.isFromBox) drafts.add(wire.place, message.pieces.filter(String::isNotBlank).joinToString("\n"))
        isOpen = true
        wire.tell(why)
    }

    companion object {
        /** An agent that is still opening the picture takes Return as the end of the message and leaves the picture out. */
        const val RETURN_AFTER = 400L
        const val PATIENCE = 8000L
        const val ONE_LINE = "This program would run each line by itself. Put your text on one line, then send it again."
        const val TOO_LONG = "That's too long to send at once. Send it in parts."
        const val NOT_YET = "It wasn't sent, because the terminal isn't ready. Try again in a moment."
        const val LOST = "It wasn't sent, because the connection was lost. Try again once you're connected."
        const val UNSURE = "Your Mac didn't say that it arrived. Look there before you send it again."
        const val UNREACHED = "It wasn't sent, because the terminal didn't open. It's in the writing box."
        const val GONE = "That terminal is closed, so it wasn't sent there. It's in the writing box."
        const val NO_RETURN = "Your text is in the other terminal, but Return wasn't pressed there."
    }
}

@Composable
fun WritingBox(session: Session) {
    val writing = session.writing
    val focus = remember { FocusRequester() }
    val isWide = LocalConfiguration.current.screenWidthDp >= 600
    BackHandler { writing.isOpen = false }
    LaunchedEffect(Unit) { focus.requestFocus() }
    DisposableEffect(Unit) { onDispose { writing.isFocused = false } }
    val label = if (!session.inTerminal) "Write to the Mac" else "Write to ${session.shells.find { it.number == session.shell }?.name ?: "the terminal"}"
    val field = @Composable { modifier: Modifier ->
        MessageField(writing.text, label, if (isShort()) 2 else 5, { writing.send(andReturn = true) }, modifier.focusRequester(focus).onFocusChanged { writing.isFocused = it.hasFocus }) { writing.text = it }
    }
    val close = @Composable { IconButton({ writing.isOpen = false }) { Icon(painterResource(R.drawable.close), "Close the writing box", Modifier.size(20.dp), DOCK_QUIET) } }
    val buttons = @Composable { SendButtons(writing.text.isNotBlank() && !writing.isSending) { writing.send(it) } }
    if (isWide) Row(Modifier.fillMaxWidth().padding(horizontal = 8.dp, vertical = 6.dp), Arrangement.spacedBy(4.dp), Alignment.Bottom) { close(); field(Modifier.weight(1f)); buttons() }
    else Column(Modifier.fillMaxWidth().padding(horizontal = 8.dp).padding(top = 8.dp, bottom = 4.dp)) {
        field(Modifier.fillMaxWidth())
        Row(verticalAlignment = Alignment.CenterVertically) { close(); Spacer(Modifier.weight(1f)); buttons() }
    }
}

@Composable
fun MessageField(text: String, label: String, maxLines: Int, onSend: () -> Unit, modifier: Modifier = Modifier, onChange: (String) -> Unit) = TextField(
    text, onChange,
    modifier.onPreviewKeyEvent {
        val isSend = it.key == Key.Enter && (it.isCtrlPressed || it.isMetaPressed)
        if (isSend && it.type == KeyEventType.KeyDown) onSend()
        isSend
    },
    textStyle = MaterialTheme.typography.bodyMedium, placeholder = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.bodyMedium) },
    maxLines = maxLines, shape = RoundedCornerShape(16.dp), keyboardOptions = KeyboardOptions(KeyboardCapitalization.Sentences, autoCorrectEnabled = true),
    colors = TextFieldDefaults.colors(
        focusedTextColor = DOCK_TEXT, unfocusedTextColor = DOCK_TEXT, focusedContainerColor = DOCK_KEY, unfocusedContainerColor = DOCK_KEY, cursorColor = HULL,
        focusedPlaceholderColor = DOCK_QUIET, unfocusedPlaceholderColor = DOCK_QUIET, focusedIndicatorColor = Color.Transparent, unfocusedIndicatorColor = Color.Transparent,
    ),
)

@Composable
fun SendButtons(isEnabled: Boolean, onSend: (andReturn: Boolean) -> Unit) = Row(horizontalArrangement = Arrangement.spacedBy(4.dp), verticalAlignment = Alignment.CenterVertically) {
    TextButton({ onSend(false) }, Modifier.heightIn(min = 48.dp).semantics { contentDescription = "Type it without pressing Return" }, isEnabled) { Text("Type only", style = MaterialTheme.typography.labelLarge) }
    Button({ onSend(true) }, Modifier.heightIn(min = 48.dp).semantics { contentDescription = "Send and press Return" }, isEnabled, RoundedCornerShape(14.dp), ButtonDefaults.buttonColors(HULL, INK)) { Text("Send", style = MaterialTheme.typography.labelLarge) }
}
