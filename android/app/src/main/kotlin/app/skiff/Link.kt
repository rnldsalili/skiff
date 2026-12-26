package app.skiff

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.view.Surface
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
import java.security.PrivateKey
import java.util.UUID

/** Main thread only, except sending, which any thread may do. */
class Link(
    context: Context, private val fleet: Fleet, val mac: String, private val key: PrivateKey,
    private var take: Boolean, // only right after the tap may this push out another device, never when trying again
    surface: Surface, private val listener: Listener,
    private val greeting: String = "ready",
) {
    interface Listener {
        fun onStatus(status: Status)
        fun onMessage(message: JSONObject)
        fun onTerminal(bytes: ByteArray) {}
        /** Which terminal the following output belongs to. */
        fun onTerminalShown(message: JSONObject) {}
        /** Comes on WebRTC's own thread. */
        fun onSound(message: ByteArray) {}
        fun onFiles(message: JSONObject) {}
        fun onStats(text: String, isLate: Boolean) {}
        fun onLimited() {}
        fun onEnd(why: String)
    }

    enum class Status { Connecting, MacOffline, Connected }

    private val main = Handler(Looper.getMainLooper())
    private val timers = Any()
    private val factory: PeerConnectionFactory
    private var peer: PeerConnection? = null
    private var id = ""
    private var servers = emptyList<PeerConnection.IceServer>()
    private var early: MutableList<IceCandidate>? = null // candidates that arrive before the offer is in place
    private val sending = Any() // a channel that is thrown away in the middle of a send crashes the app
    private var channels = emptyMap<String, DataChannel>() // only with [sending] held
    private var closed = false
    private var isOpen = false
    private var isLimited = false
    private var roundTrip = 0L
    @Volatile private var lastPong = 0L
    private var lastBytes = 0L
    private var lastBytesAt = 0L
    /** Asks less often whether the Mac is still there, to save power. */
    var isAway = false
        set(value) { field = value; if (isOpen) { stopTimers(); lastPong = System.nanoTime(); measure() } }
    private var hurryUntil = 0L

    init {
        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(context.applicationContext).createInitializationOptions(),
        )
        context.resources.displayMetrics.let { Decoder.prepare(it.widthPixels.toFloat(), it.heightPixels.toFloat()) }
        factory = PeerConnectionFactory.builder()
            .setFieldTrials("WebRTC-ForcePlayoutDelay/min_ms:0,max_ms:0/") // show frames on arrival
            .setVideoDecoderFactory(Decoder.Factory(surface) { main.post { if (!closed) retry(0) } })
            .createPeerConnectionFactory()
        fleet.link = this
        listener.onStatus(Status.Connecting)
        look()
    }

    fun close() {
        closed = true
        if (fleet.link === this) fleet.link = null
        main.removeCallbacksAndMessages(null)
        drop()
        factory.dispose()
    }

    fun send(channel: String, message: JSONObject) = send(channel, message.toString().toByteArray(), false)

    fun send(channel: String, bytes: ByteArray, binary: Boolean = true) = synchronized(sending) {
        runCatching { channels[channel]?.send(DataChannel.Buffer(ByteBuffer.wrap(bytes), binary)) }.getOrNull() == true
    }

    /** A channel of this device's own, for a Mac that said it `can`. [onMessage] comes on WebRTC's own thread and must not send from there. */
    fun open(label: String, onMessage: (bytes: ByteArray, isBinary: Boolean) -> Unit, onOpen: () -> Unit) {
        val channel = peer?.createDataChannel(label, DataChannel.Init()) ?: return
        val mine = id
        var isKnown = false
        fun check() { if (id == mine && !isKnown && canSend(label)) { isKnown = true; onOpen() } }
        synchronized(sending) { channels = channels + (label to channel) }
        channel.registerObserver(object : DataChannel.Observer {
            override fun onBufferedAmountChange(previous: Long) {}
            override fun onStateChange() { main.post(::check) }
            override fun onMessage(buffer: DataChannel.Buffer) = onMessage(ByteArray(buffer.data.remaining()).also(buffer.data::get), buffer.binary)
        })
        check()
    }

    fun canSend(channel: String) = synchronized(sending) { runCatching { channels[channel]?.state() == DataChannel.State.OPEN }.getOrDefault(false) }

    fun waiting(channel: String) = synchronized(sending) { runCatching { channels[channel]?.bufferedAmount() }.getOrNull() ?: 0 }

    /** News from the connection waits in the same queue and must get through. */
    private fun stopTimers() = main.removeCallbacksAndMessages(timers)

    private fun drop() {
        synchronized(sending) {
            channels.values.forEach { it.unregisterObserver(); it.dispose() }
            channels = emptyMap()
        }
        peer?.dispose(); peer = null
        id = ""
        isOpen = false
    }

    /** Over a new line, because the old one may be dead without knowing it. */
    private fun retry(after: Long) {
        stopTimers()
        main.postDelayed({
            if (closed) return@postDelayed
            drop()
            listener.onStatus(Status.Connecting)
            fleet.open()
        }, timers, after)
    }

    private fun end(why: String) {
        if (closed) return
        closed = true
        stopTimers()
        drop()
        listener.onEnd(why)
    }

    /** The Mac was just woken, may fall asleep again soon and may still count as online from before. */
    fun hurry() {
        hurryUntil = System.nanoTime() + 120_000_000_000
        if (id.isNotEmpty()) askAgainSoon()
    }

    private fun askAgainSoon() = main.postDelayed({ if (!closed && !isOpen && peer == null) { stopTimers(); drop(); hello() } }, timers, 5_000)

    fun look() {
        if (closed) return
        if (mac !in fleet.trusted) return end("removed")
        if (!fleet.isOnline) return
        if (isOpen) return // the Mac only lost its line to Cloudflare
        if (fleet.find(mac)?.isReady == true) { if (id.isEmpty()) hello() } else gone()
    }

    /** Whatever the Mac was about to answer is lost with the line, so the next list has to start a new call. */
    fun cut() {
        if (closed || isOpen) return
        stopTimers()
        drop()
    }

    fun gone() {
        if (closed || isOpen) return
        stopTimers()
        drop()
        take = false
        listener.onStatus(Status.MacOffline)
    }

    fun relays(servers: List<PeerConnection.IceServer>, isLimited: Boolean) {
        this.servers = servers
        this.isLimited = isLimited
    }

    fun received(signal: JSONObject) {
        if (closed || signal.optString("s") != id) return
        when (signal.optString("k")) {
            "offer" -> answer(signal.getString("sdp"))
            "ice" -> {
                val candidate = IceCandidate(signal.optString("mid"), signal.optInt("line"), signal.getString("sdp"))
                early?.add(candidate) ?: peer?.addIceCandidate(candidate)
            }
            "bye" -> end(signal.optString("why"))
        }
    }

    private fun signal(kind: String, fill: JSONObject.() -> Unit = {}) =
        fleet.signal(mac, key, JSONObject().put("k", kind).put("s", id).apply(fill), isCall = kind == "hello")

    private fun hello() {
        listener.onStatus(Status.Connecting)
        id = UUID.randomUUID().toString()
        early = mutableListOf()
        if (System.nanoTime() < hurryUntil) askAgainSoon()
        if (signal("hello") { put("v", VERSION).put("take", take) }) take = false
        main.postDelayed({ if (!isOpen) { if (isLimited) listener.onLimited(); retry(0) } }, timers, 20_000)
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
        send("control", JSONObject().put("t", greeting))
        lastPong = System.nanoTime()
        listener.onStatus(Status.Connected)
        measure()
    }

    private fun measure() {
        val silent = (System.nanoTime() - lastPong) / 1_000_000_000
        if (silent >= if (isAway) 25 else 8) return retry(0)
        send("control", JSONObject().put("t", "ping").put("at", System.nanoTime() / 1e6))
        if (isAway) { main.postDelayed(::measure, timers, 8_000); return }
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
                if (silent >= 3) return@post listener.onStats("Your Mac hasn't answered for $silent seconds", true)
                val quality = if (roundTrip < 100) "Good" else if (roundTrip < 250) "Slow" else "Very slow"
                val speed = if (kbps >= 1000) "%.1f Mbps".format(kbps / 1000f) else "$kbps kbps"
                listener.onStats("$quality connection · $roundTrip ms · $speed${if ("relay" in ends) " · through Cloudflare" else ""}", false)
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
                    if (label == "sound") return listener.onSound(bytes)
                    main.post { if (id == mine) received(bytes, buffer.binary) }
                }

                private fun received(bytes: ByteArray, isBinary: Boolean) {
                    if (label == "terminal" && isBinary) return listener.onTerminal(bytes)
                    val message = JSONObject(String(bytes))
                    if (label == "terminal") return listener.onTerminalShown(message)
                    if (label == "files") return listener.onFiles(message)
                    when (message.optString("t")) {
                        "pong" -> { lastPong = System.nanoTime(); roundTrip = (lastPong / 1e6 - message.getDouble("at")).toLong() }
                        "bye" -> end(message.optString("s"))
                        else -> listener.onMessage(message)
                    }
                }
            })
            main.post {
                if (id != mine) return@post channel.dispose()
                synchronized(sending) { channels = channels + (label to channel) }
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
