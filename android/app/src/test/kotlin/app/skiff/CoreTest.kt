package app.skiff

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.nio.ByteBuffer
import java.util.Base64

class CoreTest {
    private val group = "00112233445566778899aabbccddeeff"
    private class Tester(val id: String, val key: String, private val private: String) {
        val signer get() = Crypto.privateKey(Base64.getDecoder().decode(private))
        fun listed(kind: String = "mac") = Device(id, key, "Tester", kind)
    }
    private val a = Tester("f2e579e7b14256fbdf2dce4d95c2e9d0", "BHc9iDjtJE8yIf1Y0SXkcmcqF5rpWT6h3oCxxXOgYvzJRX2b2zmt8mkA+mOX426YsXwAOUdrMpIDrW2TAz91EW4=",
        "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgg9gj3paXdoInTj0CznFsuIhbxdVQMzNCA2ASaqZkNeuhRANCAAR3PYg47SRPMiH9WNEl5HJnKhea6Vk+od6AscVzoGL8yUV9m9s5rfJpAPpjl+NumLF8ADlHazKSA61tkwM/dRFu")
    private val b = Tester("a4827f67d51950384bdbbaf2f812aa2b", "BA585w0xlp7D2wdOB4YQAVr25K9D3GjiKAQe1smO7PVZ5BdAFzudw6Z0Wd4wlyJOo0bGTejO8AX5QcVbQmGlJ6o=",
        "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgrSDXgQZrNl9tVir59FSoNla+ZdpYgqHZBImJxc6OYAahRANCAAQOfOcNMZaew9sHTgeGEAFa9uSvQ9xo4igEHtbJjuz1WeQXQBc7ncOmdFneMJciTqNGxk3ozvAF+UHFW0JhpSeq")

    /** The same values are checked in the Mac's and the Worker's tests, which proves that all agree. */
    @Test fun identityMatchesTheMacAndTheWorker() {
        for (tester in listOf(a, b)) assertEquals(tester.id, Crypto.id(tester.key))
        assertTrue(Crypto.isSigned(a.key, "skiff2|add|$group|${b.id}", "MEYCIQDTd5OlcXI9WKX0g/izwfOKPctr+21mZHkCZAwGI+3iswIhAN2EC744sWJVk/OXSf8FO7Ar5PGFey7oLUCfkJkQMHri"))
        val body = """{"k":"hello","s":"test","v":2}"""
        val sig = "MEQCICDFnTZnE+iDU1FCvVsHo9E/StiapQaif6KsuodouDLgAiAce8fKyaZM0hJe7q5aVd4XO+eVlRYdYnyF85hK3Iv3Rw=="
        assertTrue(Crypto.isSigned(a.key, "skiff2|signal|$group|${a.id}|${b.id}|$body", sig))
        assertFalse("signed by someone else", Crypto.isSigned(b.key, "skiff2|signal|$group|${a.id}|${b.id}|$body", sig))
        assertFalse("meant for someone else", Crypto.isSigned(a.key, "skiff2|signal|$group|${b.id}|${a.id}|$body", sig))
        val release = JSONObject().put("build", 42).put("version", "1.1").put("url", "/x").put("sha256", "ab".repeat(32))
        assertFalse("a Mac's release is not one for Android", Release(release.put("sig", "MEQCIFfQFPePfrXR5u/6awkLOrfWuZv8JUOo72A8vGWhOqPxAiAGTt/K5vYzdBCEIS0QpgOSPaf3PZbBCakGgiGX1Zoljg==")).isSigned(a.key))
        assertTrue(Release(release.put("sig", Crypto.sign(a.signer, "skiff2|release|android|42|" + "ab".repeat(32)))).isSigned(a.key))
        assertEquals("F2E5 79E7 B142 56FB DF2D", Crypto.check(a.id))
        for (bad in listOf("", "AAAA", "not base64")) { assertNull(Crypto.id(bad)); assertFalse(Crypto.isSigned(bad, "x", sig)); assertFalse(Crypto.isSigned(a.key, "x", bad)) }
    }

    @Test fun aNewKeySignsAndIsTheRightSize() = repeat(50) { // some keys start with zeros
        val keys = Crypto.newKeys()
        val key = Crypto.key(keys.public)
        assertEquals(32, Crypto.id(key)!!.length)
        assertTrue(Crypto.isSigned(key, "hé", Crypto.sign(Crypto.privateKey(keys.private.encoded), "hé")))
    }

    @Test fun codesProveTheInvitation() {
        val text = "skiff2|wss://example.test|00112233445566778899aabbccddeeff|f2e579e7b14256fbdf2dce4d95c2e9d0|0123456789abcdef0123456789abcdef"
        val code = Code.parse(" $text\n")!!
        assertEquals(text, code.toString())
        assertEquals("869a8cd7c30db73efa7f017fc99c92c2ef5fb4f1bf145ac615f4ddec2853464d", code.invite)
        assertEquals("2ea3f1d090468775123f99b22b830dc868fe3e4ee240e5759171aeab4593d669", code.proof(b.id))
        assertNotNull(Code.parse(Code.new("ws://10.0.2.2:8787", group, a.id).toString()))
        for (bad in listOf("", "https://example.com", text.replace("skiff2", "skiff1"), text.replace("wss://", "javascript:"), text.replace(group, "short"), text.replace("test|", "test/|"), "$text|more")) assertNull(bad, Code.parse(bad))
        assertTrue(Code.isOld("skiff1|wss://a|AAAA"))
        assertTrue(Code.isId(group))
        for (bad in listOf("", group.uppercase(), "$group/", group.drop(1))) assertFalse(bad, Code.isId(bad))
    }

    private fun add(of: Tester, by: Tester, signer: Tester = by) = Add(of.id, by.id, Crypto.sign(signer.signer, "skiff2|add|$group|${of.id}"))
    private fun someone() = Crypto.newKeys().let { val key = Crypto.key(it.public); Tester(Crypto.id(key)!!, key, Base64.getEncoder().encodeToString(it.private.encoded)) }

    @Test fun trustFollowsAChainFromTheInviter() {
        val (me, c, stranger) = List(3) { someone() }
        val trust = Trust(mapOf(a.id to ""))
        fun update(devices: List<Tester>, adds: List<Add>) = trust.update(group, me.id, me.key, devices.map { it.listed() }, adds)
        update(listOf(me, a, b, c, stranger), listOf(add(c, b), add(b, a), add(stranger, stranger), add(stranger, a, signer = stranger)))
        assertEquals("in any order, but nobody can vouch for themselves", setOf(a.id, b.id, c.id), trust.trusted.keys)
        assertEquals(a.key, trust.trusted[a.id])
        val swapped = Device(stranger.id, someone().key, "Swapped", "mac")
        trust.update(group, me.id, me.key, listOf(me, a, b, c).map { it.listed() } + swapped, listOf(add(stranger, me)))
        assertFalse("its id isn't the hash of that key", stranger.id in trust.trusted)
        update(listOf(me, a, b, c, stranger), listOf(add(stranger, me)))
        assertTrue("this device vouched for it", stranger.id in trust.trusted)
    }

    @Test fun aRemovedDeviceNeverComesBack() {
        val (me, c) = List(2) { someone() }
        val trust = Trust(mapOf(a.id to a.key, b.id to b.key))
        trust.update(group, me.id, me.key, listOf(me, a, c).map { it.listed() }, listOf(add(c, b)))
        assertEquals("what it vouched for before still counts", setOf(a.id, c.id), trust.trusted.keys)
        assertEquals(setOf(b.id), trust.dropped)
        trust.update(group, me.id, me.key, listOf(me, a, b, c).map { it.listed() }, listOf(add(b, a), add(b, me)))
        assertFalse(b.id in trust.trusted)
    }

    @Test fun signingInTrustsNobodyUntilTheCodesWereCompared() {
        val (me, liar) = List(2) { someone() }
        val trust = Trust(isUnchecked = true)
        fun update(by: String, vararg devices: Tester) = trust.update(group, me.id, me.key, devices.map { it.listed() }, listOf(add(b, a), add(a, me), add(liar, liar)), by)
        update("", me, a, b)
        assertEquals("nobody to compare with yet", "", trust.approver)
        trust.confirm()
        update(someone().id, me, a, b)
        assertEquals("not a device of this group", "", trust.approver)
        assertTrue(trust.lacksApprover(listOf(me, a, b).map { it.listed() }))
        assertTrue(trust.isUnchecked)
        update(a.id, me, a, b)
        assertEquals(emptySet<String>(), trust.trusted.keys)
        update(liar.id, me, a, b, liar)
        assertEquals("the code on the screen must not change", a.id, trust.approver)
        assertFalse(trust.lacksApprover(listOf(me, a, b).map { it.listed() }))
        assertTrue("it was removed meanwhile", trust.lacksApprover(listOf(me, b).map { it.listed() }))
        assertEquals(emptySet<String>(), trust.trusted.keys)
        trust.confirm()
        update(liar.id, me, a, b, liar)
        assertFalse(trust.isUnchecked)
        assertFalse(trust.lacksApprover(emptyList()))
        assertEquals("and from there the usual rules", setOf(a.id, b.id), trust.trusted.keys)
    }

    @Test fun removingADeviceCountsHereAtOnce() {
        val (me, stranger) = List(2) { someone() }
        val trust = Trust(mapOf(a.id to a.key, b.id to b.key))
        trust.drop(b.id)
        trust.drop(stranger.id)
        assertEquals(setOf(a.id), trust.trusted.keys)
        trust.update(group, me.id, me.key, listOf(me, a, b, stranger).map { it.listed() }, listOf(add(b, a), add(b, me), add(stranger, a)))
        assertEquals("even if the Worker keeps listing them", setOf(a.id), trust.trusted.keys)
        assertEquals(setOf(b.id, stranger.id), trust.dropped)
    }

    private class Listener {
        val order = PacketOrder()
        fun put(vararg numbers: Int) = numbers.forEach { order.put(ByteBuffer.allocate(8).putInt(it).putInt(it).array()) }
        fun take() = order.take()?.let { if (it === PacketOrder.SILENCE) -1 else ByteBuffer.wrap(it).int }
        fun take(count: Int) = List(count) { take() }
    }

    @Test fun soundComesOutInOrder() = Listener().run {
        put(0, 2)
        assertNull("too little to start with", take())
        put(1)
        assertEquals(listOf(0, 1, 2, null), take(4))
        put(4)
        assertEquals("silence in place of the lost one, without waiting for more", listOf(-1, 4, null), take(3))
        put(7, 6, 1, 5)
        assertEquals("the late one is dropped", listOf(5, 6, 7), take(3))
        put(20)
        assertEquals("but never much silence", listOf(-1, -1, -1, 20), take(4))
        put(22)
        assertEquals(-1, take())
        put(21)
        assertEquals("its place is already taken", listOf(22, null), take(2))
        order.refill()
        put(23, 24)
        assertNull("after running dry it holds a few back again", take())
        put(25)
        assertEquals(listOf(23, 24, 25), take(3))
        order.put(ByteArray(3))
        assertNull(take())
    }

    @Test fun soundCatchesUpAndStartsOver() = Listener().run {
        put(*IntArray(301) { it })
        assertTrue("it never falls far behind, and skipping leaves no silence", take()!! >= 290)
        while (take() != null) Unit
        put(51)
        assertNull("249 back is a very late packet", take())
        put(50, 51, 52)
        assertEquals("250 back means that the Mac counts from the start", listOf(50, 51, 52), take(3))
    }

    @Test fun longTextIsMeasuredTheWayItTravels() {
        assertTrue(fitsMessage("a".repeat(249_998)))
        assertFalse(fitsMessage("a".repeat(249_999)))
        for (two in listOf("\n", "\t", "\"", "é")) { assertTrue(fitsMessage(two.repeat(124_999))); assertFalse(fitsMessage(two.repeat(125_000))) }
    }

    private class Desk(val answer: String = """{"k":"saved","name":"a 2.txt"}""", val breaksAfter: Int = Int.MAX_VALUE) {
        val lines = mutableListOf<String>()
        val sizes = mutableListOf<Int>()
        val file = ByteArrayOutputStream()
        var onPiece = {}
        val sender: FileSender = FileSender({ bytes, isPiece ->
            if (isPiece) { file.write(bytes); sizes += bytes.size; onPiece() } else lines += String(bytes)
            if (lines.last() == """{"k":"end"}""") sender().answer(JSONObject(answer))
            sizes.size < breaksAfter
        }, { 0 })
        private fun sender() = sender
    }

    @Test fun filesArriveWhole() {
        val content = ByteArray(100_000) { (it * 7).toByte() }
        val desk = Desk()
        var sent = 0L
        assertEquals("a 2.txt", desk.sender.send("a.txt", content.size.toLong(), content.inputStream()) { sent = it })
        assertArrayEquals(content, desk.file.toByteArray())
        assertTrue(desk.sizes.all { it in 1..FileSender.PIECE })
        assertEquals(100_000L, sent)
        assertEquals("a.txt", JSONObject(desk.lines.first()).getString("name"))
        assertEquals(100_000, JSONObject(desk.lines.first()).getInt("size"))
        assertEquals(2, desk.lines.size)
        assertEquals("", Desk("""{"k":"saved","name":""}""").sender.send("empty", 0, ByteArray(0).inputStream()))
    }

    @Test fun filesThatFailSaySo() {
        val content = ByteArray(100_000)
        fun failure(desk: Desk) = assertThrows(IOException::class.java) { desk.sender.send("a", 100_000, content.inputStream()) }
        assertEquals("The disk is full.", failure(Desk("""{"k":"failed","why":"The disk is full."}""")).message)
        assertTrue(failure(Desk(breaksAfter = 2)).message!!.contains("lost"))
        val stopped = Desk().apply { onPiece = { sender.cancel() } }
        assertTrue(failure(stopped) is Problem)
        assertEquals("""{"k":"cancel"}""", stopped.lines.last())
        assertEquals(1, stopped.sizes.size)
        val refused = Desk().apply { onPiece = { sender.lost() } }
        failure(refused)
        assertEquals(1, refused.sizes.size)
    }

    @Test fun switchingAppsLetsGoOfCommandLast() {
        val keys = Shortcut.App.messages().map { Triple(it.getInt("c"), it.getBoolean("on"), it.getJSONArray("m").length()) }
        assertEquals(listOf(Triple(55, true, 1), Triple(48, true, 1), Triple(48, false, 1), Triple(55, false, 0)), keys)
        val copy = Shortcut.Copy.messages().single()
        assertEquals("c", copy.getString("s"))
        assertEquals("cmd", (copy.get("m") as JSONArray).getString(0))
    }

    @Test fun cameraShowsEverythingThenFollowsThePointer() {
        val camera = Camera().apply { setPhone(1080f, 2400f); setCovered(200f); setMac(1512f, 982f, 0f, 0f) }
        assertEquals(1080f / 1512, camera.scale, 0.001f)
        assertEquals(0f, camera.x, 0.01f)
        assertEquals("centred in the free part", 1100f, (982f / 2 - camera.y) * camera.scale, 1f)
        val before = (300f / camera.scale + camera.x) to (1000f / camera.scale + camera.y)
        camera.pinch(4f, 300f, 1000f, 0f, 0f)
        assertEquals("the spot under the fingers stays put", before.first, 300f / camera.scale + camera.x, 0.5f)
        repeat(100) { camera.movePointer(200f, 200f) }
        assertEquals(1511f, camera.pointerX, 0.01f)
        assertEquals("the view followed to the far corner", 1512f, camera.x + 1080f / camera.scale, 0.5f)
        assertEquals(982f, camera.y + 2200f / camera.scale, 0.5f)
        val zoomed = camera.seen
        camera.setMac(1512f, 982f, 0f, 0f)
        assertEquals("reconnecting keeps the zoom", zoomed, camera.seen)
    }

    @Test fun aPictureLeavesOutTheButtonsAndTheBlackEdges() {
        val camera = Camera()
        assertNull(camera.visible)
        camera.apply { setPhone(1080f, 2400f); setCovered(200f); setMac(1512f, 982f, 0f, 0f) }
        assertEquals("all of the Mac, without what is above and below", Area(0f, 0f, 1512f, 982f), camera.visible)
        camera.pinch(6f, 0f, 1100f, 0f, 0f)
        val part = camera.visible!!
        assertEquals(1080f / camera.scale, part.w, 0.5f)
        assertTrue(part.x >= 0 && part.y >= 0 && part.x + part.w <= 1512.01f && part.y + part.h <= 982.01f)
        assertTrue("nothing from under the buttons", (part.y + part.h - camera.y) * camera.scale <= 2200.5f)
    }

    @Test fun aMouseReachesEveryCornerWhenZoomedIn() {
        val camera = Camera().apply { setPhone(1000f, 1100f); setCovered(100f); setMac(1500f, 1000f, 0f, 0f) }
        camera.point(500f, 0f)
        assertEquals("above the picture is its top edge", 0f, camera.pointerY, 0.01f)
        camera.pinch(3f, 500f, 500f, 0f, 0f)
        camera.point(500f, 500f)
        val middle = camera.x
        camera.point(700f, 500f)
        assertEquals("the middle does not slide the view", middle, camera.x, 0.01f)
        var last = camera.pointerX
        for (x in 710..1000 step 10) { camera.point(x.toFloat(), 500f); assertTrue(camera.pointerX > last); last = camera.pointerX }
        assertEquals(1499f, camera.pointerX, 0.01f)
        camera.point(0f, 1100f)
        assertEquals(0f, camera.pointerX, 0.01f)
        assertEquals("the buttons cover nothing", 999f, camera.pointerY, 0.01f)
    }

    @Test fun theKeyboardNeverShrinksTheMacToAThumbnail() {
        val camera = Camera().apply { setPhone(2400f, 1080f); setCovered(150f); setMac(1512f, 982f, 700f, 900f) }
        val whole = camera.seen
        for (covered in 150..930 step 60) camera.setCovered(covered.toFloat())
        assertEquals(1080 * 0.75f / 982, camera.scale, 0.001f)
        assertTrue("the pointer stays in sight", (900f - camera.y) * camera.scale in 0f..150f)
        for (covered in 930 downTo 150 step 60) camera.setCovered(covered.toFloat())
        assertEquals("closing it shows everything again", whole, camera.seen)
    }

    @Test fun viewsMatchFramesToRequests() {
        val views = Views()
        val areas = (1..3).map { Area(it.toFloat(), 0f, 1f, 1f) }
        assertEquals(listOf(1, 2, 3), areas.map(views::ask))
        assertNull("a fourth unanswered request could not be told apart", views.ask(areas[0]))
        assertEquals(areas[1], views.arrived(2))
        assertNotNull(views.ask(areas[0]))
        assertEquals(areas[2], views.arrived(3))
        assertEquals(areas[0], views.arrived(0))
        repeat(3) { views.ask(areas[0]) }
        views.startOver()
        assertNotNull("a new connection must be able to ask", views.ask(areas[1]))
    }

    @Test fun typingEditsOnlyWhatChanged() {
        assertEquals(0 to "lo", Typing.edit("hel", "hello"))
        assertEquals(2 to "p", Typing.edit("hello", "help"))
        assertEquals("one emoji is one delete", 1 to "😁", Typing.edit("a😀", "a😁"))
    }

    @Test fun aClosedTerminalGivesWayToItsNeighbor() {
        val (one, two, three) = (1..3).map { Shell(it, "~", null, false) }
        val all = listOf(one, two, three)
        assertEquals(three, neighbor(2, all, listOf(one, three)))
        assertEquals(two, neighbor(3, all, listOf(one, two)))
        assertNull("still there", neighbor(1, all, listOf(one, two)))
        assertNull("not known yet, so the Mac is about to answer", neighbor(4, all, listOf(one)))
        assertNull("none left", neighbor(1, listOf(one), emptyList()))
    }

    @Test fun onlyAClosedTerminalIsReplacedByAnother() {
        assertTrue(isAnother(2, 1))
        assertFalse(isAnother(2, 2))
        assertFalse("a new one", isAnother(0, 3))
        assertFalse("the last one", isAnother(null, 3))
    }

    @Test fun terminalKeys() {
        assertArrayEquals(byteArrayOf(3), Typing.terminalBytes("c", listOf("ctrl")))
        assertArrayEquals("\u001b[A".toByteArray(), Typing.terminalBytes("up", emptyList()))
        assertArrayEquals("\u001bb".toByteArray(), Typing.terminalBytes("b", listOf("alt")))
        assertArrayEquals(byteArrayOf(127), Typing.terminalBytes("delete", emptyList()))
    }
}
