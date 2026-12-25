package app.skiff

import android.content.Context
import android.graphics.SurfaceTexture
import android.os.Handler
import android.os.Looper
import android.view.Surface
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import org.json.JSONArray
import org.json.JSONObject
import java.security.PrivateKey

/** What a Mac said about waking and unlocking it. Another Mac checks the signature, so this only passes it on. */
class RescueCard(val text: String, val signature: String) {
    private val content = runCatching { JSONObject(text) }.getOrDefault(JSONObject())
    val wakes get() = content.optBoolean("wakes")
    val user: String get() = content.optString("user")
    val canUnlock get() = user.isNotEmpty() && (content.optJSONArray("keys")?.length() ?: 0) > 0
    private val networks get() = runCatching { content.optJSONArray("nets").objects().mapNotNull { network(it.optString("ip"), it.optInt("bits")) } }.getOrDefault(emptyList())

    /** Whether both were on the same network when they last said so. Many homes use the same numbers, so this is only a hint. */
    fun isNear(other: RescueCard) = networks.any { it in other.networks }

    private fun network(ip: String, bits: Int): Pair<Long, Int>? {
        val parts = ip.split(".").map { it.toIntOrNull()?.takeIf { part -> part in 0..255 } ?: return null }
        if (parts.size != 4 || bits !in 8..30) return null
        return (parts.fold(0L) { sum, part -> sum * 256 + part } shr (32 - bits)) to bits
    }
}

/** The cards of the Macs that this device was connected to. A Mac whose Skiff is too old has none, and can't help another one either. */
class Rescue(context: Context) {
    private val saved = context.getSharedPreferences("rescue", Context.MODE_PRIVATE)

    fun card(mac: String) = saved.getString(mac, null)?.let { runCatching { JSONObject(it) }.getOrNull() }?.let { RescueCard(it.optString("card"), it.optString("sig")) }

    fun keep(mac: String, card: RescueCard) {
        if (card.text.length + card.signature.length < 20_000) saved.edit().putString(mac, JSONObject().put("card", card.text).put("sig", card.signature).toString()).apply()
    }

    fun keepOnly(macs: Set<String>) = (saved.all.keys - macs).forEach { saved.edit().remove(it).apply() }

    /** The Mac that can do something for [target]: best a free one that was on the same network. */
    fun helper(target: String, macs: List<Device>, trusted: Set<String>): Device? {
        val card = card(target) ?: return null
        return best(macs.filter { it.id != target && it.id in trusted && it.isReady }.mapNotNull { mac -> card(mac.id)?.let { mac to it.isNear(card) } })
    }

    companion object {
        fun best(helpers: List<Pair<Device, Boolean>>) = helpers.maxWithOrNull(compareBy({ it.second }, { it.first.busy.isEmpty() }))?.first
    }
}

/** A short visit to [helper], which wakes or unlocks [target]. Main thread only. */
class Errand(context: Context, fleet: Fleet, val helper: Device, val target: Device, val key: PrivateKey, card: RescueCard, password: String?, private val onDone: (Errand, word: String) -> Unit) : Link.Listener {
    val isUnlocking = password != null
    private val main = Handler(Looper.getMainLooper())
    private val texture = SurfaceTexture(false)
    private val surface = Surface(texture) // never shows anything, because an errand brings no picture
    private var request: JSONObject? = JSONObject().put("t", if (isUnlocking) "unlock" else "wake").put("s", card.text).put("b", card.signature).apply { password?.let { put("m", JSONArray(listOf(it))) } }
    private var isDone = false
    private val link: Link = Link(context, fleet, helper.id, key, take = false, surface, this, greeting = "errand")

    init { main.postDelayed({ done("late") }, if (isUnlocking) 150_000 else 40_000) }

    private fun done(word: String) {
        if (isDone) return
        close()
        onDone(this, word)
    }

    fun close() {
        if (isDone) return
        isDone = true
        request = null
        main.removeCallbacksAndMessages(null)
        val isSent = link.send("control", JSONObject().put("t", "bye").put("s", "closed"))
        main.postDelayed({ link.close(); surface.release(); texture.release() }, if (isSent) 250 else 0)
    }

    /** Later, because the link reports first while it is still being made. */
    override fun onStatus(status: Link.Status) {
        main.post {
            if (isDone || status == Link.Status.Connecting) return@post
            val request = request
            if (status == Link.Status.MacOffline) done("away")
            else if (request == null) done("late") // the line broke after it went out, and a password never goes out twice
            else { this.request = null; link.send("control", request) }
        }
    }

    override fun onMessage(message: JSONObject) { if (message.optString("t") == "errand") done(message.optString("s")) }
    override fun onEnd(why: String) { main.post { done(if (why == "busy") "used" else "away") } }

    companion object {
        /** What to tell the user. */
        fun result(word: String, target: String, helper: String) = when (word) {
            "sent" -> "“$helper” sent a signal to wake “$target”. It can take a minute. It doesn't work if “$target” is shut down, on battery, or a laptop with its lid closed."
            "unlocked" -> "“$target” is unlocked and starting macOS. Skiff can connect once someone has logged in there. Until then, you can reach it from “$helper” with Screen Sharing or SSH."
            "unsure" -> "“$target” took the password, but didn't say whether it was right. Wait two minutes before you try again."
            "refused" -> "“$target” didn't accept the password. After several wrong ones, it makes you wait."
            "later" -> "“$target” doesn't take a password right now, probably after too many wrong ones. Wait a while, then try again."
            "open" -> "“$target” isn't waiting for its password, so none was sent. If Skiff can't connect, nobody has logged in there yet."
            "absent" -> "“$helper” couldn't find “$target”. Both must be on the same network, and “$target” may need a cable."
            "stranger" -> "Something else answers in place of “$target”, so no password was sent. If macOS was installed again there, connect to it with Skiff once first."
            "password" -> "That password has characters that can't be typed there."
            "offline" -> "“$helper” isn't on a local network."
            "blocked" -> "macOS doesn't let “$helper” reach other devices nearby. Allow Skiff there under System Settings > Privacy & Security > Local Network."
            "untrusted" -> "“$helper” doesn't know “$target” well enough. Connect to “$target” with Skiff once when it's back."
            "used" -> "“$helper” is in use by another device. Try again when it's free."
            "busy" -> "“$helper” is still busy with your last try. Wait a minute."
            else -> "“$helper” didn't answer in time. Try again."
        }

        const val NO_WAKE = "It isn't set to wake up over the network. When you're back at it, turn on “Wake for network access” in its System Settings, under Energy, or under Battery > Options on a laptop."
    }
}

@Composable
fun OnErrand(errand: Errand, onCancel: () -> Unit) {
    BackHandler(onBack = onCancel)
    Sea(if (errand.isUnlocking) "Unlocking ${errand.target.name}" else "Waking ${errand.target.name}", "Asking “${errand.helper.name}” to do it. This can take a minute.", Boat.Sailing) { SailButton("Cancel", onClick = onCancel) }
}

/** The password is only kept while this is open. */
@Composable
fun AskForPassword(target: String, user: String, helper: String, onUnlock: (String) -> Unit, onDone: () -> Unit) {
    var password by remember { mutableStateOf("") }
    val unlock = { if (password.isNotEmpty()) onUnlock(password) }
    Dialog("Unlock “$target”", "Unlock", unlock, onDone) {
        Text("After a restart, a Mac with FileVault waits for its password. Enter the password of “$user” on “$target”. It goes encrypted to “$helper”, which types it in. Skiff doesn't save it.")
        TextField(
            password, { password = it }, Modifier.fillMaxWidth(), label = { Text("Password") }, singleLine = true, shape = RoundedCornerShape(16.dp), visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(autoCorrectEnabled = false, keyboardType = KeyboardType.Password, imeAction = ImeAction.Done), keyboardActions = KeyboardActions(onDone = { unlock() }), colors = sailColors(),
        )
    }
}
