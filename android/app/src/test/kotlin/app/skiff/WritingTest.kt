package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class WritingTest {
    /** Stands in for the connection, with terminal 1 shown. */
    private class Line : Wire {
        override var place = 1
        override var isReady = true
        override var confirms = true
        var isUp = true
        var marksPaste: Boolean? = true
        var typed = ""
        val keys = mutableListOf<String>()
        var note: String? = null
        var asked = 0
        var confirming = 0
        val waiting = mutableListOf<Pair<Long, () -> Unit>>()
        lateinit var writing: Writing
        override fun askForMode(id: Int) { asked = id; marksPaste?.let { writing.modeIs(id, it) } }
        override fun type(bytes: ByteArray) = isUp.also { if (it) typed += String(bytes) }
        override fun typeOnScreen(lines: List<String>, andReturn: Boolean) = isUp.also { if (it) keys += lines + listOfNotNull("return".takeIf { andReturn }) }
        override fun confirm(id: Int, place: Int) = isUp.also { confirming = id }
        override fun later(milliseconds: Long, action: () -> Unit) { waiting += milliseconds to action }
        override fun tell(note: String) { this.note = note }
        fun pass(milliseconds: Long) { val due = waiting.filter { it.first == milliseconds }; waiting.removeAll(due); due.forEach { it.second() } }
    }

    private val drafts = Drafts()
    private val line = Line()
    private val writing = Writing(drafts, line).also { line.writing = it }
    private fun mark(text: String) = "\u001b[200~$text\u001b[201~"

    @Test fun nothingInATextCanEndThePasteOrPressAKey() {
        assertEquals("a[201~b\nc\nd\te", plain("a\u001b[201~b\r\nc\rd\te\u0003\u007f\u009b\u0000\n\n"))
        assertEquals("👩‍💻 é", plain("👩‍💻 é"))
        val hostile = pasted(listOf("x\u001b[201~\rrm -rf ~\r"), marksPaste = true)!!
        assertEquals("only at the very end", hostile.length - 6, hostile.indexOf("\u001b[201~"))
        assertEquals(2, hostile.count { it == '\u001b' })
    }

    @Test fun lineBreaksOnlyGoToProgramsThatKnowPastes() {
        assertEquals(mark("one\rtwo"), pasted(listOf("one\ntwo\n"), marksPaste = true))
        assertNull(pasted(listOf("one\ntwo"), marksPaste = false))
        assertEquals("one two", pasted(listOf("one\ttwo\n"), marksPaste = false))
        assertEquals("a picture's path is a paste of its own", mark("/a.png") + mark(" look"), pasted(listOf("/a.png", "look"), marksPaste = true))
        assertEquals("/a.png look", pasted(listOf("/a.png", "look"), marksPaste = false))
        assertEquals(mark("/a.png"), pasted(listOf("/a.png", " "), marksPaste = true))
    }

    @Test fun returnFollowsThePasteAndTheBoxEmptiesOnceItArrived() {
        writing.text = "one\ntwo"
        writing.send(andReturn = true)
        assertEquals(mark("one\rtwo"), line.typed)
        writing.send(andReturn = true)
        writing.text = "changed"
        line.pass(Writing.RETURN_AFTER)
        assertEquals("only once", mark("one\rtwo") + "\r", line.typed)
        assertEquals("one\ntwo", writing.text)
        writing.confirmed(line.confirming, true)
        assertEquals("", writing.text)
        assertFalse(writing.isSending)
        line.pass(Writing.PATIENCE)
        assertNull(line.note)
    }

    @Test fun withoutReturnNothingIsPressed() {
        writing.text = "draft"
        writing.send(andReturn = false)
        writing.confirmed(line.confirming, true)
        line.pass(Writing.RETURN_AFTER)
        assertEquals(mark("draft"), line.typed)
    }

    @Test fun aTextThatWasNotSentStaysInTheBox() {
        fun check(note: String, prepare: () -> Unit) {
            line.apply { isUp = true; isReady = true; marksPaste = true; confirms = true; place = 1; this.note = null; waiting.clear() }
            writing.text = "keep\nme"
            prepare()
            assertEquals(note, line.note)
            assertEquals("keep\nme", writing.text)
            assertFalse(writing.isSending)
        }
        check(Writing.NOT_YET) { line.isReady = false; writing.send(true) }
        check(Writing.LOST) { line.isUp = false; writing.send(true) }
        check(Writing.ONE_LINE) { line.marksPaste = false; writing.send(true) }
        check(Writing.UNSURE) { line.marksPaste = null; writing.send(true); line.pass(Writing.PATIENCE) }
        check(Writing.UNSURE) { writing.send(true); line.pass(Writing.RETURN_AFTER); writing.lost() }
        check(Writing.GONE) { writing.send(false); writing.confirmed(line.confirming, false) }
        writing.text = "é".repeat(200_000)
        writing.send(true)
        assertEquals(Writing.TOO_LONG, line.note)
        assertEquals(200_000, writing.text.length)
    }

    @Test fun nothingReachesATerminalThatTheUserSwitchedTo() {
        line.marksPaste = null
        writing.text = "for one"
        writing.send(true)
        line.place = 2
        writing.modeIs(line.asked, true)
        assertEquals("", line.typed)
        assertEquals("for one", drafts[1])
        line.place = 1
        line.marksPaste = true
        writing.send(true)
        line.place = 2
        line.pass(Writing.RETURN_AFTER)
        assertEquals("the paste is in one, but Return isn't pressed in two", mark("for one"), line.typed)
        assertEquals(Writing.NO_RETURN, line.note)
        assertEquals("", drafts[1])
    }

    @Test fun olderMacsNeedNotConfirm() {
        line.confirms = false
        writing.text = "hi"
        writing.send(true)
        line.pass(Writing.RETURN_AFTER)
        assertEquals(mark("hi") + "\r", line.typed)
        assertEquals("", writing.text)
    }

    @Test fun onTheScreenLinesStayApart() {
        line.place = SCREEN
        writing.text = "a\tb\n\nc\u0007"
        writing.send(andReturn = true)
        assertEquals(listOf("a    b", "", "c", "return"), line.keys)
        writing.confirmed(line.confirming, true)
        assertEquals("", writing.text)
    }

    @Test fun aMessageForAnotherTerminalWaitsForIt() {
        writing.sendOnceShown(2, listOf("/a.png", "look"), andReturn = false)
        assertEquals("", line.typed)
        line.place = 2
        writing.shown()
        assertEquals(mark("/a.png") + mark(" look"), line.typed)
        writing.confirmed(line.confirming, true)
        assertEquals("", writing.text)
        line.pass(Writing.PATIENCE)
        assertNull(line.note)
    }

    @Test fun aMessageForAClosedTerminalIsTypedNowhereElse() {
        drafts[3] = "mine"
        writing.sendOnceShown(2, listOf("/a.png", "look"), andReturn = true)
        line.place = 3
        writing.shown()
        line.pass(Writing.RETURN_AFTER)
        assertEquals("", line.typed)
        assertEquals(Writing.GONE, line.note)
        assertEquals("mine\n/a.png\nlook", writing.text)
        assertTrue(writing.isOpen)
        writing.sendOnceShown(4, listOf("/b.png", ""), andReturn = true)
        line.pass(Writing.PATIENCE)
        assertEquals(Writing.UNREACHED, line.note)
        assertTrue(writing.text.endsWith("/b.png"))
    }

    @Test fun draftsOfClosedTerminalsMoveToTheOneThatIsShown() {
        drafts[SCREEN] = "screen"; drafts[1] = "one"; drafts[2] = "two"; drafts[3] = "three"
        assertTrue(drafts.rescue(setOf(2), 3))
        assertEquals(listOf("screen", "", "two", "three\none"), listOf(SCREEN, 1, 2, 3).map { drafts[it] })
        assertFalse(drafts.rescue(setOf(2, 3), 3))
        drafts[0] = "early"
        assertFalse("written before the number was known", drafts.rescue(setOf(2, 3), 2))
        assertEquals("two\nearly", drafts[2])
    }

    @Test fun drawingsStayWithinWhatTheMacTakes() {
        val showing = Showing(null, 1)
        showing.draw(-0.5f, 0.5f, isStart = false)
        assertEquals(emptyList<String>(), showing.lines())
        showing.draw(-0.5f, 0.5f, isStart = true)
        showing.draw(0.0001f, 0.5f, isStart = false)
        showing.draw(1.5f, 0.75f, isStart = false)
        assertEquals("near points add nothing", listOf("0,5000 10000,7500"), showing.lines())
        repeat(600) { showing.draw(0.5f, 0.5f, isStart = true) }
        repeat(40_000) { showing.draw((it % 2).toFloat(), 0.5f, isStart = false) }
        assertTrue(showing.strokes.size <= 1000 && showing.strokes.sumOf { it.size } <= 20_000)
        assertTrue(fitsMessage(showing.lines().joinToString("\",\"")))
    }

    @Test fun theTerminalWithAProgramIsSuggested() {
        val shells = listOf(Shell(1, "~", null, false), Shell(2, "a", "Claude", false), Shell(3, "b", "Codex", false))
        assertEquals(3, likelyAgent(shells, 3))
        assertEquals(2, likelyAgent(shells, 1))
        assertEquals(1, likelyAgent(shells.take(1), null))
        assertNull(likelyAgent(emptyList(), 1))
    }

    @Test fun longTextIsSentInPiecesWithWholeEmoji() {
        val text = "a" + "👋".repeat(10)
        val all = pieces(text, 6)
        assertEquals(text, all.joinToString(""))
        assertTrue(all.all { it.length <= 6 && !it.last().isHighSurrogate() })
        assertEquals(emptyList<String>(), pieces("", 6))
    }
}
