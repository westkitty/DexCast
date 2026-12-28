package com.westkitty.dexcast.tablet

import org.json.JSONArray
import org.json.JSONObject
import java.io.InputStream
import java.security.MessageDigest

/**
 * DexCast v7, worker B (protocol 1.5, section "B" in tablet/PROTOCOL.md):
 *  3. phone notifications on the tablet (notif-post / notif-remove / notif-reply / notif-dismiss),
 *  4. clipboard and files between the paired Android devices (reuses 1.3 `clipboard` and `file-*`),
 *  5. the phone as a remote (RemoteServer / RemoteClient in Remote.kt, touchpad logic here).
 * Everything in this file is plain JVM so it runs in unit tests.
 */
object ProtoB {
    const val NOTIFY = "notify"
    const val CLIP = "clip-sync"
    const val FILES = "peer-files"
    const val REMOTE = "remote"
    /** What a v7 Android device offers its paired phone/tablet. */
    val PEER_FEATURES = listOf(NOTIFY, CLIP, FILES)
    /** Hello key a v7 receiver adds next to `peer:true` so the sender knows it understands the B messages. */
    const val HELLO_PEER_FEATURES = "peerFeatures"
    val NOTIF_TYPES = setOf("notif-post", "notif-remove", "notif-reply", "notif-dismiss")
    /** Messages the peer bus consumes on an Android <-> Android link (the viewer side; the share server handles files itself). */
    val PEER_BUS_TYPES = NOTIF_TYPES + setOf("clipboard", "file-begin", "file-chunk", "file-end", "file-result")

    /** What a Mac viewer's peer-bus link offers: notifications only when its hello asked for them. */
    fun macLinkFeatures(helloFeatures: Set<String>): Set<String> = if (NOTIFY in helloFeatures) setOf(NOTIFY) else emptySet()
    /** A Mac may only send the answers (reply/dismiss), and only once notifications were negotiated. */
    fun macMayAnswer(linkFeatures: Set<String>, type: String): Boolean =
        NOTIFY in linkFeatures && (type == "notif-reply" || type == "notif-dismiss")

    fun features(a: JSONArray?): Set<String> = a?.let { (0 until it.length()).mapNotNull { i -> it.optString(i).ifEmpty { null } }.toSet() } ?: emptySet()
}

private fun clean(s: String?, max: Int): String =
    (s ?: "").map { if (it == '\n' || it == '\t') ' ' else it }.filter { !it.isISOControl() }.joinToString("").trim().take(max)

/** One notification from the phone, as sent to the tablet. */
data class PhoneNotification(
    val key: String,
    val pkg: String,
    val app: String,
    val title: String,
    val text: String,
    /** PNG, base64 (no line breaks), at most [MAX_ICON_B64] characters. */
    val icon: String? = null,
    val canReply: Boolean = false,
    val whenMs: Long = 0,
) {
    fun encode(): JSONObject = JSONObject().put("type", "notif-post").put("key", key).put("pkg", pkg).put("app", app)
        .put("title", title).put("text", text).put("canReply", canReply).put("when", whenMs)
        .apply { if (icon != null) put("icon", icon) }

    companion object {
        const val MAX_KEY = 256
        const val MAX_APP = 80
        const val MAX_TITLE = 200
        const val MAX_TEXT = 1000
        const val MAX_ICON_B64 = 24_000
        private val PKG = Regex("[A-Za-z0-9_.]{1,200}")

        fun isValidKey(k: String?): Boolean = k != null && k.isNotEmpty() && k.length <= MAX_KEY && k.none { it.isISOControl() }
        fun isValidIcon(s: String?): Boolean = s != null && s.isNotEmpty() && s.length <= MAX_ICON_B64 &&
            s.all { it.isLetterOrDigit() || it == '+' || it == '/' || it == '=' }

        /** Builds one with every field cleaned and capped. Null when there is nothing to show. */
        fun of(key: String, pkg: String, app: String?, title: String?, text: String?, icon: String?, canReply: Boolean, whenMs: Long): PhoneNotification? {
            if (!isValidKey(key) || !PKG.matches(pkg)) return null
            val t = clean(title, MAX_TITLE); val x = clean(text, MAX_TEXT)
            if (t.isEmpty() && x.isEmpty()) return null
            return PhoneNotification(key, pkg, clean(app, MAX_APP).ifEmpty { pkg }, t, x, icon?.takeIf(::isValidIcon), canReply, whenMs)
        }

        fun parse(o: JSONObject): PhoneNotification? {
            if (o.optString("type") != "notif-post") return null
            return of(o.optString("key"), o.optString("pkg"), o.optString("app"), o.optString("title"), o.optString("text"),
                o.optString("icon").ifEmpty { null }, o.optBoolean("canReply", false), o.optLong("when", 0))
        }
    }
}

/** The other notification messages. */
object NotifControl {
    const val MAX_REPLY = 2000
    sealed class Event {
        data class Post(val n: PhoneNotification) : Event()
        data class Remove(val key: String) : Event()
        data class Reply(val key: String, val text: String) : Event()
        data class Dismiss(val key: String) : Event()
    }

    fun remove(key: String): JSONObject = JSONObject().put("type", "notif-remove").put("key", key)
    fun reply(key: String, text: String): JSONObject = JSONObject().put("type", "notif-reply").put("key", key).put("text", text.take(MAX_REPLY))
    fun dismiss(key: String): JSONObject = JSONObject().put("type", "notif-dismiss").put("key", key)

    fun parse(o: JSONObject): Event? {
        val key = o.optString("key")
        return when (o.optString("type")) {
            "notif-post" -> PhoneNotification.parse(o)?.let { Event.Post(it) }
            "notif-remove" -> if (PhoneNotification.isValidKey(key)) Event.Remove(key) else null
            "notif-dismiss" -> if (PhoneNotification.isValidKey(key)) Event.Dismiss(key) else null
            "notif-reply" -> {
                val t = o.optString("text").take(MAX_REPLY)
                if (PhoneNotification.isValidKey(key) && t.isNotBlank()) Event.Reply(key, t) else null
            }
            else -> null
        }
    }
}

/** Apps whose notifications stay on the phone. */
class MuteList(json: String? = null) {
    private val set = LinkedHashSet<String>()
    init { try { val a = JSONArray(json ?: "[]"); for (i in 0 until a.length()) a.optString(i).takeIf { it.isNotEmpty() }?.let { set += it } } catch (_: Exception) {} }
    @Synchronized fun isMuted(pkg: String) = pkg in set
    @Synchronized fun set(pkg: String, muted: Boolean) { if (muted) set += pkg else set -= pkg }
    @Synchronized fun all(): Set<String> = set.toSet()
    @Synchronized fun serialize(): String = JSONArray(set.toList()).toString()
}

/** Apps that posted notifications lately (newest first), so the mute list can show real app names. */
class SeenApps(json: String? = null, private val max: Int = 40) {
    private val map = LinkedHashMap<String, String>()
    init { try { val o = JSONObject(json ?: "{}"); for (k in o.keys()) map[k] = o.optString(k, k) } catch (_: Exception) {} }
    /** True when this app is new to the list (worth saving). */
    @Synchronized fun record(pkg: String, name: String): Boolean {
        val isNew = pkg !in map
        map.remove(pkg); map[pkg] = name
        while (map.size > max) map.remove(map.keys.first())
        return isNew
    }
    @Synchronized fun list(): List<Pair<String, String>> = map.entries.map { it.key to it.value }.reversed()
    @Synchronized fun serialize(): String = JSONObject(map as Map<*, *>).toString()
}

/** Which phone notifications are worth sending to the tablet. */
object NotifFilter {
    fun shouldForward(enabled: Boolean, pkg: String, ownPkg: String, ongoing: Boolean, groupSummary: Boolean,
                      title: String?, text: String?, muted: MuteList): Boolean =
        enabled && pkg != ownPkg && !ongoing && !groupSummary && !muted.isMuted(pkg) &&
            (!title.isNullOrBlank() || !text.isNullOrBlank())
}

/** The tablet's copies of phone notifications: key -> local notification id, oldest dropped past [max]. */
class NotifInbox(private val max: Int = 50, private val firstId: Int = 7000) {
    private val ids = LinkedHashMap<String, Int>()
    private val items = HashMap<String, PhoneNotification>()
    private var next = firstId

    /** Returns (id for this notification, ids to cancel because the inbox is full). */
    @Synchronized fun put(n: PhoneNotification): Pair<Int, List<Int>> {
        val id = ids.remove(n.key) ?: next++.also { if (next > firstId + 100_000) next = firstId }
        ids[n.key] = id; items[n.key] = n
        val dropped = ArrayList<Int>()
        while (ids.size > max) { val k = ids.keys.first(); dropped += ids.remove(k)!!; items.remove(k) }
        return id to dropped
    }
    @Synchronized fun get(key: String): PhoneNotification? = items[key]
    @Synchronized fun idOf(key: String): Int? = ids[key]
    @Synchronized fun remove(key: String): Int? { items.remove(key); return ids.remove(key) }
    @Synchronized fun clear(): List<Int> { val all = ids.values.toList(); ids.clear(); items.clear(); return all }
    @Synchronized fun size() = ids.size
}

/**
 * Clipboard sync without echo: text that just arrived from the other device is not sent back,
 * and the same text is not sent twice unless the user asks ([force]).
 */
/**
 * A deliberate "Send clipboard" (notification button, share sheet, drag and drop). "push": true tells a Mac viewer
 * to take it even when its automatic clipboard sharing is off; phones and tablets ignore the flag.
 */
object ClipPush {
    fun message(text: String): JSONObject = Control13.clipboard(text).put("push", true)
    fun isPush(o: JSONObject): Boolean = o.optString("type") == "clipboard" && o.optBoolean("push", false)
}

class ClipSync(private val max: Int = Control13.MAX_CLIPBOARD) {
    private var lastSent: String? = null
    private var lastReceived: String? = null

    /** Text to send, or null. */
    @Synchronized fun outgoing(text: String?, force: Boolean = false): String? {
        val t = text?.take(max) ?: return null
        if (t.isEmpty()) return null
        if (!force && (t == lastSent || t == lastReceived)) return null
        lastSent = t
        return t
    }

    /** Text to put on this device's clipboard, or null when it's what we already have. */
    @Synchronized fun incoming(text: String?): String? {
        val t = text?.take(max) ?: return null
        if (t.isEmpty() || t == lastReceived) return null
        lastReceived = t; lastSent = t
        return t
    }
}

/** Sends one file with the 1.3 framing through any blocking `send` (false = the link is gone). */
object FileSend {
    /** `open` must give a fresh stream each call (read twice: hash, then send). Returns the transfer id, or null. */
    fun send(name: String, size: Long, open: () -> InputStream, send: (JSONObject) -> Boolean,
             id: String = java.util.UUID.randomUUID().toString()): String? {
        if (size < 0 || size > FileTransfer.MAX_BYTES) return null
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(FileTransfer.CHUNK_BYTES)
        var total = 0L
        open().use { s -> while (true) { val n = s.read(buf); if (n < 0) break; md.update(buf, 0, n); total += n } }
        if (total != size) return null
        if (!send(FileTransfer.begin(id, FileTransfer.sanitizeName(name), size, FileTransfer.hex(md.digest())))) return null
        var off = 0L
        open().use { s ->
            while (true) {
                var n = 0
                while (n < buf.size) { val r = s.read(buf, n, buf.size - n); if (r < 0) break; n += r }
                if (n == 0) break
                if (!send(FileTransfer.chunk(id, off, buf, n))) return null
                off += n
                if (n < buf.size) break
            }
        }
        return if (send(FileTransfer.end(id))) id else null
    }
}

/** Receives 1.3 files on a link that isn't the share server (the Android viewer side). */
class FileInbox(
    private val store: () -> ShareServer.IncomingFiles?,
    private val reply: (JSONObject) -> Unit,
    private val events: Events,
) {
    interface Events {
        fun received(name: String, savedAs: String) {}
        fun failed(name: String, reason: String) {}
        fun result(id: String, ok: Boolean, reason: String?) {}
    }
    private val open = HashMap<String, Pair<FileReceiver, ShareServer.Incoming>>()

    /** True when [o] was a file message. */
    fun handle(o: JSONObject): Boolean {
        val id = o.optString("id")
        when (o.optString("type")) {
            "file-begin" -> {
                val name = o.optString("name", "file")
                val s = store()
                if (s == null) { reply(FileTransfer.result(id, false, "this device doesn't accept files")); return true }
                try {
                    val r = FileReceiver(id, name, o.optLong("size", -1), o.optString("sha256"))
                    val inc = s.open(r.name, r.size)
                    synchronized(open) { open.remove(id)?.second?.abort(); open[id] = r to inc }
                } catch (e: Exception) {
                    reply(FileTransfer.result(id, false, e.message ?: "refused")); events.failed(name, e.message ?: "refused")
                }
            }
            "file-chunk" -> {
                val e = synchronized(open) { open[id] } ?: return true
                try {
                    e.second.write(e.first.chunk(o.optLong("offset", -1), java.util.Base64.getDecoder().decode(o.optString("data"))))
                } catch (x: Exception) {
                    synchronized(open) { open.remove(id) }
                    e.second.abort()
                    reply(FileTransfer.result(id, false, x.message ?: "write failed")); events.failed(e.first.name, x.message ?: "write failed")
                }
            }
            "file-end" -> {
                val e = synchronized(open) { open.remove(id) } ?: return true
                try {
                    e.first.finish()
                    val where = e.second.commit()
                    reply(FileTransfer.result(id, true)); events.received(e.first.name, where)
                } catch (x: Exception) {
                    e.second.abort()
                    reply(FileTransfer.result(id, false, x.message ?: "failed")); events.failed(e.first.name, x.message ?: "failed")
                }
            }
            "file-result" -> events.result(id, o.optBoolean("ok"), o.optString("reason").ifEmpty { null })
            else -> return false
        }
        return true
    }

    /** The link dropped: delete half-written files. */
    fun abortAll() { synchronized(open) { open.values.forEach { try { it.second.abort() } catch (_: Exception) {} }; open.clear() } }
}

/** One live Android <-> Android connection (either end) that the B features ride on. */
interface PeerLink {
    val peerName: String
    val peerFeatures: Set<String>
    /** The Mac viewer (not a phone/tablet): it has no echo-free clipboard sync, so only deliberate sends reach it. */
    val isMac: Boolean get() = false
    /** Someone watching this device's camera. Gives way to a link that shows a screen (see PeerBus). */
    val secondary: Boolean get() = false
    /** Queue or write one control message. False when the link is gone. Call off the main thread. */
    fun send(o: JSONObject): Boolean
    /** Blocking file send (1.3 framing). Call off the main thread. */
    fun sendFile(name: String, size: Long, open: () -> InputStream): Boolean
}

/**
 * Where the B features find the current phone<->tablet link. The share server (sender side) and the
 * viewer connection (receiver side) attach themselves here; the Android glue (PeerExtras) is the handler.
 */
object PeerBus {
    interface Handler {
        fun onAttached(link: PeerLink) {}
        fun onDetached(link: PeerLink) {}
        /** True when the message was consumed. */
        fun onMessage(o: JSONObject, link: PeerLink): Boolean = false
    }

    @Volatile var link: PeerLink? = null; private set
    @Volatile var handler: Handler? = null

    /** A camera viewer's link, waiting while a screen viewer's (or a watched device's) is in use. */
    private var standby: PeerLink? = null

    fun attach(l: PeerLink) {
        synchronized(this) {
            val current = link
            if (l.secondary && current != null && !current.secondary) { standby = l; return }
            if (!l.secondary && current?.secondary == true) standby = current
            link = l
        }
        handler?.onAttached(l)
    }
    fun detach(l: PeerLink) {
        val next = synchronized(this) {
            if (standby === l) standby = null
            if (link !== l) return
            standby.also { link = it; standby = null }
        }
        handler?.onDetached(l)
        if (next != null) handler?.onAttached(next)
    }
    fun incoming(o: JSONObject, from: PeerLink): Boolean = handler?.onMessage(o, from) ?: false
    fun send(o: JSONObject): Boolean = link?.send(o) ?: false
    fun has(feature: String) = link?.peerFeatures?.contains(feature) == true
}

// ------------------------------------------------------------------ phone remote (item 5)

/** Remote input as it arrives at the tablet (or the Mac). */
sealed class RemoteEvent {
    /** Move the pointer by (dx, dy) points (dp on the phone pad, already sped up). */
    data class Pad(val dx: Double, val dy: Double) : RemoteEvent()
    /** button left|right, phase down|up|click. */
    data class Click(val button: String, val phase: String) : RemoteEvent()
    /** Finger travel as a fraction of the pad, natural scrolling. */
    data class Wheel(val dx: Double, val dy: Double) : RemoteEvent()
    data class Text(val text: String) : RemoteEvent()
    data class Key(val key: String) : RemoteEvent()
}

/** Remote messages. The Mac host (protocol 1.5 B in Swift) and the tablet's RemoteServer read the same JSON. */
object RemoteControl {
    const val HELLO_PROTO = 5
    const val PORT = 47121
    const val SERVICE_TYPE = "_dexremote._tcp."
    const val MAX_STEP = 2000.0
    val BUTTONS = setOf("left", "right")
    val PHASES = setOf("down", "up", "click")
    /** Keys the remote keyboard row sends (the tablet ignores the Mac-only ones). */
    val KEYS = ShareControl.KEYS + setOf("escape", "space", "undo")

    fun hello(name: String, peerId: String, pairCode: String?, token: String?): JSONObject {
        val h = JSONObject().put("proto", HELLO_PROTO).put("remote", true).put("name", name).put("peerId", peerId)
            .put("maxWidth", 0).put("maxHeight", 0).put("maxFps", 0).put("transport", "udp")
        if (!pairCode.isNullOrEmpty()) h.put("pairCode", pairCode)
        if (!token.isNullOrEmpty()) h.put("deviceToken", token)
        return JSONObject().put("type", "hello").put("hello", h)
    }

    fun pad(dx: Double, dy: Double): JSONObject = JSONObject().put("type", "pad").put("dx", r2(dx)).put("dy", r2(dy))
    fun click(button: String, phase: String = "click"): JSONObject = JSONObject().put("type", "pad-click").put("button", button).put("phase", phase)
    /** Reuses the 1.4 `wheel` message (x/y are ignored by remotes: it scrolls where the pointer is). */
    fun wheel(dx: Double, dy: Double): JSONObject = JSONObject().put("type", "wheel").put("x", 0.5).put("y", 0.5).put("stream", 0)
        .put("dx", r4(dx)).put("dy", r4(dy))
    fun text(t: String): JSONObject = ShareControl.text(t.take(ShareControl.MAX_TEXT))
    fun key(k: String): JSONObject = ShareControl.key(k)

    private fun r2(v: Double) = Math.round(v * 100) / 100.0
    private fun r4(v: Double) = Math.round(v * 10000) / 10000.0
    private fun step(v: Double) = if (v.isFinite()) v.coerceIn(-MAX_STEP, MAX_STEP) else 0.0

    fun parse(o: JSONObject): RemoteEvent? = when (o.optString("type")) {
        "pad" -> RemoteEvent.Pad(step(o.optDouble("dx", 0.0)), step(o.optDouble("dy", 0.0)))
        "pad-click" -> {
            val b = o.optString("button", "left"); val p = o.optString("phase", "click")
            if (b in BUTTONS && p in PHASES) RemoteEvent.Click(b, p) else null
        }
        "wheel" -> {
            val dx = o.optDouble("dx", 0.0); val dy = o.optDouble("dy", 0.0)
            RemoteEvent.Wheel(if (dx.isFinite()) dx.coerceIn(-1.0, 1.0) else 0.0, if (dy.isFinite()) dy.coerceIn(-1.0, 1.0) else 0.0)
        }
        "text" -> o.optString("text").take(ShareControl.MAX_TEXT).takeIf { it.isNotEmpty() }?.let { RemoteEvent.Text(it) }
        "key" -> o.optString("key").takeIf { it in KEYS }?.let { RemoteEvent.Key(it) }
        else -> null
    }
}

/**
 * The phone's touchpad: one finger moves the pointer, a tap clicks, holding still then lifting is a
 * right-click, a two-finger tap is a right-click, two fingers scroll, and holding then moving drags.
 * Positions are pixels on the pad; [density] converts to dp so the speed is the same on any phone.
 */
class TouchpadMapper(
    private val density: Float,
    private val padHeightPx: Float,
    private val slopDp: Float = 8f,
    private val tapMs: Long = 250,
    private val holdMs: Long = 450,
    private val minGapMs: Long = 8,
) {
    sealed class Out {
        data class Move(val dx: Double, val dy: Double) : Out()
        data class Click(val button: String) : Out()
        data class Button(val button: String, val down: Boolean) : Out()
        data class Scroll(val dx: Double, val dy: Double) : Out()
    }
    enum class Action { DOWN, MOVE, UP, CANCEL, POINTER_DOWN, POINTER_UP }
    private enum class State { IDLE, ONE, TWO, DONE }

    private var state = State.IDLE
    private var downT = 0L
    private var startX = 0f; private var startY = 0f
    private var lastX = 0f; private var lastY = 0f
    private var moved = false
    private var dragging = false
    private var twoT = 0L
    private var lastEmit = Long.MIN_VALUE / 2
    private var accX = 0.0; private var accY = 0.0

    private fun centroid(ps: List<Pair<Float, Float>>) = (ps.map { it.first }.average().toFloat()) to (ps.map { it.second }.average().toFloat())

    /** Pointer speed: slow moves are precise, fast flicks cover the screen. */
    private fun gain(dp: Double): Double = when { dp < 2 -> 1.0; dp < 8 -> 1.6; dp < 20 -> 2.4; else -> 3.2 }

    fun onEvent(action: Action, ps: List<Pair<Float, Float>>, t: Long): List<Out> {
        val out = ArrayList<Out>()
        if (ps.isEmpty() && action != Action.CANCEL && action != Action.UP) return out
        when (action) {
            Action.DOWN -> {
                state = State.ONE; downT = t; moved = false; dragging = false
                val (x, y) = ps[0]; startX = x; startY = y; lastX = x; lastY = y; accX = 0.0; accY = 0.0
            }
            Action.POINTER_DOWN -> {
                if (dragging) { out += Out.Button("left", false); dragging = false }
                if (state == State.ONE) { state = State.TWO; twoT = t; moved = false; val (x, y) = centroid(ps); startX = x; startY = y; lastX = x; lastY = y; accX = 0.0; accY = 0.0 }
                else if (state == State.TWO) state = State.DONE          // three fingers: ignore the rest
            }
            Action.MOVE -> when (state) {
                State.ONE -> {
                    val (x, y) = ps[0]
                    if (!moved && Math.hypot((x - startX).toDouble(), (y - startY).toDouble()) / density > slopDp) {
                        moved = true
                        if (t - downT >= holdMs) { dragging = true; out += Out.Button("left", true) }
                    }
                    if (moved) {
                        val dx = ((x - lastX) / density).toDouble(); val dy = ((y - lastY) / density).toDouble()
                        val g = gain(Math.hypot(dx, dy))
                        accX += dx * g; accY += dy * g
                        if (t - lastEmit >= minGapMs) { out += Out.Move(accX, accY); accX = 0.0; accY = 0.0; lastEmit = t }
                    }
                    lastX = x; lastY = y
                }
                State.TWO -> {
                    val (x, y) = centroid(ps)
                    if (!moved && Math.hypot((x - startX).toDouble(), (y - startY).toDouble()) / density > slopDp) moved = true
                    if (moved && padHeightPx > 0) {
                        accX += (x - lastX) / padHeightPx.toDouble(); accY += (y - lastY) / padHeightPx.toDouble()
                        if (t - lastEmit >= minGapMs) { out += Out.Scroll(accX, accY); accX = 0.0; accY = 0.0; lastEmit = t }
                    }
                    lastX = x; lastY = y
                }
                else -> {}
            }
            Action.POINTER_UP -> {
                if (state == State.TWO) {
                    if (!moved && t - twoT < 300) out += Out.Click("right")
                    else if (accX != 0.0 || accY != 0.0) out += Out.Scroll(accX, accY)
                    state = State.DONE
                }
            }
            Action.UP -> {
                when (state) {
                    State.ONE -> {
                        if (accX != 0.0 || accY != 0.0) out += Out.Move(accX, accY)
                        when {
                            dragging -> out += Out.Button("left", false)
                            !moved && t - downT < tapMs -> out += Out.Click("left")
                            !moved && t - downT >= holdMs -> out += Out.Click("right")
                        }
                    }
                    State.TWO -> if (!moved && t - twoT < 300) out += Out.Click("right")
                    else -> {}
                }
                reset()
            }
            Action.CANCEL -> { if (dragging) out += Out.Button("left", false); reset() }
        }
        return out
    }

    private fun reset() { state = State.IDLE; dragging = false; moved = false; accX = 0.0; accY = 0.0 }

    companion object {
        fun toMessage(o: Out): JSONObject = when (o) {
            is Out.Move -> RemoteControl.pad(o.dx, o.dy)
            is Out.Click -> RemoteControl.click(o.button, "click")
            is Out.Button -> RemoteControl.click(o.button, if (o.down) "down" else "up")
            is Out.Scroll -> RemoteControl.wheel(o.dx, o.dy)
        }
    }
}

/** The tablet's on-screen pointer for the phone remote, in pixels. */
class RemoteCursor(width: Int, height: Int, private val pxPerPoint: Float) {
    var width = width.coerceAtLeast(1); private set
    var height = height.coerceAtLeast(1); private set
    var x = this.width / 2f; private set
    var y = this.height / 2f; private set

    fun move(dx: Double, dy: Double) {
        fun s(v: Double) = if (v.isFinite()) v.coerceIn(-RemoteControl.MAX_STEP, RemoteControl.MAX_STEP) else 0.0
        x = (x + s(dx) * pxPerPoint).toFloat().coerceIn(0f, (width - 1).toFloat())
        y = (y + s(dy) * pxPerPoint).toFloat().coerceIn(0f, (height - 1).toFloat())
    }
    fun resize(w: Int, h: Int) { width = w.coerceAtLeast(1); height = h.coerceAtLeast(1); x = x.coerceIn(0f, (width - 1).toFloat()); y = y.coerceIn(0f, (height - 1).toFloat()) }
    /** 0..1 of the screen, for InputEvent. */
    fun normalized(): Pair<Float, Float> = x / width to y / height
}

/** Live typing from the phone's keyboard field: what changed between two versions of the text. */
object TypingDiff {
    data class Ops(val backspaces: Int, val insert: String)
    fun diff(old: String, new: String): Ops {
        var p = 0
        val max = minOf(old.length, new.length)
        while (p < max && old[p] == new[p]) p++
        return Ops(old.length - p, new.substring(p))
    }
}
