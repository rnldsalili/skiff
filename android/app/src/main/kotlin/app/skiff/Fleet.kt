package app.skiff

import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONObject
import org.webrtc.PeerConnection
import java.io.IOException
import java.security.PrivateKey
import java.util.concurrent.TimeUnit

/** Which messages this app speaks. The Worker and other devices use it to refuse or adapt. */
const val VERSION = 2
const val UNREACHABLE = "Skiff can't reach its service. Check your internet connection, then try again."

fun JSONArray?.objects() = if (this == null) emptyList() else (0 until length()).map(::getJSONObject)
fun JSONArray.strings() = (0 until length()).map(::getString)

object Http {
    val client: OkHttpClient by lazy { OkHttpClient.Builder().pingInterval(20, TimeUnit.SECONDS).build() }
    private val main = Handler(Looper.getMainLooper())

    /** Answers on the main thread with the HTTP status, or 0 when nobody answered. Every failure has an "error" to show. */
    fun call(method: String, url: String, token: String? = null, body: JSONObject? = null, then: (status: Int, answer: JSONObject) -> Unit) {
        val request = Request.Builder().url(url).method(method, body?.toString()?.toRequestBody("application/json".toMediaType()))
        token?.let { request.header("Authorization", "Bearer $it") }
        client.newCall(request.build()).enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) { main.post { then(0, JSONObject().put("error", UNREACHABLE)) } }
            override fun onResponse(call: Call, response: Response) {
                val answer = runCatching { JSONObject(response.use { it.body!!.string() }) }.getOrDefault(JSONObject())
                if (!response.isSuccessful && !answer.has("error")) answer.put("error", "Skiff's service has a problem right now. Try again in a few minutes.")
                main.post { then(response.code, answer) }
            }
        })
    }
}

/** The line to the Worker while the app is in front: who is in the group, who wants to join, and signals for the open session. Main thread only. */
class Fleet(private val me: Membership, private val listener: Listener) {
    interface Listener {
        fun onList()
        fun onAdded(name: String)
        fun onAccountPage(code: String)
        /** This device can't stay in the group. */
        fun onOut(why: Out)
    }

    enum class Out { Removed, Declined, NoApprover, TooOld }

    class Asking(val device: Device, val invite: String, val proof: String)
    class Invite(val code: Code, val key: PrivateKey)

    var isOnline by mutableStateOf(false); private set
    var isPending by mutableStateOf(false); private set
    /** Starts with this device alone, so that it can leave even if the Worker never answers. */
    var devices by mutableStateOf(listOf(Device(me.id, me.key, me.name, "android"))); private set
    var asking by mutableStateOf(emptyList<Asking>()); private set
    var trusted by mutableStateOf(me.trust.trusted.keys); private set
    /** Who let this device in, while the user still has to compare codes. Empty until the Worker says who, null if there is nothing to compare. */
    var unchecked by mutableStateOf(me.trust.run { approver.takeIf { isUnchecked } }); private set
    var invite by mutableStateOf<Invite?>(null); private set
    var link: Link? = null

    val self get() = find(me.id)
    val macs get() = devices.filter { it.isMac && it.id != me.id }
    fun find(id: String) = devices.find { it.id == id }

    private val main = Handler(Looper.getMainLooper())
    private var socket: WebSocket? = null
    private var lastState: JSONObject? = null

    /** Also starts over a line that may be dead without knowing it, for example after a change of network. */
    fun open() {
        close()
        val request = Request.Builder().url("${me.url}/v2/groups/${me.group}/socket?v=$VERSION&host=0").header("Authorization", "Bearer ${me.token}").build()
        socket = Http.client.newWebSocket(request, object : WebSocketListener() {
            private fun WebSocket.news(body: () -> Unit) { main.post { if (this === socket) body() } }
            override fun onMessage(webSocket: WebSocket, text: String) =
                webSocket.news { runCatching { received(JSONObject(text)) }.onFailure { Log.e("Skiff", "Bad message from the Worker", it) } }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) = webSocket.news { lost(if (code == 4001) 401 else 0) }
            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) = webSocket.news { lost(response?.code ?: 0) }
        })
    }

    fun close() {
        main.removeCallbacksAndMessages(null)
        val old = socket
        socket = null
        if (isOnline) old?.close(1000, null) else old?.cancel()
        isOnline = false
    }

    private fun lost(status: Int) {
        close()
        link?.cut()
        when (status) {
            401 -> listener.onOut(if (me.wasLetIn) Out.Removed else Out.Declined)
            410 -> listener.onOut(Out.TooOld)
            else -> main.postDelayed(::open, 2000)
        }
    }

    private fun received(message: JSONObject) {
        when (message.optString("k")) {
            "state" -> listed(message)
            "from" -> {
                val (from, body) = message.getString("from") to message.getString("body")
                val link = link?.takeIf { it.mac == from } ?: return
                if (Crypto.isSigned(me.trust.trusted[from].orEmpty(), "skiff2|signal|${me.group}|$from|${me.id}|$body", message.getString("sig"))) link.received(JSONObject(body))
            }
            "ice" -> link?.relays(message.getJSONArray("ice").objects().map { server ->
                PeerConnection.IceServer.builder(server.getJSONArray("urls").strings()).setUsername(server.optString("username")).setPassword(server.optString("credential")).createIceServer()
            }, message.optBoolean("limited"))
            "gone" -> if (message.getString("to") == link?.mac) link?.gone()
            "link" -> listener.onAccountPage(message.getString("code"))
        }
    }

    private fun listed(message: JSONObject) {
        isOnline = true
        isPending = message.optBoolean("pending")
        if (isPending) return
        lastState = message
        val list = message.getJSONArray("devices").objects().map(::Device)
        me.name = list.find { it.id == me.id }?.name ?: return lost(401)
        val trust = me.trust
        val adds = message.getJSONArray("adds").objects().map { Add(it.getString("id"), it.getString("by"), it.getString("sig")) }
        trust.update(me.group, me.id, me.key, list, adds, message.optString("by"))
        keep(trust)
        if (trust.lacksApprover(list)) { leave(); return listener.onOut(Out.NoApprover) }
        val (gone, here) = list.partition { it.id in trust.dropped }
        devices = here
        for (device in gone) send("remove") { put("id", device.id) }
        val waiting = message.optJSONArray("requests").objects().map { Asking(Device(it), it.optString("invite"), it.optString("proof")) }
            .filter { Crypto.id(it.device.key) == it.device.id && it.device.id !in trust.dropped }
        asking = waiting.filter { it.invite.isEmpty() }
        invite?.let { mine -> waiting.find { it.invite == mine.code.invite }?.let { answer(mine, it) } }
        listener.onList()
        link?.look()
    }

    private fun keep(trust: Trust) {
        me.trust = trust
        trusted = trust.trusted.keys
        unchecked = trust.approver.takeIf { trust.isUnchecked }
    }

    /** The user saw the right code on the device that let this one in. */
    fun confirm() {
        keep(me.trust.apply { confirm() })
        if (isOnline) lastState?.let(::listed)
    }

    private fun answer(mine: Invite, asking: Asking) {
        invite = null // good for one device
        if (asking.proof != mine.code.proof(asking.device.id)) return decline(asking.device.id)
        approve(asking.device.id, mine.key)
        listener.onAdded(asking.device.name)
    }

    private fun send(kind: String, fill: JSONObject.() -> Unit = {}) = socket?.send(JSONObject().put("k", kind).apply(fill).toString()) == true

    fun signal(to: String, key: PrivateKey, body: JSONObject, isCall: Boolean) = send("to") {
        val text = body.toString()
        put("to", to).put("body", text).put("sig", Crypto.sign(key, "skiff2|signal|${me.group}|${me.id}|$to|$text"))
        if (isCall) put("call", true)
    }

    /** Also vouches for everyone this device trusts, so that the new one learns whom to trust. */
    fun approve(id: String, key: PrivateKey): Boolean {
        val adds = (me.trust.trusted.keys + id).map { JSONObject().put("id", it).put("sig", Crypto.sign(key, "skiff2|add|${me.group}|$it")) }
        return send("approve") { put("id", id).put("adds", JSONArray(adds)) }
    }

    fun decline(id: String) { send("decline") { put("id", id) } }
    fun rename(id: String, name: String) { send("rename") { put("id", id).put("name", name) } }
    fun leave() = send("remove") { put("id", me.id) }

    /** Counts here at once, whatever the Worker does with it. */
    fun remove(id: String) {
        keep(me.trust.apply { drop(id) })
        devices = devices.filter { it.id != id }
        link?.look()
        send("remove") { put("id", id) }
    }

    fun askForAccountPage() { send("link") }

    fun invite(key: PrivateKey) {
        val new = Invite(Code.new(me.url, me.group, me.id), key)
        if (send("invite") { put("invite", new.code.invite) }) invite = new
    }

    fun stopInviting() {
        invite = null
        send("invite") { put("invite", "") }
    }
}
