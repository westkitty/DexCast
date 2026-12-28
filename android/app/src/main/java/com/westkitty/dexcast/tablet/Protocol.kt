package com.westkitty.dexcast.tablet

import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer

/**
 * DexCast tablet-mirror protocol v1. Must match tablet/host/Sources/DexMirrorProtocol
 * (see tablet/PROTOCOL.md). All integers are big-endian.
 */
object Wire {
    const val MAGIC = 0x444D
    const val VERSION = 1
    const val HEADER_SIZE = 32
    const val FLAG_KEYFRAME = 1
    const val FLAG_PARITY = 2
    const val FLAG_PARAMETER_SETS = 4
    const val DEFAULT_CONTROL_PORT = 47100
    const val SERVICE_TYPE = "_dexmirror._tcp."
}

data class PacketHeader(
    val flags: Int,
    val stream: Int,
    val fecGroup: Int,
    val fragSize: Int,
    val index: Int,
    val dataCount: Int,
    val frameSeq: Long,
    val frameLen: Int,
    val captureUs: Long,
    val encodeUs: Long,
) {
    val keyframe get() = flags and Wire.FLAG_KEYFRAME != 0
    val parity get() = flags and Wire.FLAG_PARITY != 0
    val parameterSets get() = flags and Wire.FLAG_PARAMETER_SETS != 0

    fun encode(): ByteArray {
        val b = ByteBuffer.allocate(Wire.HEADER_SIZE)
        b.putShort(Wire.MAGIC.toShort()); b.put(Wire.VERSION.toByte()); b.put(flags.toByte())
        b.put(stream.toByte()); b.put(fecGroup.toByte()); b.putShort(fragSize.toShort())
        b.putShort(index.toShort()); b.putShort(dataCount.toShort()); b.putInt(frameSeq.toInt())
        b.putInt(frameLen); b.putLong(captureUs); b.putInt(encodeUs.toInt())
        return b.array()
    }

    companion object {
        /** Returns null for anything that isn't a v1 DexCast packet. */
        fun decode(p: ByteArray, len: Int = p.size): PacketHeader? {
            if (len < Wire.HEADER_SIZE) return null
            val b = ByteBuffer.wrap(p, 0, len)
            if (b.short.toInt() and 0xFFFF != Wire.MAGIC) return null
            if (b.get().toInt() and 0xFF != Wire.VERSION) return null
            return PacketHeader(
                flags = b.get().toInt() and 0xFF,
                stream = b.get().toInt() and 0xFF,
                fecGroup = b.get().toInt() and 0xFF,
                fragSize = b.short.toInt() and 0xFFFF,
                index = b.short.toInt() and 0xFFFF,
                dataCount = b.short.toInt() and 0xFFFF,
                frameSeq = b.int.toLong() and 0xFFFFFFFFL,
                frameLen = b.int,
                captureUs = b.long,
                encodeUs = b.int.toLong() and 0xFFFFFFFFL,
            )
        }
    }
}

object ClientHello {
    private val PREFIX = "DMC1".toByteArray(Charsets.US_ASCII)
    const val SIZE = 12
    fun encode(token: Long): ByteArray = ByteBuffer.allocate(SIZE).put(PREFIX).putLong(token).array()
}

/** Serial-number comparison for wrapping 32-bit frame counters. */
fun seqNewer(a: Long, b: Long): Boolean = a != b && ((a - b) and 0xFFFFFFFFL) < 0x80000000L

/**
 * Rebuilds frames from datagrams and repairs one lost fragment per XOR parity group.
 * Mirrors the Swift Reassembler: newest complete frame wins; after any loss, P-frames
 * are withheld until a keyframe arrives (and the caller asks the host for one).
 */
class Reassembler(val stream: Int) {
    class Frame(
        val stream: Int, val frameSeq: Long, val keyframe: Boolean, val hasParameterSets: Boolean,
        val captureUs: Long, val encodeUs: Long, val data: ByteArray, val recoveredFragments: Int,
    )

    sealed class Event {
        class Delivered(val frame: Frame) : Event()
        data class NeedKeyframe(val stream: Int) : Event()
    }

    private class Pending(val h: PacketHeader) {
        val fragments = arrayOfNulls<ByteArray>(h.dataCount)
        val parity = HashMap<Int, ByteArray>()
        var received = 0
        var recovered = 0
    }

    private val pending = HashMap<Long, Pending>()
    private var lastDelivered: Long? = null
    private var waitingForKeyframe = true
    var framesLost = 0; private set
    var fragmentsRecovered = 0; private set

    @Synchronized fun reset() { pending.clear(); lastDelivered = null; waitingForKeyframe = true }

    /** Network thread; synchronized because the UI thread may reset() during a screen switch. */
    @Synchronized fun push(packet: ByteArray, len: Int = packet.size): List<Event> {
        val h = PacketHeader.decode(packet, len) ?: return emptyList()
        if (h.stream != stream || h.dataCount == 0) return emptyList()
        lastDelivered?.let { if (!seqNewer(h.frameSeq, it)) return emptyList() }
        val p = pending.getOrPut(h.frameSeq) {
            Pending(h).also {
                if (pending.size >= MAX_PENDING) {
                    var oldest: Long? = null
                    for (k in pending.keys) if (oldest == null || seqNewer(oldest, k)) oldest = k
                    oldest?.let { o -> pending.remove(o) }
                }
            }
        }
        val payload = packet.copyOfRange(Wire.HEADER_SIZE, len)
        if (h.parity) {
            p.parity[h.index] = payload
        } else {
            if (h.index >= p.fragments.size || p.fragments[h.index] != null) return emptyList()
            p.fragments[h.index] = payload
            p.received++
        }
        repair(p)
        return if (p.received == p.fragments.size) complete(p) else emptyList()
    }

    private fun expectedLength(h: PacketHeader, i: Int): Int =
        if (i < h.dataCount - 1) h.fragSize else h.frameLen - (h.dataCount - 1) * h.fragSize

    private fun repair(p: Pending) {
        val k = p.h.fecGroup
        if (k == 0) return
        for ((g, par) in p.parity) {
            val lo = g * k
            val hi = minOf(lo + k, p.fragments.size)
            if (lo >= hi) continue
            var missing = -1
            var count = 0
            for (j in lo until hi) if (p.fragments[j] == null) { missing = j; count++ }
            if (count != 1) continue
            val acc = par.copyOf()
            for (j in lo until hi) if (j != missing) {
                val f = p.fragments[j]!!
                for (x in 0 until minOf(acc.size, f.size)) acc[x] = (acc[x].toInt() xor f[x].toInt()).toByte()
            }
            val len = expectedLength(p.h, missing)
            if (len < 0 || len > acc.size) continue
            p.fragments[missing] = acc.copyOf(len)
            p.received++
            p.recovered++
        }
    }

    private fun complete(p: Pending): List<Event> {
        val h = p.h
        val older = pending.keys.filter { it != h.frameSeq && !seqNewer(it, h.frameSeq) }
        var lost = older.size
        lastDelivered?.let { last ->
            val gap = ((h.frameSeq - last) and 0xFFFFFFFFL)
            if (gap > 1) lost = maxOf(lost, (gap - 1).toInt())
        }
        older.forEach { pending.remove(it) }
        pending.remove(h.frameSeq)
        lastDelivered = h.frameSeq
        fragmentsRecovered += p.recovered
        if (lost > 0) {
            framesLost += lost
            if (!h.keyframe) waitingForKeyframe = true
        }
        if (waitingForKeyframe && !h.keyframe) return listOf(Event.NeedKeyframe(stream))
        waitingForKeyframe = false
        val out = ByteArrayOutputStream(h.frameLen)
        for (f in p.fragments) out.write(f!!)
        return listOf(Event.Delivered(Frame(h.stream, h.frameSeq, h.keyframe, h.parameterSets,
            h.captureUs, h.encodeUs, out.toByteArray(), p.recovered)))
    }

    companion object { const val MAX_PENDING = 8 }
}

/** Incremental de-framer for length-prefixed TCP streams (4-byte control, 2-byte USB video). */
class StreamDeframer(private val lengthBytes: Int, private val maxMessage: Int = 1 shl 20) {
    private var buf = ByteArray(64 * 1024)
    private var size = 0

    fun push(chunk: ByteArray, len: Int = chunk.size): List<ByteArray> {
        if (size + len > buf.size) buf = buf.copyOf(maxOf(buf.size * 2, size + len))
        System.arraycopy(chunk, 0, buf, size, len)
        size += len
        val out = ArrayList<ByteArray>()
        var pos = 0
        while (size - pos >= lengthBytes) {
            var l = 0
            for (i in 0 until lengthBytes) l = (l shl 8) or (buf[pos + i].toInt() and 0xFF)
            require(l <= maxMessage) { "message too large: $l" }
            if (size - pos - lengthBytes < l) break
            out.add(buf.copyOfRange(pos + lengthBytes, pos + lengthBytes + l))
            pos += lengthBytes + l
        }
        if (pos > 0) { System.arraycopy(buf, pos, buf, 0, size - pos); size -= pos }
        return out
    }
}

data class DisplayInfo(val stream: Int, val name: String, val width: Int, val height: Int, val builtin: Boolean,
                       /** v8.11: place in the Mac's arrangement (global points); null from older hosts. */
                       val frameX: Double? = null, val frameY: Double? = null, val frameW: Double? = null, val frameH: Double? = null)

data class Welcome(
    val session: Long, val udpPort: Int, val tcpVideoPort: Int, val codec: String, val fps: Int,
    val displays: List<DisplayInfo>,
    val trust: String? = null,
)

/** Control messages: 4-byte big-endian length + JSON object with a "type" key. */
enum class CameraPreset(val wire: String, val width: Int, val height: Int, val fps: Int) {
    HD30("720p30", 1280, 720, 30),
    FULL_HD30("1080p30", 1920, 1080, 30),
    FULL_HD60("1080p60", 1920, 1080, 60);

    companion object {
        fun parse(wire: String?) = entries.firstOrNull { it.wire == wire }
    }
}

data class CameraSettings(
    val lens: String? = null,
    val aeAfLock: Boolean? = null,
    val torch: Boolean? = null,
    val preset: CameraPreset? = null,
    /** State only: clockwise degrees that turn the camera's picture upright for how the device is held. */
    val rotation: Int? = null,
)

object CameraControl {
    const val FEATURE = "camera-control"
    const val COMMAND = "cameraControl"
    const val STATE = "cameraState"
    const val CAPABILITIES = "cameraCapabilities"

    fun settings(type: String, settings: CameraSettings) = JSONObject().put("type", type)
        .put(type, JSONObject().put("lens", settings.lens).put("aeAfLock", settings.aeAfLock)
            .put("torch", settings.torch).put("preset", settings.preset?.wire).put("rotation", settings.rotation))

    fun parse(message: JSONObject, type: String = COMMAND): CameraSettings? {
        if (message.optString("type") != type) return null
        val body = message.optJSONObject(type) ?: return CameraSettings()
        return CameraSettings(
            lens = CameraPlan.parseFacing(body.optString("lens")),
            aeAfLock = body.opt("aeAfLock") as? Boolean,
            torch = body.opt("torch") as? Boolean,
            preset = CameraPreset.parse(body.optString("preset")),
            rotation = body.opt("rotation") as? Int,
        )
    }

    fun capabilities(lenses: List<String>, lock: Boolean, torch: Boolean, presets: List<CameraPreset>): JSONObject =
        JSONObject().put("type", CAPABILITIES).put(CAPABILITIES,
            JSONObject().put("lenses", org.json.JSONArray(lenses)).put("aeAfLock", lock)
                .put("torch", torch).put("presets", org.json.JSONArray(presets.map { it.wire })))
}

data class MixerSlot(val index: Int, val name: String, val hidden: Boolean)
data class MixerState(
    val layout: String?,
    val program: Int?,
    val slots: List<MixerSlot>,
    val zoomOutput: Boolean?,
    val preview: Boolean,
    /** Confidence release: Privacy on the Mac (null = an older mixer that doesn't report it). */
    val privacy: Boolean? = null,
    /** What the Mac says the call is actually getting (e.g. "Sending fresh frames…"); null = not reported. */
    val output: String? = null,
    /** M06: saved scenes the deck can recall (pinned first), the one on air, recording, and the last confirmed command. */
    val scenes: List<MixerSceneRef> = emptyList(),
    val liveScene: String? = null,
    val recording: Boolean? = null,
    val ack: String? = null,
)

data class MixerSceneRef(val id: String, val name: String)

data class MixerCommand(val action: String, val layout: String? = null, val slot: Int? = null, val enabled: Boolean? = null,
                        val scene: String? = null, val name: String? = null, val id: String? = null)

object MixerControl {
    const val FEATURE = "mixer-controls"
    private const val STATE = "mixerState"
    private const val COMMAND = "mixerCommand"
    val layouts = linkedMapOf(
        "single" to "Single", "side-by-side" to "Side by side", "stacked" to "Stacked",
        "pip" to "Picture-in-picture", "2x2" to "2 × 2 grid", "3x3" to "3 × 3 grid",
        "big-strip" to "Big + strip", "sidebar" to "Main + sidebar",
        "spotlight" to "Spotlight", "diagonal" to "Diagonal",
    )
    val mainLayouts = setOf("single", "pip", "big-strip", "sidebar", "spotlight")

    fun command(value: MixerCommand): JSONObject = JSONObject().put("type", COMMAND).put(COMMAND,
        JSONObject().put("action", value.action).put("layout", value.layout).put("slot", value.slot).put("enabled", value.enabled)
            .put("scene", value.scene).put("name", value.name).put("id", value.id))

    fun parseCommand(o: JSONObject): MixerCommand? {
        if (o.optString("type") != COMMAND) return null
        val body = o.optJSONObject(COMMAND) ?: return null
        val action = body.optString("action")
        val parsed = when (action) {
            "setLayout" -> body.optString("layout").takeIf { it in layouts }?.let { MixerCommand(action, layout = it) }
            "makeMain", "toggleHide" -> (body.opt("slot") as? Int)?.takeIf { it in 0..8 }?.let { MixerCommand(action, slot = it) }
            "setZoomOutput", "setPrivacy" -> (body.opt("enabled") as? Boolean)?.let { MixerCommand(action, enabled = it) }
            "recallScene" -> body.optString("scene").takeIf { it.isNotBlank() && it.length <= 64 }?.let { MixerCommand(action, scene = it) }
            "addMarker" -> body.optString("name").takeIf { it.length <= 80 }?.let { MixerCommand(action, name = it.ifBlank { null }) }
            else -> null
        }
        return parsed?.copy(id = body.optString("id").takeIf { it.isNotBlank() && it.length <= 64 })
    }

    fun isState(o: JSONObject) = o.optString("type") == STATE

    fun parseState(o: JSONObject): MixerState? {
        if (!isState(o)) return null
        val body = o.optJSONObject(STATE) ?: return null
        if (!body.optBoolean("available")) return null
        val slots = body.optJSONArray("slots")
        val feeds = (0 until minOf(slots?.length() ?: 0, 9)).mapNotNull { i ->
            val feed = slots?.optJSONObject(i) ?: return@mapNotNull null
            val index = (feed.opt("index") as? Int)?.takeIf { it in 0..8 } ?: return@mapNotNull null
            MixerSlot(index, feed.optString("name").take(120), feed.optBoolean("hidden"))
        }.distinctBy { it.index }
        val sceneArray = body.optJSONArray("scenes")
        val scenes = (0 until minOf(sceneArray?.length() ?: 0, 12)).mapNotNull { i ->
            val s = sceneArray?.optJSONObject(i) ?: return@mapNotNull null
            val id = s.optString("id").takeIf { it.isNotBlank() && it.length <= 64 } ?: return@mapNotNull null
            MixerSceneRef(id, s.optString("name").ifBlank { "Scene ${i + 1}" }.take(120))
        }.distinctBy { it.id }
        return MixerState(body.optString("layout").takeIf { it in layouts }, body.opt("program") as? Int,
            feeds, body.opt("zoomOutput") as? Boolean, body.optBoolean("preview"),
            body.opt("privacy") as? Boolean, body.optString("output").takeIf { it.isNotBlank() }?.take(160),
            scenes, body.optString("liveScene").takeIf { it.isNotBlank() }, body.opt("recording") as? Boolean,
            body.optString("ack").takeIf { it.isNotBlank() }?.take(64))
    }
}

object Control {
    /** v4: set from the app's "Play Mac audio" switch. */
    @Volatile var macAudio = true

    fun hello(pairCode: String, name: String, maxWidth: Int, maxHeight: Int, maxFps: Int, usb: Boolean): JSONObject =
        JSONObject().put("type", "hello").put("hello", JSONObject()
            .put("proto", 1).put("pairCode", pairCode).put("name", name)
            .put("maxWidth", maxWidth).put("maxHeight", maxHeight).put("maxFps", maxFps)
            .put("transport", if (usb) "tcp" else "udp")
            // v4: ask the Mac for its audio (UDP only; old hosts ignore this key).
            .put("audio", !usb && macAudio))

    fun select(both: Boolean, stream: Int): JSONObject =
        JSONObject().put("type", "select").put("mode", if (both) "both" else "single").put("stream", stream)

    fun keyframe(stream: Int): JSONObject = JSONObject().put("type", "keyframe").put("stream", stream)
    fun ping(clientUs: Long): JSONObject = JSONObject().put("type", "ping").put("t", clientUs)

    fun frame(o: JSONObject): ByteArray {
        val body = o.toString().toByteArray(Charsets.UTF_8)
        return ByteBuffer.allocate(4 + body.size).putInt(body.size).put(body).array()
    }

    /** `{"type":"state","mode":"single"|"both","stream":n}` -> (both, stream). */
    fun parseState(o: JSONObject): Pair<Boolean, Int> = (o.optString("mode") == "both") to o.optInt("stream", 0)

    fun parseWelcome(o: JSONObject): Welcome {
        val w = o.getJSONObject("welcome")
        val ds: JSONArray = w.getJSONArray("displays")
        val displays = (0 until ds.length()).map {
            val d = ds.getJSONObject(it)
            fun opt(k: String): Double? = if (d.has(k) && !d.isNull(k)) d.getDouble(k) else null
            DisplayInfo(d.getInt("stream"), d.getString("name"), d.getInt("width"), d.getInt("height"), d.getBoolean("builtin"),
                opt("frameX"), opt("frameY"), opt("frameW"), opt("frameH"))
        }
        // The token is an unsigned 64-bit decimal string.
        val token = java.lang.Long.parseUnsignedLong(w.getString("session"))
        val trust = w.optString("trust", "").takeIf { it.isNotEmpty() }
        return Welcome(token, w.getInt("udpPort"), w.getInt("tcpVideoPort"), w.getString("codec"), w.getInt("fps"), displays, trust)
    }
}

/**
 * Host/tablet clock offset from ping/pong (NTP-style midpoint). Keeps the sample
 * with the smallest round trip in a sliding window, which is the least skewed one.
 */
class ClockSync(private val window: Int = 16) {
    private data class Sample(val rttUs: Long, val offsetUs: Long)
    private val samples = ArrayDeque<Sample>()

    /** offset = hostClock - clientClock */
    fun add(clientSendUs: Long, hostUs: Long, clientRecvUs: Long) {
        val rtt = clientRecvUs - clientSendUs
        if (rtt < 0) return
        samples.addLast(Sample(rtt, hostUs - (clientSendUs + clientRecvUs) / 2))
        while (samples.size > window) samples.removeFirst()
    }

    val offsetUs: Long? get() = samples.minByOrNull { it.rttUs }?.offsetUs
    val lastRttUs: Long? get() = samples.lastOrNull()?.rttUs
    val bestRttUs: Long? get() = samples.minByOrNull { it.rttUs }?.rttUs
}
