package dev.skiff

import android.annotation.SuppressLint
import android.content.Context
import android.text.InputType
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.View
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager

/** Invisible view that receives the phone's keyboard, including suggestions, swiping and attached keyboards. */
@SuppressLint("ViewConstructor")
class Typing(context: Context, private val onText: (String) -> Unit, private val onKey: (String, List<String>) -> Unit) : View(context) {
    init { isFocusable = true; isFocusableInTouchMode = true }

    fun open() { requestFocus(); manager.showSoftInput(this, 0) }
    fun close() { manager.hideSoftInputFromWindow(windowToken, 0) }
    private val manager get() = context.getSystemService(InputMethodManager::class.java)

    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(info: EditorInfo): InputConnection {
        // Tells the keyboard not to "correct" commands and passwords, and not to learn from them.
        info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        info.imeOptions = EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_ACTION_NONE or EditorInfo.IME_FLAG_NO_PERSONALIZED_LEARNING
        return object : BaseInputConnection(this, false) {
            private var composing = ""

            override fun setComposingText(text: CharSequence, position: Int): Boolean {
                val (remove, add) = edit(composing, text.toString())
                repeat(remove) { onKey("delete", emptyList()) }
                if (add.isNotEmpty()) onText(add)
                composing = text.toString()
                return true
            }

            override fun commitText(text: CharSequence, position: Int): Boolean { setComposingText(text, position); composing = ""; return true }
            override fun finishComposingText(): Boolean { composing = ""; return true }
            override fun deleteSurroundingText(before: Int, after: Int): Boolean {
                repeat(before.coerceAtMost(200)) { onKey("delete", emptyList()) }
                repeat(after.coerceAtMost(200)) { onKey("forwarddelete", emptyList()) }
                return true
            }

            override fun sendKeyEvent(event: KeyEvent): Boolean { if (event.action == KeyEvent.ACTION_DOWN) pressed(event); return true }
            override fun performEditorAction(action: Int): Boolean { onKey("return", emptyList()); return true }
        }
    }

    override fun onKeyDown(code: Int, event: KeyEvent) = pressed(event) || super.onKeyDown(code, event)

    private fun pressed(event: KeyEvent): Boolean {
        val modifiers = held(event.metaState)
        NAMED[event.keyCode]?.let { onKey(it, modifiers); return true }
        val character = event.getUnicodeChar(event.metaState and (KeyEvent.META_SHIFT_MASK or KeyEvent.META_CAPS_LOCK_ON))
        if (character == 0 || event.isSystem) return false
        val text = String(Character.toChars(character and KeyCharacterMap.COMBINING_ACCENT_MASK))
        if (modifiers.any { it != "shift" }) onKey(text, modifiers) else onText(text)
        return true
    }

    companion object {
        private val NAMED = mapOf(
            KeyEvent.KEYCODE_ENTER to "return", KeyEvent.KEYCODE_NUMPAD_ENTER to "return", KeyEvent.KEYCODE_TAB to "tab",
            KeyEvent.KEYCODE_DEL to "delete", KeyEvent.KEYCODE_FORWARD_DEL to "forwarddelete", KeyEvent.KEYCODE_ESCAPE to "escape",
            KeyEvent.KEYCODE_DPAD_LEFT to "left", KeyEvent.KEYCODE_DPAD_RIGHT to "right", KeyEvent.KEYCODE_DPAD_UP to "up", KeyEvent.KEYCODE_DPAD_DOWN to "down",
            KeyEvent.KEYCODE_MOVE_HOME to "home", KeyEvent.KEYCODE_MOVE_END to "end", KeyEvent.KEYCODE_PAGE_UP to "pageup", KeyEvent.KEYCODE_PAGE_DOWN to "pagedown",
        )

        fun held(state: Int) = buildList {
            if (state and KeyEvent.META_META_ON != 0) add("cmd")
            if (state and KeyEvent.META_CTRL_ON != 0) add("ctrl")
            if (state and KeyEvent.META_ALT_ON != 0) add("alt")
            if (state and KeyEvent.META_SHIFT_ON != 0) add("shift")
        }

        /** How many characters to delete, then what to type, to turn one text into the other. */
        fun edit(old: String, new: String): Pair<Int, String> {
            var same = old.commonPrefixWith(new).length
            if (same > 0 && old.getOrNull(same - 1)?.isHighSurrogate() == true) same--
            return old.codePointCount(same, old.length) to new.substring(same)
        }

        fun terminalBytes(key: String, modifiers: List<String>): ByteArray {
            val plain = when (key) {
                "return" -> "\r"; "tab" -> if ("shift" in modifiers) "\u001b[Z" else "\t"; "delete" -> "\u007f"; "escape" -> "\u001b"
                "up" -> "\u001b[A"; "down" -> "\u001b[B"; "right" -> "\u001b[C"; "left" -> "\u001b[D"
                "home" -> "\u001b[H"; "end" -> "\u001b[F"; "pageup" -> "\u001b[5~"; "pagedown" -> "\u001b[6~"; "forwarddelete" -> "\u001b[3~"
                else -> if ("ctrl" in modifiers && key.length == 1 && key[0].uppercaseChar() in '@'..'_') (key[0].uppercaseChar() - '@').toChar().toString() else key
            }
            return (if ("alt" in modifiers) "\u001b$plain" else plain).toByteArray()
        }
    }
}
