package com.westkitty.dexcast.tablet

import org.json.JSONObject
import java.io.InputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom

/**
 * DexCast v6 "Phone and tablet" (protocol 1.5, tablet/PROTOCOL.md).
 *
 * Android-to-Android casting reuses the two paths that already exist:
 *  - the sender is the normal "Tablet -> Mac" share server (ShareService/ShareServer, 47110/47112),
 *  - the receiver is the normal viewer connection (HostConnection + Reassembler + VideoDecoder).
 * The only new wire piece is a tiny "invite" so one button on the sender makes the other
 * device show the picture: each device with the Phone-and-tablet screen open listens on 47120
 * and advertises `_dexpeer._tcp`. The sender connects, sends one cast-invite, gets one reply.
 * Plain java.net so everything here runs in JVM unit tests.
 */
object PeerDefaults {
    const val INVITE_PORT = 47120
    const val SERVICE_TYPE = "_dexpeer._tcp."
    const val ATTR_ID = "id"
    const val ATTR_NAME = "name"
    const val MAX_NAME = 64
    const val IO_TIMEOUT_MS = 4000
    /** Hello key the receiver adds so the sender keeps its Mac pairing separate from the peer pairing. */
    const val HELLO_PEER = "peer"
    const val HELLO_PEER_ID = "peerId"
}

/** Stable per-install id (random, not a hardware id): 32 lowercase hex characters. */
object PeerId {
    private val rng = SecureRandom()
    fun generate(): String { val b = ByteArray(16); rng.nextBytes(b); return b.joinToString("") { String.format("%02x", it) } }
    fun isValid(id: String?): Boolean =
        id != null && id.length in 8..64 && id.all { it in '0'..'9' || it in 'a'..'z' || it == '-' }
}

/** Cleans a device name for display: trimmed, printable, at most 64 characters. */
fun cleanPeerName(raw: String?): String? {
    val s = raw?.filter { !it.isISOControl() }?.trim()?.take(PeerDefaults.MAX_NAME) ?: return null
    return s.ifEmpty { null }
}

/** "Please show my screen": sent by the sender once its share server is running. */
data class PeerInvite(val id: String, val name: String, val port: Int) {
    fun encode(): JSONObject = JSONObject().put("type", "cast-invite").put("v", 1)
        .put("id", id).put("name", name).put("port", port)

    companion object {
        /** Null for anything malformed. */
        fun parse(o: JSONObject): PeerInvite? {
            if (o.optString("type") != "cast-invite") return null
            val id = o.optString("id").takeIf { PeerId.isValid(it) } ?: return null
            val name = cleanPeerName(o.optString("name")) ?: return null
            val port = o.optInt("port", -1).takeIf { it in 1..65535 } ?: return null
            return PeerInvite(id, name, port)
        }
    }
}

/** The receiver's answer. paired = it already holds a token for this sender (no code needed). */
data class PeerReply(val accepted: Boolean, val paired: Boolean = false, val name: String = "", val reason: String? = null) {
    fun encode(): JSONObject = JSONObject().put("type", "invite-reply").put("accepted", accepted)
        .put("paired", paired).put("name", name).apply { if (reason != null) put("reason", reason) }

    companion object {
        fun parse(o: JSONObject): PeerReply? {
            if (o.optString("type") != "invite-reply") return null
            return PeerReply(o.optBoolean("accepted", false), o.optBoolean("paired", false),
                cleanPeerName(o.optString("name")) ?: "", o.optString("reason").ifEmpty { null })
        }
        fun busy(name: String, why: String) = PeerReply(false, false, name, why)
    }
}

/** Tokens this device was given by other devices' share servers, keyed by their PeerId. Serialised as JSON. */
class PeerTokens(json: String? = null, private val max: Int = 8) {
    private val map = LinkedHashMap<String, String>()

    init {
        try {
            val o = JSONObject(json ?: "{}")
            for (k in o.keys()) { val t = o.optString(k); if (PeerId.isValid(k) && DeviceToken.isWellFormed(t)) map[k] = t }
        } catch (_: Exception) {}
    }

    @Synchronized fun get(id: String): String? = map[id]
    @Synchronized fun put(id: String, token: String) {
        if (!PeerId.isValid(id) || !DeviceToken.isWellFormed(token)) return
        map.remove(id); map[id] = token                       // newest last
        while (map.size > max) map.remove(map.keys.first())   // drop the oldest pairing
    }
    @Synchronized fun remove(id: String) { map.remove(id) }
    @Synchronized fun size() = map.size
    @Synchronized fun serialize(): String = JSONObject(map as Map<*, *>).toString()
}

/**
 * Turns touches on the receiver's picture into the share protocol's pointer messages
 * (0..1 of the sender's screen, origin top-left). One finger only: a second finger cancels
 * the gesture so a pinch never turns into a stray drag. Moves are thinned to one per [minMoveMs].
 */
class PeerTouchMapper(private val minMoveMs: Long = 8) {
    private var down = false
    private var lastMoveMs = Long.MIN_VALUE / 2

    /** action: "down" | "move" | "up" | "cancel" | "second-down". Returns the message to send, or null. */
    @Synchronized fun map(action: String, x: Float, y: Float, viewW: Int, viewH: Int, nowMs: Long): JSONObject? {
        if (viewW <= 0 || viewH <= 0) return null
        val nx = (x / viewW).toDouble().coerceIn(0.0, 1.0)
        val ny = (y / viewH).toDouble().coerceIn(0.0, 1.0)
        return when (action) {
            "down" -> { down = true; lastMoveMs = nowMs; ShareControl.pointer("down", nx, ny) }
            "move" -> if (!down || nowMs - lastMoveMs < minMoveMs) null else { lastMoveMs = nowMs; ShareControl.pointer("move", nx, ny) }
            "up" -> if (!down) null else { down = false; ShareControl.pointer("up", nx, ny) }
            "cancel", "second-down" -> if (!down) null else { down = false; ShareControl.pointer("cancel", nx, ny) }
            else -> null
        }
    }

    @Synchronized fun reset() { down = false }
}

/** Sender -> receiver status: may the receiver's touches control this device right now? */
object PeerControl {
    fun status(on: Boolean): JSONObject = JSONObject().put("type", "peer-control").put("on", on)
    fun parse(o: JSONObject): Boolean? = if (o.optString("type") == "peer-control") o.optBoolean("on", false) else null
}

/** Receiver side: answers cast-invites on [port]. One short exchange per connection. */
class PeerLinkServer(
    private val onInvite: (PeerInvite, InetAddress) -> PeerReply,
    private val port: Int = PeerDefaults.INVITE_PORT,
    private val isAllowed: (InetAddress) -> Boolean = ::isLanAddress,
    private val bindAddress: InetAddress? = null,
) {
    private var server: ServerSocket? = null
    @Volatile private var running = false
    val boundPort get() = server?.localPort ?: -1

    fun start() {
        server = ServerSocket().apply { reuseAddress = true; bind(InetSocketAddress(bindAddress, port)) }
        running = true
        Thread({ acceptLoop() }, "peer-invite").apply { isDaemon = true; start() }
    }

    fun stop() { running = false; try { server?.close() } catch (_: Exception) {} }

    private fun acceptLoop() {
        while (running) {
            val s = try { server!!.accept() } catch (_: Exception) { break }
            if (!isAllowed(s.inetAddress)) { try { s.close() } catch (_: Exception) {}; continue }
            Thread({ handle(s) }, "peer-invite-conn").apply { isDaemon = true; start() }
        }
    }

    private fun handle(s: Socket) {
        s.use {
            try {
                s.soTimeout = PeerDefaults.IO_TIMEOUT_MS
                val msg = readOne(s.getInputStream()) ?: return
                val invite = PeerInvite.parse(msg)
                val reply = if (invite == null) PeerReply(false, reason = "bad invite") else onInvite(invite, s.inetAddress)
                s.getOutputStream().apply { write(Control.frame(reply.encode())); flush() }
            } catch (_: Exception) {}
        }
    }

    companion object {
        /** Reads one length-prefixed JSON message (max 16 KB). */
        fun readOne(input: InputStream): JSONObject? {
            val d = StreamDeframer(4, 16 * 1024)
            val buf = ByteArray(4096)
            while (true) {
                val n = input.read(buf)
                if (n < 0) return null
                d.push(buf, n).firstOrNull()?.let { return try { JSONObject(String(it, Charsets.UTF_8)) } catch (_: Exception) { null } }
            }
        }
    }
}

/** Sender side: one blocking invite. Call from a worker thread. Throws on network errors. */
object PeerLinkClient {
    fun invite(host: String, port: Int, invite: PeerInvite, timeoutMs: Int = PeerDefaults.IO_TIMEOUT_MS): PeerReply {
        Socket().use { s ->
            s.connect(InetSocketAddress(host, port), timeoutMs)
            s.soTimeout = timeoutMs
            s.getOutputStream().apply { write(Control.frame(invite.encode())); flush() }
            val o = PeerLinkServer.readOne(s.getInputStream()) ?: error("no reply")
            return PeerReply.parse(o) ?: error("bad reply")
        }
    }
}

/** v7.2: receiver -> sender "I pressed Stop": the sender ends the cast (capture, overlay, notification) right away. */
object PeerStop {
    const val TYPE = "cast-stop"
    fun message(): JSONObject = JSONObject().put("type", TYPE)
    fun isStop(o: JSONObject) = o.optString("type") == TYPE
}

/**
 * v7.2: when a cast that was started for a phone/tablet ends by itself. The Mac share keeps waiting after a
 * drop (the Mac can re-attach), but a phone/tablet cast must not leave capture + the floating bar running.
 */
object CastLifecycle {
    /** Viewer gone this long (network blip, reconnect) and still no viewer: stop. */
    const val DROP_GRACE_MS = 20_000L
    /** Started for a phone/tablet but nobody connected at all: stop. */
    const val NO_VIEWER_MS = 180_000L

    sealed class Action {
        object None : Action()
        object CancelPendingStop : Action()
        data class StopAfter(val ms: Long) : Action()
        object StopNow : Action()
    }

    /** A viewer joined or left. [forPeer]: this share was started from the Phone-and-tablet screen. */
    fun onViewerChanged(forPeer: Boolean, viewerName: String?, viewerIsPeer: Boolean): Action = when {
        viewerName != null -> Action.CancelPendingStop
        forPeer -> Action.StopAfter(DROP_GRACE_MS)
        else -> Action.None
    }

    fun onStarted(forPeer: Boolean): Action = if (forPeer) Action.StopAfter(NO_VIEWER_MS) else Action.None
    fun onCastStop(viewerIsPeer: Boolean): Action = if (viewerIsPeer) Action.StopNow else Action.None
}

/** v7.2: prefer an IPv4 LAN address (Android 14+ mDNS can list IPv6 link-local first). */
fun preferredLanAddress(addresses: List<InetAddress>): InetAddress? =
    addresses.firstOrNull { it is java.net.Inet4Address && isLanAddress(it) }
        ?: addresses.firstOrNull { it is java.net.Inet4Address }
        ?: addresses.firstOrNull { isLanAddress(it) }
        ?: addresses.firstOrNull()
