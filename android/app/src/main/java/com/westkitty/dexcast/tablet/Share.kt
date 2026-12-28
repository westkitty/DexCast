package com.westkitty.dexcast.tablet

import org.json.JSONArray
import org.json.JSONObject
import java.net.Inet6Address
import java.net.InetAddress
import java.security.MessageDigest
import java.security.SecureRandom

/**
 * "Tablet -> Mac" (protocol 1.1, tablet/PROTOCOL.md): this tablet runs the server, sends its
 * screen as video using the same packets/FEC as v1, and receives touch and text input.
 */
object ShareDefaults {
    const val CONTROL_PORT = 47110
    const val UDP_PORT = 47112
    const val SERVICE_TYPE = "_dexshare._tcp."
    const val SILENCE_TIMEOUT_MS = 6000
}

/** Splits an Annex B frame into UDP packets with XOR parity. Mirrors the Swift Fragmenter. */
class Fragmenter(val fragSize: Int = 1200, val fecGroup: Int = 8) {
    fun packets(frame: ByteArray, stream: Int, frameSeq: Long, keyframe: Boolean, parameterSets: Boolean,
                captureUs: Long, encodeUs: Long): List<ByteArray> {
        val dataCount = maxOf(1, (frame.size + fragSize - 1) / fragSize)
        require(dataCount <= 0xFFFF) { "frame too large" }
        var flags = 0
        if (keyframe) flags = flags or Wire.FLAG_KEYFRAME
        if (parameterSets) flags = flags or Wire.FLAG_PARAMETER_SETS
        fun hdr(f: Int, index: Int) = PacketHeader(f, stream, fecGroup, fragSize, index, dataCount,
            frameSeq and 0xFFFFFFFFL, frame.size, captureUs, encodeUs and 0xFFFFFFFFL).encode()
        val out = ArrayList<ByteArray>(dataCount + dataCount / maxOf(fecGroup, 1) + 1)
        var parity = ByteArray(fragSize)
        for (i in 0 until dataCount) {
            val s = i * fragSize
            val e = minOf(s + fragSize, frame.size)
            val h = hdr(flags, i)
            val pkt = ByteArray(Wire.HEADER_SIZE + (e - s))
            System.arraycopy(h, 0, pkt, 0, Wire.HEADER_SIZE)
            System.arraycopy(frame, s, pkt, Wire.HEADER_SIZE, e - s)
            out += pkt
            if (fecGroup > 0) {
                for (j in 0 until e - s) parity[j] = (parity[j].toInt() xor frame[s + j].toInt()).toByte()
                if (i % fecGroup == fecGroup - 1 || i == dataCount - 1) {
                    out += hdr(flags or Wire.FLAG_PARITY, i / fecGroup) + parity
                    parity = ByteArray(fragSize)
                }
            }
        }
        return out
    }
}

/** Input the Mac sends. Coordinates are 0..1 of this screen, origin top-left. */
sealed class InputEvent {
    data class Pointer(val action: String, val x: Float, val y: Float) : InputEvent()
    data class Scroll(val x: Float, val y: Float, val dx: Float, val dy: Float) : InputEvent()
    data class Text(val text: String) : InputEvent()
    data class Key(val key: String) : InputEvent()
    /** v7 (1.5, Android viewers only): several fingers at once, 0..1 coordinates keyed by pointer id. */
    data class Touch(val phase: String, val pointers: Map<Int, Pair<Float, Float>>) : InputEvent()
}

object ShareControl {
    val POINTER_ACTIONS = setOf("down", "move", "up", "cancel")
    val KEYS = setOf("backspace", "enter", "back", "home", "recents",
        // 1.3
        "delete", "tab", "left", "right", "up", "down", "lineStart", "lineEnd",
        "shiftLeft", "shiftRight", "selectAll", "copy", "cut", "paste", "notifications", "quickSettings", "lock", "screenshot")
    const val MAX_TEXT = 2000
    /** Welcome feature: a keyframe request also redraws a still screen. */
    const val STILL_REFRESH = "still-refresh"

    fun welcome(session: Long, udpPort: Int, codec: String, fps: Int, name: String, width: Int, height: Int, trust: String? = null,
                features: List<String>? = null): JSONObject {
        val inner = JSONObject()
            .put("session", java.lang.Long.toUnsignedString(session)).put("udpPort", udpPort)
            .put("tcpVideoPort", 0).put("codec", codec).put("fps", fps)
            .put("displays", JSONArray().put(JSONObject().put("stream", 0).put("name", name)
                .put("width", width).put("height", height).put("builtin", true)))
        if (!trust.isNullOrEmpty()) inner.put("trust", trust)
        if (features != null) inner.put("features", JSONArray(features))
        return JSONObject().put("type", "welcome").put("welcome", inner)
    }

    fun revoke(): JSONObject = JSONObject().put("type", "revoke")
    fun hello(pairCode: String? = null, deviceToken: String? = null, name: String, maxWidth: Int = 2560, maxHeight: Int = 1600, maxFps: Int = 120): JSONObject {
        val h = JSONObject().put("proto", 2).put("name", name)
            .put("maxWidth", maxWidth).put("maxHeight", maxHeight).put("maxFps", maxFps).put("transport", "udp")
        if (!pairCode.isNullOrEmpty()) h.put("pairCode", pairCode)
        if (!deviceToken.isNullOrEmpty()) h.put("deviceToken", deviceToken)
        return JSONObject().put("type", "hello").put("hello", h)
    }

    fun reject(reason: String): JSONObject = JSONObject().put("type", "reject").put("reason", reason)
    /** v8.3: reason sent to a viewer that another viewer replaced (Mac: ShareReplaced). */
    const val REPLACED_PREFIX = "replaced:"
    fun replacedReason(by: String) = REPLACED_PREFIX + by
    fun pong(t: Long, hostUs: Long): JSONObject = JSONObject().put("type", "pong").put("t", t).put("host", hostUs)

    // Builders for the Mac side's messages (used by tests and the loopback client).
    fun pointer(action: String, x: Double, y: Double): JSONObject =
        JSONObject().put("type", "pointer").put("action", action).put("x", x).put("y", y)
    fun scroll(x: Double, y: Double, dx: Double, dy: Double): JSONObject =
        JSONObject().put("type", "scroll").put("x", x).put("y", y).put("dx", dx).put("dy", dy)
    fun text(t: String): JSONObject = JSONObject().put("type", "text").put("text", t)
    fun key(k: String): JSONObject = JSONObject().put("type", "key").put("key", k)

    private fun unit(o: JSONObject, k: String): Float? {
        if (!o.has(k)) return null
        val v = o.optDouble(k, Double.NaN)
        if (v.isNaN() || v.isInfinite()) return null
        return v.coerceIn(0.0, 1.0).toFloat()
    }

    private fun delta(o: JSONObject, k: String): Float {
        val v = o.optDouble(k, 0.0)
        return if (v.isNaN() || v.isInfinite()) 0f else v.coerceIn(-1.0, 1.0).toFloat()
    }

    /** Returns null for anything malformed or out of the allowed set. */
    fun parseInput(o: JSONObject): InputEvent? = when (o.optString("type")) {
        "pointer" -> {
            val a = o.optString("action")
            val x = unit(o, "x"); val y = unit(o, "y")
            if (a in POINTER_ACTIONS && x != null && y != null) InputEvent.Pointer(a, x, y) else null
        }
        "scroll" -> {
            val x = unit(o, "x"); val y = unit(o, "y")
            if (x != null && y != null) InputEvent.Scroll(x, y, delta(o, "dx"), delta(o, "dy")) else null
        }
        "text" -> o.optString("text", "").takeIf { it.isNotEmpty() && o.has("text") }?.let { InputEvent.Text(it.take(MAX_TEXT)) }
        "key" -> o.optString("key").takeIf { it in KEYS }?.let { InputEvent.Key(it) }
        "touch" -> MultiTouch.parse(o)
        else -> null
    }
}

/** Six-digit pairing with a 30 s lockout after 5 wrong codes (same rules as the Mac host). */
class PairingGate(val code: String = randomCode(), private val maxFailures: Int = 5, private val lockoutMs: Long = 30_000) {
    enum class Result { ACCEPTED, REJECTED, LOCKED_OUT }
    private var failures = 0
    private var lockedUntil = 0L

    @Synchronized fun check(attempt: String, nowMs: Long): Result {
        if (nowMs < lockedUntil) return Result.LOCKED_OUT
        if (MessageDigest.isEqual(attempt.toByteArray(), code.toByteArray())) { failures = 0; return Result.ACCEPTED }
        failures++
        if (failures >= maxFailures) { failures = 0; lockedUntil = nowMs + lockoutMs }
        return Result.REJECTED
    }

    companion object {
        private val rng = SecureRandom()
        fun randomCode(): String = String.format("%06d", rng.nextInt(1_000_000))
    }
}

/** LAN-only rule: loopback, RFC 1918, link-local and IPv6 unique-local peers. */
fun isLanAddress(a: InetAddress): Boolean {
    if (a.isLoopbackAddress || a.isSiteLocalAddress || a.isLinkLocalAddress) return true
    return a is Inet6Address && (a.address[0].toInt() and 0xFE) == 0xFC
}

/** Largest even size not above max that keeps the aspect ratio (4:2:0 needs even sizes). */
fun fitEven(width: Int, height: Int, maxWidth: Int, maxHeight: Int): Pair<Int, Int> {
    if (width <= 0 || height <= 0) return 2 to 2
    val scale = minOf(1.0, maxWidth.toDouble() / width, maxHeight.toDouble() / height)
    val w = (width * scale).toInt() and 1.inv()
    val h = (height * scale).toInt() and 1.inv()
    return maxOf(w, 2) to maxOf(h, 2)
}

/** True if an Annex B buffer starts with VPS/SPS (HEVC) or SPS (H.264). */
fun startsWithParameterSets(data: ByteArray, hevc: Boolean): Boolean {
    var i = 0
    while (i + 3 < data.size && i < 8) {
        if (data[i].toInt() == 0 && data[i + 1].toInt() == 0 && data[i + 2].toInt() == 1) {
            val b = data[i + 3].toInt() and 0xFF
            return if (hevc) ((b shr 1) and 0x3F) in 32..34 else (b and 0x1F) == 7 || (b and 0x1F) == 8
        }
        i++
    }
    return false
}


/** Protocol 1.2 long-lived device token: 32 random bytes as lowercase hex. */
object DeviceToken {
    const val HEX_COUNT = 64
    private val rng = SecureRandom()
    fun generate(): String {
        val b = ByteArray(32); rng.nextBytes(b)
        return b.joinToString("") { String.format("%02x", it) }
    }
    fun isWellFormed(t: String?): Boolean =
        t != null && t.length == HEX_COUNT && t.all { it in '0'..'9' || it in 'a'..'f' }
    fun equals(a: String?, b: String?): Boolean =
        isWellFormed(a) && isWellFormed(b) && MessageDigest.isEqual(a!!.toByteArray(), b!!.toByteArray())
}

/** In-memory trusted-device state. Persistence is handled by TrustStore. */
class DeviceTrust(initial: String? = null) {
    sealed class Result {
        data class Accepted(val token: String, val issuedNew: Boolean) : Result()
        object Rejected : Result()
        object LockedOut : Result()
        object UnknownDevice : Result()
    }

    companion object {
        /** v8.3: how many paired viewers (e.g. a Mac's View window and its Webcam Mixer, a second Mac) are remembered. */
        const val MAX_TOKENS = 4
        /** Stored as one string ("t1,t2,…") so the existing encrypted TrustStore and old installs keep working. */
        fun decode(s: String?): List<String> = s?.split(',')?.map { it.trim() }?.filter { DeviceToken.isWellFormed(it) }?.distinct() ?: emptyList()
        fun encode(tokens: List<String>): String = tokens.joinToString(",")
    }

    private var tokens: List<String> = decode(initial).takeLast(MAX_TOKENS)

    /** Newest token (what older code called "the" token); null when nothing is paired. */
    val token: String? get() = synchronized(this) { tokens.lastOrNull() }
    /** Everything to persist after a change. */
    val stored: String? get() = synchronized(this) { if (tokens.isEmpty()) null else encode(tokens) }

    @Synchronized fun accept(deviceToken: String?, pairCode: String?, gate: PairingGate, nowMs: Long): Result {
        if (!deviceToken.isNullOrEmpty()) {
            tokens.firstOrNull { DeviceToken.equals(deviceToken, it) }?.let { return Result.Accepted(it, issuedNew = false) }
            if (pairCode.isNullOrEmpty()) return Result.UnknownDevice
        }
        return when (gate.check(pairCode ?: "", nowMs)) {
            PairingGate.Result.ACCEPTED -> {
                // A new pairing ADDS a viewer; it no longer logs out the one paired before it.
                val t = DeviceToken.generate()
                tokens = (tokens + t).takeLast(MAX_TOKENS)
                Result.Accepted(t, issuedNew = true)
            }
            PairingGate.Result.REJECTED -> Result.Rejected
            PairingGate.Result.LOCKED_OUT -> Result.LockedOut
        }
    }

    /** Loads saved viewers into an empty list; never replaces ones already here. */
    @Synchronized fun restore(saved: String?) { if (tokens.isEmpty()) tokens = decode(saved).takeLast(MAX_TOKENS) }

    @Synchronized fun forget() { tokens = emptyList() }
    /** v8.3: forget one viewer (the one that sent "revoke"); the others stay paired. Null forgets everyone. */
    @Synchronized fun forget(token: String?) {
        tokens = if (token == null) emptyList() else tokens.filterNot { DeviceToken.equals(token, it) }
    }
}
