package com.westkitty.dexcast.tablet

import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.MessageDigest

/**
 * Protocol 1.3 (DexCast v4): audio packets, quality presets, status light, file transfer,
 * extra keys and live-drag pacing. Mirrors tablet/host/Sources/DexMirrorProtocol/Extras.swift.
 */
object Proto13 {
    const val HELLO_PROTO = 3
    val FEATURES = listOf("audio", "clipboard", "files", "quality", "rotation", "keys2", "livedrag", "stats")
}

data class AudioPacket(
    val format: Int = FORMAT_PCM16, val channels: Int = 2, val sampleRate: Int = 48000,
    val seq: Long, val captureUs: Long, val payload: ByteArray,
) {
    fun encode(): ByteArray {
        val b = ByteBuffer.allocate(HEADER_SIZE + payload.size)
        b.putShort(MAGIC.toShort()); b.put(VERSION.toByte()); b.put(format.toByte()); b.put(channels.toByte()); b.put(0)
        b.putShort(sampleRate.toShort()); b.putInt(seq.toInt()); b.putLong(captureUs); b.put(payload)
        return b.array()
    }

    override fun equals(other: Any?) = other is AudioPacket && format == other.format && channels == other.channels &&
        sampleRate == other.sampleRate && seq == other.seq && captureUs == other.captureUs && payload.contentEquals(other.payload)
    override fun hashCode() = (seq * 31 + captureUs).toInt()

    companion object {
        const val MAGIC = 0x4441
        const val VERSION = 1
        const val HEADER_SIZE = 20
        const val FORMAT_PCM16 = 1
        const val FRAME_MS = 5

        fun isAudio(p: ByteArray, len: Int = p.size) = len >= 2 && p[0] == 0x44.toByte() && p[1] == 0x41.toByte()

        fun decode(p: ByteArray, len: Int = p.size): AudioPacket? {
            if (len < HEADER_SIZE || !isAudio(p, len)) return null
            val b = ByteBuffer.wrap(p, 0, len)
            b.short
            if (b.get().toInt() and 0xFF != VERSION) return null
            val format = b.get().toInt() and 0xFF
            val ch = b.get().toInt() and 0xFF
            b.get()
            if (ch !in 1..8) return null
            val rate = b.short.toInt() and 0xFFFF
            val seq = b.int.toLong() and 0xFFFFFFFFL
            val cap = b.long
            return AudioPacket(format, ch, rate, seq, cap, p.copyOfRange(HEADER_SIZE, len))
        }

        fun pcm16FromShorts(s: ShortArray, n: Int = s.size): ByteArray {
            val bb = ByteBuffer.allocate(n * 2).order(ByteOrder.LITTLE_ENDIAN)
            for (i in 0 until n) bb.putShort(s[i])
            return bb.array()
        }
    }
}

/** Drop late/duplicate packets and shed audio that fell too far behind. Mirrors AudioJitterPolicy. */
class AudioJitterPolicy(private val targetMs: Double = 40.0, private val maxMs: Double = 120.0) {
    enum class Action { PLAY, DROP }
    private var lastSeq: Long? = null
    var primed = false; private set

    fun decide(seq: Long, queuedMs: Double): Action {
        lastSeq?.let { l -> if (!seqNewer(seq, l)) return Action.DROP }
        lastSeq = seq
        if (queuedMs > maxMs) { primed = false; return Action.DROP }
        if (!primed && queuedMs + AudioPacket.FRAME_MS >= targetMs) primed = true
        return Action.PLAY
    }
}

enum class QualityPreset(val wire: String, val scale: Double, val fps: Int, val bitrate: Int, val label: String) {
    SHARP("sharp", 1.0, 60, 40_000_000, "Sharper"),
    BALANCED("balanced", 1.0, 60, 20_000_000, "Balanced"),
    FAST("fast", 0.67, 60, 10_000_000, "Faster");

    /** The tablet's own encoder is weaker than the M1's: cap it lower than the Mac host. */
    val tabletBitrate get() = when (this) { SHARP -> 30_000_000; BALANCED -> 16_000_000; FAST -> 8_000_000 }

    fun next(): QualityPreset = values()[(ordinal + 1) % values().size]

    companion object {
        fun parse(s: String?): QualityPreset? = values().firstOrNull { it.wire == s }
        fun fromSlider(v: Double) = when { v < 1.0 / 3 -> SHARP; v < 2.0 / 3 -> BALANCED; else -> FAST }
    }
}

enum class StatusLight(val color: Int) {
    GREEN(0xFF3DDC84.toInt()), YELLOW(0xFFFFC107.toInt()), RED(0xFFFF5252.toInt()), OFF(0xFF777777.toInt());

    companion object {
        fun grade(fps: Double, latencyMs: Double?, lossPct: Double, connected: Boolean = true): StatusLight {
            if (!connected) return OFF
            val lat = latencyMs ?: 0.0
            if (fps < 10 || lat > 150 || lossPct > 10) return RED
            if (fps < 40 || lat > 60 || lossPct > 2) return YELLOW
            return GREEN
        }

        fun summary(fps: Double, latencyMs: Double?, lossPct: Double): String =
            String.format(java.util.Locale.US, "%.0f fps · ", fps) +
                (latencyMs?.let { String.format(java.util.Locale.US, "%.0f ms", it) } ?: "– ms") +
                String.format(java.util.Locale.US, " · %.1f%% loss", lossPct)
    }
}

class LossMeter {
    private var lastLost = 0
    private var delivered = 0
    @Synchronized fun delivered(n: Int = 1) { delivered += n }
    @Synchronized fun take(totalLost: Int): Double {
        val lost = maxOf(0, totalLost - lastLost)
        lastLost = totalLost
        val d = delivered; delivered = 0
        val expected = d + lost
        return if (expected == 0) 0.0 else lost * 100.0 / expected
    }
}

object FileTransfer {
    const val MAX_BYTES = 2L * 1024 * 1024 * 1024
    const val CHUNK_BYTES = 32 * 1024
    const val FOLDER = "DexCast"
    private val BAD = ":*?\"<>|"

    fun sanitizeName(raw: String): String {
        var name = raw.replace('\\', '/').split('/').lastOrNull { it.isNotEmpty() } ?: ""
        name = name.filter { it.code >= 0x20 && it.code != 0x7F && it !in BAD }.trim()
        while (name.startsWith(".")) name = name.substring(1)
        if (name.isEmpty()) name = "file"
        if (name.toByteArray().size > 200) {
            val dot = name.lastIndexOf('.')
            val ext = if (dot > 0) name.substring(dot + 1).take(16) else ""
            val base = (if (dot > 0) name.substring(0, dot) else name).take(150)
            name = if (ext.isEmpty()) base else "$base.$ext"
        }
        return name
    }

    fun uniqueName(name: String, exists: (String) -> Boolean): String {
        if (!exists(name)) return name
        val dot = name.lastIndexOf('.')
        val base = if (dot > 0) name.substring(0, dot) else name
        val ext = if (dot > 0) name.substring(dot + 1) else ""
        for (i in 2..9999) {
            val c = if (ext.isEmpty()) "$base ($i)" else "$base ($i).$ext"
            if (!exists(c)) return c
        }
        return "$base-${java.util.UUID.randomUUID()}" + if (ext.isEmpty()) "" else ".$ext"
    }

    fun isValidId(id: String) = id.isNotEmpty() && id.length <= 64 && id.all { it.isLetterOrDigit() || it == '-' }
    fun isValidSha(s: String) = s.length == 64 && s.all { it in '0'..'9' || it in 'a'..'f' }
    fun hex(b: ByteArray) = b.joinToString("") { String.format("%02x", it) }
    fun sha256Hex(b: ByteArray): String = hex(MessageDigest.getInstance("SHA-256").digest(b))

    fun begin(id: String, name: String, size: Long, sha256: String): JSONObject = JSONObject().put("type", "file-begin")
        .put("id", id).put("name", name).put("size", size).put("sha256", sha256)
    fun chunk(id: String, offset: Long, data: ByteArray, len: Int = data.size): JSONObject = JSONObject().put("type", "file-chunk")
        .put("id", id).put("offset", offset).put("data", java.util.Base64.getEncoder().encodeToString(data.copyOf(len)))
    fun end(id: String): JSONObject = JSONObject().put("type", "file-end").put("id", id)
    fun result(id: String, ok: Boolean, reason: String? = null): JSONObject =
        JSONObject().put("type", "file-result").put("id", id).put("ok", ok).apply { if (reason != null) put("reason", reason) }
}

class FileReceiver(val id: String, rawName: String, val size: Long, sha256: String, limit: Long = FileTransfer.MAX_BYTES) {
    class Failure(val reason: String) : Exception(reason)
    val name = FileTransfer.sanitizeName(rawName)
    val sha256 = sha256.lowercase()
    var received = 0L; private set
    private val md = MessageDigest.getInstance("SHA-256")

    init {
        if (!FileTransfer.isValidId(id)) throw Failure("bad id")
        if (size < 0 || size > limit) throw Failure("too large")
        if (!FileTransfer.isValidSha(this.sha256)) throw Failure("bad checksum format")
    }

    fun chunk(offset: Long, data: ByteArray): ByteArray {
        if (offset != received) throw Failure("out of order")
        if (received + data.size > size) throw Failure("overflow")
        md.update(data)
        received += data.size
        return data
    }

    fun finish() {
        if (received != size) throw Failure("incomplete")
        if (FileTransfer.hex(md.digest()) != sha256) throw Failure("checksum mismatch")
    }
}

/**
 * Live drag (1.3): turns the Mac's down/move/up into chained accessibility strokes
 * (StrokeDescription.continueStroke with willContinue). Only one segment is in flight at a time;
 * moves that arrive meanwhile are merged into the next segment, so a fast mouse never queues up lag.
 */
class LiveStroke(private val segmentMs: Long = 16L, private val maxPoints: Int = 24) {
    data class Segment(val points: List<Pair<Float, Float>>, val durationMs: Long, val willContinue: Boolean, val first: Boolean)

    private val pendingPoints = ArrayList<Pair<Float, Float>>()
    private var last: Pair<Float, Float>? = null
    private var inFlight = false
    private var ended = false
    private var started = false
    var active = false; private set

    @Synchronized fun down(x: Float, y: Float): Segment {
        pendingPoints.clear(); last = x to y; inFlight = true; ended = false; started = true; active = true
        return Segment(listOf(x to y), 1, willContinue = true, first = true)
    }

    @Synchronized fun move(x: Float, y: Float): Segment? {
        if (!active || ended) return null
        val l = pendingPoints.lastOrNull() ?: last
        if (l != null && kotlin.math.hypot(x - l.first, y - l.second) < 1f) return null
        pendingPoints += x to y
        return if (inFlight) null else nextLocked()
    }

    @Synchronized fun up(x: Float, y: Float): Segment? {
        if (!active) return null
        val l = pendingPoints.lastOrNull() ?: last
        if (l == null || kotlin.math.hypot(x - l.first, y - l.second) >= 1f) pendingPoints += x to y
        ended = true
        return if (inFlight) null else nextLocked()
    }

    /** The previous segment finished; returns the next one to dispatch, if any. */
    @Synchronized fun completed(): Segment? { inFlight = false; return nextLocked() }

    /** The system cancelled the chain (another gesture, screen change). */
    @Synchronized fun cancelled() { reset() }

    @Synchronized fun reset() { pendingPoints.clear(); last = null; inFlight = false; ended = false; active = false; started = false }

    private fun nextLocked(): Segment? {
        if (!active || inFlight) return null
        val from = last ?: return null
        if (pendingPoints.isEmpty()) {
            if (!ended) return null
            // Lift the finger where it is.
            active = false; inFlight = true
            return Segment(listOf(from, from), 1, willContinue = false, first = false)
        }
        val pts = ArrayList<Pair<Float, Float>>()
        pts += from
        val take = if (pendingPoints.size > maxPoints) downsample(pendingPoints, maxPoints) else pendingPoints.toList()
        pts.addAll(take)
        last = pendingPoints.last()
        pendingPoints.clear()
        val finish = ended
        if (finish) active = false
        inFlight = true
        return Segment(pts, segmentMs, willContinue = !finish, first = false)
    }

    private fun downsample(p: List<Pair<Float, Float>>, n: Int): List<Pair<Float, Float>> {
        val step = (p.size - 1).toDouble() / (n - 1)
        return (0 until n).map { p[Math.round(it * step).toInt().coerceAtMost(p.size - 1)] }
    }
}

/** Builders and parsers for the 1.3 control messages (org.json, like the rest of the app). */
object Control13 {
    fun quality(p: QualityPreset): JSONObject = JSONObject().put("type", "quality").put("preset", p.wire)
    fun clipboard(text: String): JSONObject = JSONObject().put("type", "clipboard").put("text", text)
    fun size(w: Int, h: Int): JSONObject = JSONObject().put("type", "size").put("width", w).put("height", h)
    fun stats(fps: Double, latencyMs: Double?, lossPct: Double): JSONObject = JSONObject().put("type", "stats").put("fps", fps)
        .put("lossPct", lossPct).apply { if (latencyMs != null) put("latencyMs", latencyMs) }
    fun audio(on: Boolean): JSONObject = JSONObject().put("type", "audio").put("on", on)
    const val MAX_CLIPBOARD = 16_000

    data class Stats(val fps: Double, val latencyMs: Double?, val lossPct: Double)
    fun parseStats(o: JSONObject): Stats = Stats(o.optDouble("fps", 0.0),
        if (o.has("latencyMs")) o.optDouble("latencyMs").takeIf { !it.isNaN() } else null, o.optDouble("lossPct", 0.0))
}
