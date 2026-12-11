package com.westkitty.dexcast.tablet

import android.content.Context
import android.os.Handler
import android.os.Looper
import org.json.JSONObject
import java.util.concurrent.CopyOnWriteArraySet

/**
 * v7: the receiving side of Phone and tablet, owned by PeerReceiverService so it outlives the screen.
 * Leaving the viewer only detaches the picture; the connection (and sound) keeps going until the user
 * presses Stop or the sender stops. All state changes happen on the main thread.
 */
object PeerReceiver {
    enum class State { IDLE, NEED_CODE, CONNECTING, VIEWING, LOST }
    data class Source(val id: String, val name: String, val host: String, val port: Int)

    /** Where decoded-to-be frames go while a screen is showing the picture. */
    interface VideoSink {
        fun onFrame(f: Reassembler.Frame)
        /** New picture size or codec (welcome, rotation): rebuild the decoder. */
        fun onFormat(codec: String, width: Int, height: Int)
    }

    private val main = Handler(Looper.getMainLooper())
    private var app: Context? = null
    private val observers = CopyOnWriteArraySet<() -> Unit>()

    @Volatile var state = State.IDLE; private set
    @Volatile var source: Source? = null; private set
    @Volatile var lostReason = ""; private set
    @Volatile var codeNote = ""; private set
    @Volatile var remoteControlOn = false; private set
    @Volatile var features: Set<String> = emptySet(); private set
    @Volatile var codec = "hevc"; private set
    @Volatile var videoW = 0; private set
    @Volatile var videoH = 0; private set
    /** Called (main thread) when an invite arrives so the service can bring the screen up. */
    @Volatile var onIncoming: (() -> Unit)? = null

    private var conn: HostConnection? = null
    @Volatile private var connGen = 0
    @Volatile private var sink: VideoSink? = null
    private val reassembler = Reassembler(0)
    private val reconnect = ReconnectPolicy()
    private var lastKeyframeAsk = 0L
    @Volatile private var framesDelivered = 0
    private var lastLost = 0

    val active get() = state != State.IDLE
    fun has(feature: String) = feature in features

    fun init(context: Context) { if (app == null) app = context.applicationContext }
    fun observe(f: () -> Unit) { observers += f }
    fun unobserve(f: () -> Unit) { observers -= f }
    private fun changed() { main.post { observers.forEach { it() } } }
    private fun set(s: State) { state = s; changed() }

    private val myName get() = android.os.Build.MODEL ?: "Android"
    private fun prefs() = app!!.getSharedPreferences(PeerActivity.PREFS, Context.MODE_PRIVATE)
    fun myId(): String {
        val p = prefs()
        return p.getString("myId", null)?.takeIf { PeerId.isValid(it) } ?: PeerId.generate().also { p.edit().putString("myId", it).apply() }
    }
    private fun tokens() = PeerTokens(prefs().getString("tokens", null))
    private fun saveToken(id: String, t: String) { val b = tokens(); b.put(id, t); prefs().edit().putString("tokens", b.serialize()).apply() }
    private fun dropToken(id: String) { val b = tokens(); b.remove(id); prefs().edit().putString("tokens", b.serialize()).apply() }

    // ------------------------------------------------------------------ invites

    /** Invite-server thread. Accept unless we're already watching a different device. */
    fun onInvite(inv: PeerInvite, fromHost: String): PeerReply {
        val cur = source
        if (conn != null && cur != null && cur.id != inv.id) return PeerReply.busy(myName, "already showing ${cur.name}")
        if (fromHost.isEmpty() || app == null) return PeerReply(false, reason = "no address")
        val paired = tokens().get(inv.id) != null
        main.post {
            // Connect back to the address the invite came from, never to an address it names.
            source = Source(inv.id, inv.name, fromHost, inv.port)
            reconnect.reset()
            codeNote = ""
            if (paired) startViewing(null) else set(State.NEED_CODE)
            onIncoming?.invoke()
        }
        return PeerReply(true, paired, cleanPeerName(myName) ?: "Android")
    }

    // ------------------------------------------------------------------ session

    fun connectWithCode(code: String) = main.post { codeNote = ""; startViewing(code) }
    fun reconnectNow() = main.post { reconnect.reset(); startViewing(null) }

    /** User pressed Stop / Close / Not now: end everything. */
    fun stop() = main.post {
        // v7.2: tell the sender first so it ends capture and its floating bar too (not just "viewer gone").
        val c = conn
        if (c != null) {
            try { c.sendRaw(PeerStop.message()) } catch (_: Exception) {}
            connGen++                      // ignore this connection's callbacks from now on
            conn = null
            main.removeCallbacks(reconnectRun); main.removeCallbacks(statsTick)
            main.postDelayed({ c.close("Closed", ReconnectPolicy.Cause.USER) }, 400)
        } else endConnection()
        source = null; lostReason = ""; codeNote = ""
        set(State.IDLE)
    }

    fun attach(s: VideoSink) {
        sink = s
        if (state == State.VIEWING && videoW > 0) { s.onFormat(codec, videoW, videoH); reassembler.reset(); conn?.requestKeyframe(0) }
    }
    fun detach(s: VideoSink) { if (sink === s) sink = null }
    /** The screen's decoder needs a fresh keyframe (new decoder). */
    fun wantKeyframe() { reassembler.reset(); conn?.requestKeyframe(0) }

    fun send(o: JSONObject) { conn?.sendRaw(o) }
    fun setSound(on: Boolean) { Control.macAudio = on; conn?.sendRaw(Control13.audio(on)) }

    private fun startViewing(code: String?) {
        val s = source ?: return
        val token = tokens().get(s.id)
        if (token == null && code == null) { set(State.NEED_CODE); return }
        endConnection()
        val gen = ++connGen
        reassembler.reset()
        remoteControlOn = false
        val c = HostConnection(s.host, s.port, code ?: "", myName, 4096, 4096, 120, false, Listener(gen, s.id),
            token = token, proto = Proto14.HELLO_PROTO, wake = false, autoQuality = true,
            helloExtras = JSONObject().put(PeerDefaults.HELLO_PEER, true).put(PeerDefaults.HELLO_PEER_ID, myId()),
            who = s.name)
        conn = c
        lostReason = "Connecting to ${s.name}…"
        if (state != State.VIEWING) set(State.CONNECTING) else changed()
        c.start()
    }

    private fun endConnection() {
        connGen++
        conn?.close("Closed", ReconnectPolicy.Cause.USER)
        conn = null
        main.removeCallbacks(reconnectRun)
        main.removeCallbacks(statsTick)
    }

    private val reconnectRun = Runnable { startViewing(null) }

    private class Listener(private val gen: Int, private val peerId: String) : HostConnection.Listener {
        private fun current() = gen == connGen
        override fun onWelcome(w: Welcome) { if (current()) main.post { if (current()) handleWelcome(w) } }
        override fun onState(both: Boolean, stream: Int) {}
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) { if (current()) handlePacket(data, len) }
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) { if (current()) main.post { if (current()) handleClosed(reason, cause) } }
        override fun onTrust(token: String?, mac: String?, mode: String?, f: Set<String>) {
            if (!current()) return
            features = f
            if (token != null) saveToken(peerId, token)
        }
        override fun onControl(o: JSONObject) {
            if (!current()) return
            PeerControl.parse(o)?.let { on -> remoteControlOn = on; changed() }
            if (o.optString("type") == "size") {
                val w = o.optInt("width", 0); val h = o.optInt("height", 0)
                if (w > 0 && h > 0) main.post { if (current() && (w != videoW || h != videoH)) { videoW = w; videoH = h; sink?.onFormat(codec, w, h); changed() } }
            }
        }
    }

    private fun handleWelcome(w: Welcome) {
        reconnect.onConnected()
        val d = w.displays.firstOrNull()
        codec = w.codec
        videoW = d?.width ?: 1080; videoH = d?.height ?: 1920
        lostReason = ""
        set(State.VIEWING)
        sink?.onFormat(codec, videoW, videoH)
        main.removeCallbacks(statsTick); main.post(statsTick)
    }

    /** Package-private for the screen: the session survives; only the picture is gone without a sink. */
    private fun handleClosed(reason: String, cause: ReconnectPolicy.Cause) {
        conn = null
        main.removeCallbacks(statsTick)
        val s = source
        if (cause == ReconnectPolicy.Cause.USER) return
        if (cause == ReconnectPolicy.Cause.REJECTED && s != null) {
            when {
                reason.equals("unknown device", ignoreCase = true) -> { dropToken(s.id); codeNote = "Pair with ${s.name} again. Enter the code shown on that device." }
                reason.startsWith("wrong pairing code") -> codeNote = "That code didn't match. Look at ${s.name} and try again."
                reason.startsWith("too many") -> codeNote = "Too many wrong codes. Wait 30 seconds, then try again."
                else -> { lostReason = "${s.name} said: $reason"; set(State.LOST); return }
            }
            set(State.NEED_CODE); return
        }
        val delay = reconnect.nextDelayMs(cause)
        if (delay != null && s != null && tokens().get(s.id) != null) {
            lostReason = "$reason. Trying again…"
            changed()
            main.postDelayed(reconnectRun, delay)
            return
        }
        lostReason = reason
        endConnection()
        set(State.LOST)
    }

    /** Network thread. */
    private fun handlePacket(data: ByteArray, len: Int) {
        if (len < Wire.HEADER_SIZE || (data[4].toInt() and 0xFF) != 0) return
        for (ev in reassembler.push(data, len)) when (ev) {
            is Reassembler.Event.Delivered -> { framesDelivered++; sink?.onFrame(ev.frame) }
            is Reassembler.Event.NeedKeyframe -> {
                val now = System.nanoTime()
                if (sink != null && now - lastKeyframeAsk > 150_000_000L) { lastKeyframeAsk = now; conn?.requestKeyframe(0) }
            }
        }
    }

    /** Feeds the sender's auto quality with what actually arrives here. */
    private val statsTick = object : Runnable {
        override fun run() {
            val c = conn ?: return
            val frames = framesDelivered; framesDelivered = 0
            val lost = reassembler.framesLost
            val newLost = (lost - lastLost).coerceAtLeast(0); lastLost = lost
            val lossPct = if (frames + newLost > 0) 100.0 * newLost / (frames + newLost) else 0.0
            c.sendIf("stats", Control13.stats(frames * 2.0, c.clock.lastRttUs?.let { it / 2000.0 }, lossPct))
            main.postDelayed(this, 500)
        }
    }
}
