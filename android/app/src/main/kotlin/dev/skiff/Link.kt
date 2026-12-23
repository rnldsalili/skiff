package dev.skiff

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONObject
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import java.nio.ByteBuffer
import java.util.UUID
import java.util.concurrent.TimeUnit

/** The connection to the Mac. Everything here runs on the main thread, except sending, which any thread may do. */
class Link(context: Context, private val pairing: Pairing, surface: Surface, private val listener: Listener) {
    interface Listener {
        fun onStatus(status: Status)
        fun onMessage(message: JSONObject)
        fun onTerminal(bytes: ByteArray)
        fun onStats(text: String, isLate: Boolean)
    }

    enum class Status { Connecting, MacOffline, Connected, NotPaired, Replaced }

    private val main = Handler(Looper.getMainLooper())
    private val timers = Any()
    private val http = OkHttpClient.Builder().pingInterval(20, TimeUnit.SECONDS).build()
    private val factory: PeerConnectionFactory
    private var socket: WebSocket? = null
    private var peer: PeerConnection? = null
    private var id = ""
    private var servers = emptyList<PeerConnection.IceServer>()
    private var early: MutableList<IceCandidate>? = null // candidates that arrive before the offer is in place
    @Volatile private var channels = emptyMap<String, DataChannel>()
    private var closed = false
    private var isOpen = false // the control channel works
    private var roundTrip = 0L
    @Volatile private var lastPong = 0L
    private var lastBytes = 0L
    private var lastBytesAt = 0L

    init {
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(context.applicationContext).createInitializationOptions(),
        )
        factory = PeerConnectionFactory.builder()
            .setFieldTrials("WebRTC-ForcePlayoutDelay/min_ms:0,max_ms:0/") // show frames on arrival
            .setVideoDecoderFactory(Decoder.Factory(surface))
            .createPeerConnectionFactory()
        connect()
    }

    fun close() {
        closed = true
        main.removeCallbacksAndMessages(null)
        drop()
        factory.dispose()
        http.dispatcher.executorService.shutdown()
    }

    fun send(channel: String, message: JSONObject) = send(channel, message.toString().toByteArray(), false)

    fun send(channel: String, bytes: ByteArray, binary: Boolean = true) {
        val target = channels[channel] ?: return
        runCatching { if (target.state() == DataChannel.State.OPEN) target.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), binary)) }
    }

    /** Cancels only what is scheduled for later. News from the connection waits in the same queue and must get through. */
    private fun stopTimers() = main.removeCallbacksAndMessages(timers)

    /** Forgets the connection but keeps the factory, ready to connect again. */
    private fun drop() {
        socket?.cancel(); socket = null
        val old = channels
        channels = emptyMap()
        old.values.forEach { it.unregisterObserver(); it.dispose() }
        peer?.dispose(); peer = null
        id = ""
        isOpen = false
    }

    private fun retry(after: Long) {
        stopTimers()
        main.postDelayed({ if (!closed) connect() }, timers, after)
    }

    private fun connect() {
        drop()
        listener.onStatus(Status.Connecting)
        main.postDelayed({ if (!isOpen) retry(0) }, timers, 20_000)
        val request = Request.Builder().url("${pairing.url}/phone").header("Authorization", "Bearer ${pairing.room}").build()
        socket = http.newWebSocket(request, object : WebSocketListener() {
            override fun onMessage(webSocket: WebSocket, text: String) { main.post { if (webSocket === socket) received(text) } }
            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                // Connecting again would only push the other device out in turn.
                if (code == 4000) main.post { if (webSocket === socket && !closed) { stopTimers(); drop(); listener.onStatus(Status.Replaced) } }
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                val code = response?.code
                main.post {
                    if (webSocket !== socket || closed) return@post
                    socket = null
                    when {
                        code == 401 -> { stopTimers(); listener.onStatus(Status.NotPaired) }
                        !isOpen -> retry(2000) // otherwise the video goes on without it
                    }
                }
            }
        })
    }

    private fun received(text: String) {
        if (text.startsWith("{")) { // from the Worker itself
            val message = JSONObject(text)
            message.optJSONArray("ice")?.let { list ->
                servers = (0 until list.length()).map { list.getJSONObject(it) }.map { server ->
                    val urls = server.getJSONArray("urls").let { urls -> (0 until urls.length()).map(urls::getString) }
                    PeerConnection.IceServer.builder(urls).setUsername(server.optString("username")).setPassword(server.optString("credential")).createIceServer()
                }
            }
            if (message.has("mac")) {
                if (message.getBoolean("mac")) hello()
                else if (!isOpen) { // keep waiting: the Worker tells us when the Mac appears
                    stopTimers()
                    listener.onStatus(Status.MacOffline)
                }
            }
            return
        }
        val signal = JSONObject(pairing.open(text, "mac") ?: return)
        if (signal.getString("s") != id) return
        when (signal.getString("k")) {
            "offer" -> answer(signal.getString("sdp"))
            "ice" -> {
                val candidate = IceCandidate(signal.optString("mid"), signal.optInt("line"), signal.getString("sdp"))
                early?.add(candidate) ?: peer?.addIceCandidate(candidate)
            }
        }
    }

    private fun signal(kind: String, fill: JSONObject.() -> Unit = {}) {
        socket?.send(pairing.seal(JSONObject().put("k", kind).put("s", id).apply(fill).toString(), "phone"))
    }

    private fun hello() {
        if (isOpen) return // the Mac only lost its line to Cloudflare
        listener.onStatus(Status.Connecting)
        id = UUID.randomUUID().toString()
        early = mutableListOf()
        signal("hello")
    }

    private fun answer(offer: String) {
        val config = PeerConnection.RTCConfiguration(servers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            bundlePolicy = PeerConnection.BundlePolicy.MAXBUNDLE
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY // survives Wi-Fi to mobile
        }
        val mine = id
        val peer = factory.createPeerConnection(config, Observer(mine)) ?: return retry(1000)
        this.peer = peer
        val then = { next: () -> Unit -> { main.post { if (id == mine) next() }; Unit } }
        peer.setRemoteDescription(Sdp(onSet = then {
            early?.forEach(peer::addIceCandidate)
            early = null
            peer.createAnswer(Sdp(onMade = { answer ->
                then {
                    peer.setLocalDescription(Sdp(), answer)
                    signal("answer") { put("sdp", answer.description) }
                }()
            }), MediaConstraints())
        }), SessionDescription(SessionDescription.Type.OFFER, offer))
    }

    private fun opened() {
        if (isOpen) return
        isOpen = true
        stopTimers()
        send("control", JSONObject().put("t", "ready"))
        lastPong = System.nanoTime()
        listener.onStatus(Status.Connected)
        measure()
    }

    private fun measure() {
        val silent = (System.nanoTime() - lastPong) / 1_000_000_000
        if (silent >= 8) return retry(0)
        send("control", JSONObject().put("t", "ping").put("at", System.nanoTime() / 1e6))
        peer?.getStats { report ->
            val all = report.statsMap.values
            val bytes = all.firstOrNull { it.type == "inbound-rtp" }?.members?.get("bytesReceived")?.toString()?.toLongOrNull() ?: 0
            val pair = all.firstOrNull { it.type == "transport" }?.members?.get("selectedCandidatePairId")?.let { report.statsMap[it] }
            val ends = listOf("localCandidateId", "remoteCandidateId").map { report.statsMap[pair?.members?.get(it)]?.members?.get("candidateType") }
            main.post {
                if (closed) return@post
                val now = System.nanoTime()
                val kbps = if (lastBytes in 1..bytes) (bytes - lastBytes) * 8_000_000 / (now - lastBytesAt) else 0
                lastBytes = bytes; lastBytesAt = now
                if (silent >= 3) return@post listener.onStats("No answer from your Mac for $silent seconds", true)
                listener.onStats("$roundTrip ms · ${if (kbps >= 1000) "%.1f Mbps".format(kbps / 1000f) else "$kbps kbps"} · ${if ("relay" in ends) "relay" else "direct"}", false)
            }
        }
        main.postDelayed(::measure, timers, 1000)
    }

    private fun lost(mine: String) = main.post { if (id == mine && !closed) retry(0) }

    private inner class Observer(private val mine: String) : PeerConnection.Observer {
        override fun onIceCandidate(candidate: IceCandidate) {
            main.post { if (id == mine) signal("ice") { put("sdp", candidate.sdp).put("mid", candidate.sdpMid).put("line", candidate.sdpMLineIndex) } }
        }

        override fun onConnectionChange(state: PeerConnection.PeerConnectionState) {
            when (state) {
                PeerConnection.PeerConnectionState.FAILED -> lost(mine)
                PeerConnection.PeerConnectionState.DISCONNECTED -> // short gaps often heal by themselves
                    main.postDelayed({
                        if (id == mine && peer?.connectionState() != PeerConnection.PeerConnectionState.CONNECTED) lost(mine)
                    }, 4000)
                else -> {}
            }
        }

        override fun onDataChannel(channel: DataChannel) {
            val label = channel.label()
            channel.registerObserver(object : DataChannel.Observer {
                override fun onBufferedAmountChange(previous: Long) {}
                override fun onStateChange() {
                    val state = channel.state()
                    main.post { if (id == mine && label == "control") { if (state == DataChannel.State.OPEN) opened() else if (state == DataChannel.State.CLOSED) lost(mine) } }
                }

                override fun onMessage(buffer: DataChannel.Buffer) {
                    val bytes = ByteArray(buffer.data.remaining()).also(buffer.data::get)
                    main.post { if (id == mine) if (label == "terminal") listener.onTerminal(bytes) else received(JSONObject(String(bytes))) }
                }

                private fun received(message: JSONObject) {
                    if (message.getString("t") != "pong") return listener.onMessage(message)
                    lastPong = System.nanoTime()
                    roundTrip = (lastPong / 1e6 - message.getDouble("at")).toLong()
                }
            })
            main.post {
                if (id != mine) return@post channel.dispose()
                channels = channels + (label to channel)
                if (label == "control" && channel.state() == DataChannel.State.OPEN) opened()
            }
        }

        override fun onSignalingChange(state: PeerConnection.SignalingState) {}
        override fun onIceConnectionChange(state: PeerConnection.IceConnectionState) {}
        override fun onIceConnectionReceivingChange(receiving: Boolean) {}
        override fun onIceGatheringChange(state: PeerConnection.IceGatheringState) {}
        override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>) {}
        override fun onAddStream(stream: MediaStream) {}
        override fun onRemoveStream(stream: MediaStream) {}
        override fun onRenegotiationNeeded() {}
    }

    private inner class Sdp(private val onSet: () -> Unit = {}, private val onMade: (SessionDescription) -> Unit = {}) : SdpObserver {
        override fun onCreateSuccess(description: SessionDescription) = onMade(description)
        override fun onSetSuccess() = onSet()
        override fun onCreateFailure(error: String) { main.post { retry(1000) } }
        override fun onSetFailure(error: String) { main.post { retry(1000) } }
    }
}
