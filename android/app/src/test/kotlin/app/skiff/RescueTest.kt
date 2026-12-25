package app.skiff

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RescueTest {
    private fun card(ip: String, bits: Int = 24, rest: String = "") = RescueCard("""{"nets":[{"mac":"02:00:00:00:00:01","ip":"$ip","bits":$bits}]$rest}""", "")
    private fun mac(id: String, busy: String = "") = Device(id, "", id, "mac", online = true, host = true, busy = busy)

    @Test fun cardsSayWhatAMacCanDo() {
        val full = card("192.168.1.2", rest = ""","wakes":true,"user":"sam","keys":["ssh-ed25519 AAAA"]""")
        assertTrue(full.wakes && full.canUnlock)
        assertFalse(card("192.168.1.2", rest = ""","user":"sam","keys":[]""").canUnlock)
        assertFalse(card("192.168.1.2", rest = ""","user":"","keys":["ssh-ed25519 AAAA"]""").canUnlock)
    }

    @Test fun brokenCardsPromiseNothing() {
        for (text in listOf("", "[]", "nonsense", "{}", """{"nets":7,"keys":"x","user":{}}""", """{"nets":[1,2]}""")) {
            val card = RescueCard(text, "")
            assertFalse(text, card.wakes || card.canUnlock || card.isNear(card))
        }
    }

    @Test fun macsOnTheSameNetworkAreNear() {
        assertTrue(card("192.168.1.2").isNear(card("192.168.1.200")))
        assertFalse(card("192.168.1.2").isNear(card("192.168.2.2")))
        assertFalse(card("10.0.0.1", 16).isNear(card("10.0.0.2", 24)))
        for (bad in listOf("", "1.2.3", "1.2.3.256", "1.2.3.-1", "a.b.c.d")) assertFalse(bad, card(bad).isNear(card(bad)))
        for (bits in listOf(-1, 0, 7, 31, 99)) assertFalse("$bits", card("10.0.0.1", bits).isNear(card("10.0.0.1", bits)))
    }

    @Test fun theNearestFreeMacHelps() {
        val (far, busy, near) = listOf(mac("far"), mac("busy", busy = "x"), mac("near"))
        assertEquals(near, Rescue.best(listOf(far to false, busy to true, near to true)))
        assertEquals("a far one can't reach it at all", busy, Rescue.best(listOf(far to false, busy to true)))
        assertNull(Rescue.best(emptyList()))
    }

    @Test fun everyAnswerHasItsOwnWords() {
        val words = listOf("sent", "unlocked", "unsure", "refused", "later", "open", "absent", "stranger", "password", "offline", "blocked", "untrusted", "used", "busy", "a word from a newer Mac")
        assertEquals(words.size, words.map { Errand.result(it, "Studio", "Mini") }.toSet().size)
    }
}
