package com.westkitty.dexcast.tablet

import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.sin

/**
 * Protocol 1.4 (DexCast v5). Mirrors tablet/host/Sources/DexMirrorProtocol/V5.swift.
 * New messages are only sent when the Mac's welcome.features lists them: v4 Macs close the
 * connection on unknown message types.
 */
object Proto14 {
    const val HELLO_PROTO = 4
    /** What this app, as the screen *sender* (tablet -> Mac), offers in its welcome. */
    val SHARE_FEATURES = Proto13.FEATURES + listOf("autotune", "record") +
        // v7 (1.5): Android receivers may send multi-finger `touch` and use the keyboard. Macs ignore unknown features.
        listOf(MultiTouch.FEATURE, MultiTouch.TYPING)
    /** What this app, as the *viewer* of the Mac, can use. */
    val VIEWER_FEATURES = Proto13.FEATURES + listOf("input", "pen", "gestures", "wake", "extend", "window", "autotune", "record")
}

/** Builders for the 1.4 control messages (org.json, like the rest of the app). */
object Control14 {
    fun mouse(phase: String, x: Double, y: Double, stream: Int, button: String = "left"): JSONObject =
        JSONObject().put("type", "mouse").put("phase", phase).put("x", x).put("y", y).put("stream", stream).put("button", button)

    fun pen(phase: String, x: Double, y: Double, stream: Int, pressure: Double, tiltX: Double, tiltY: Double,
            rotation: Double, barrel: Boolean): JSONObject =
        JSONObject().put("type", "pen").put("phase", phase).put("x", x).put("y", y).put("stream", stream)
            .put("pressure", pressure).put("tiltX", tiltX).put("tiltY", tiltY).put("rotation", rotation).put("barrel", barrel)

    fun wheel(x: Double, y: Double, stream: Int, dx: Double, dy: Double): JSONObject =
        JSONObject().put("type", "wheel").put("x", x).put("y", y).put("stream", stream).put("dx", dx).put("dy", dy)

    fun zoom(phase: String, scale: Double): JSONObject =
        JSONObject().put("type", "gesture").put("kind", "zoom").put("phase", phase).put("scale", scale)

    fun swipe(dir: String): JSONObject = JSONObject().put("type", "gesture").put("kind", "swipe").put("dir", dir)
    fun wake(): JSONObject = JSONObject().put("type", "wake")
    fun displayMode(extend: Boolean): JSONObject = JSONObject().put("type", "display-mode").put("extend", extend)
    /** `preset` is what a 1.3 peer uses; a 1.4 peer reads `auto` and tunes itself. */
    fun autoQuality(fallback: QualityPreset): JSONObject =
        JSONObject().put("type", "quality").put("preset", fallback.wire).put("auto", true)

    fun isAuto(o: JSONObject) = o.optString("type") == "quality" && o.optBoolean("auto", false)
}

/** Converts Android stylus axes to the -1...1 tilt macOS tablet events use. */
object PenMath {
    /**
     * tiltRad: AXIS_TILT (0 = upright, pi/2 = flat). orientationRad: AXIS_ORIENTATION (0 = pointing up,
     * positive clockwise). Returns (tiltX, tiltY, rotationDegrees 0..360).
     */
    fun tilt(tiltRad: Float, orientationRad: Float): Triple<Double, Double, Double> {
        val t = sin(tiltRad.toDouble().coerceIn(0.0, Math.PI / 2))
        val o = orientationRad.toDouble()
        val tx = (t * sin(o)).coerceIn(-1.0, 1.0)
        val ty = (-t * cos(o)).coerceIn(-1.0, 1.0)
        var deg = Math.toDegrees(o) % 360.0
        if (deg < 0) deg += 360.0
        return Triple(tx, ty, deg)
    }

    fun pressure(p: Float): Double = if (p.isNaN()) 0.0 else p.toDouble().coerceIn(0.0, 1.0)
}

/** Picks a quality level from the viewer's stats. Same rules as AutoTuner in V5.swift. */
class AutoTuner(val ladder: List<Level> = TABLET_LADDER, start: Int = 2) {
    data class Level(val bitrate: Int, val fps: Int, val scale: Double)

    var index = start.coerceIn(0, ladder.size - 1); private set
    private var bad = 0
    private var good = 0
    private var cooldown = 0
    val level get() = ladder[index]

    /** Returns the new level when it changed. */
    fun update(lossPct: Double, latencyMs: Double?): Level? {
        val lat = latencyMs ?: 0.0
        val before = index
        if (cooldown > 0) cooldown--
        val severe = lossPct > 8 || lat > 120
        val isBad = lossPct > 2 || lat > 60
        val isGood = lossPct < 0.5 && lat < 35
        when {
            severe -> { bad = 0; good = 0; if (cooldown == 0) { index = minOf(ladder.size - 1, index + 2); cooldown = 2 } }
            isBad -> { good = 0; bad++; if (bad >= 2 && cooldown == 0) { index = minOf(ladder.size - 1, index + 1); bad = 0; cooldown = 2 } }
            isGood -> { bad = 0; good++; if (good >= 6 && index > 0) { index--; good = 0; cooldown = 1 } }
            else -> { bad = maxOf(0, bad - 1); good = 0 }
        }
        return if (index != before) ladder[index] else null
    }

    companion object {
        /** The tablet's encoder is weaker than the M1's; the bottom step also shrinks the picture. */
        val TABLET_LADDER = listOf(
            Level(30_000_000, 60, 1.0), Level(24_000_000, 60, 1.0), Level(16_000_000, 60, 1.0),
            Level(12_000_000, 60, 1.0), Level(8_000_000, 60, 1.0), Level(5_000_000, 60, 0.67),
        )
    }
}

object WakeOnLan {
    fun parseMac(s: String?): ByteArray? {
        if (s == null) return null
        val parts = s.split(':', '-')
        if (parts.size != 6) return null
        val out = ByteArray(6)
        for ((i, p) in parts.withIndex()) {
            if (p.length != 2) return null
            out[i] = (p.toIntOrNull(16) ?: return null).toByte()
        }
        if (out.all { it.toInt() == 0 }) return null
        return out
    }

    /** 6 x 0xFF then the MAC 16 times. */
    fun magicPacket(mac: ByteArray): ByteArray {
        val p = ByteArray(6 + 16 * 6) { 0xFF.toByte() }
        for (i in 0 until 16) System.arraycopy(mac, 0, p, 6 + i * 6, 6)
        return p
    }
}

/** Annex B helpers for MediaMuxer (it wants the parameter sets as codec-specific data). */
object MuxConfig {
    /** NAL units without their start codes. */
    fun split(data: ByteArray): List<ByteArray> {
        val starts = ArrayList<Pair<Int, Int>>()   // (start code pos, payload pos)
        var i = 0
        while (i + 3 <= data.size) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                if (data[i + 2].toInt() == 1) { starts += i to i + 3; i += 3; continue }
                if (i + 4 <= data.size && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1) { starts += i to i + 4; i += 4; continue }
            }
            i++
        }
        return starts.mapIndexed { k, (_, payload) ->
            val end = if (k + 1 < starts.size) starts[k + 1].first else data.size
            data.copyOfRange(payload, end)
        }.filter { it.isNotEmpty() }
    }

    fun nalType(nal: ByteArray, hevc: Boolean): Int =
        if (nal.isEmpty()) -1 else if (hevc) (nal[0].toInt() shr 1) and 0x3F else nal[0].toInt() and 0x1F

    private val START = byteArrayOf(0, 0, 0, 1)

    /**
     * csd buffers for MediaFormat: HEVC -> one buffer "VPS SPS PPS" (with start codes);
     * H.264 -> csd-0 SPS, csd-1 PPS. Null if the frame lacks them.
     */
    fun codecConfig(frame: ByteArray, hevc: Boolean): List<ByteArray>? {
        val nals = split(frame)
        fun first(t: Int) = nals.firstOrNull { nalType(it, hevc) == t }
        return if (hevc) {
            val vps = first(32) ?: return null; val sps = first(33) ?: return null; val pps = first(34) ?: return null
            listOf(START + vps + START + sps + START + pps)
        } else {
            val sps = first(7) ?: return null; val pps = first(8) ?: return null
            listOf(START + sps, START + pps)
        }
    }

    /** AAC-LC AudioSpecificConfig (2 bytes) for MediaMuxer's csd-0. */
    fun aacConfig(sampleRate: Int, channels: Int): ByteArray {
        val rates = intArrayOf(96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350)
        val idx = rates.indexOf(sampleRate).let { if (it < 0) 3 else it }
        val b0 = (2 shl 3) or (idx shr 1)
        val b1 = ((idx and 1) shl 7) or (channels shl 3)
        return byteArrayOf(b0.toByte(), b1.toByte())
    }
}

/**
 * Turns touches on the tablet's picture of the Mac into Mac input:
 * one finger = left mouse (tap = click, drag = drag, hold = right-click), two fingers = scroll or
 * pinch-to-zoom (tap = right-click), three fingers = swipe (Mission Control / Spaces).
 * Pure logic: the activity feeds it pointers and posts [onTick] for the long press.
 */
class MacTouchMapper(private val slopPx: Float, private val swipeMinPx: Float, private val longPressMs: Long = 550) {
    /** xn/yn are 0..1 of the shown screen; px/py are view pixels (for distance thresholds). */
    data class P(val xn: Double, val yn: Double, val px: Float, val py: Float)

    sealed class Out {
        data class Mouse(val phase: String, val x: Double, val y: Double, val button: String = "left") : Out()
        data class Wheel(val x: Double, val y: Double, val dx: Double, val dy: Double) : Out()
        data class Zoom(val phase: String, val scale: Double) : Out()
        data class Swipe(val dir: String) : Out()
    }

    enum class Action { DOWN, MOVE, UP, CANCEL, POINTER_DOWN, POINTER_UP }
    private enum class State { IDLE, ONE_PENDING, ONE_DRAG, DONE, MULTI }
    private enum class Multi { UNDECIDED, SCROLL, ZOOM, SWIPE }

    private var state = State.IDLE
    private var start: P? = null
    private var startT = 0L
    private var multi = Multi.UNDECIDED
    private var maxPointers = 0
    private var multiStartT = 0L
    private var c0: P? = null
    private var lastC: P? = null
    private var span0 = 0f
    private var swipeStart: P? = null
    private var swipeDone = false
    private var tapC: P? = null

    private fun centroid(ps: List<P>) = P(ps.sumOf { it.xn } / ps.size, ps.sumOf { it.yn } / ps.size,
        ps.map { it.px }.average().toFloat(), ps.map { it.py }.average().toFloat())

    private fun span(ps: List<P>): Float {
        if (ps.size < 2) return 0f
        val c = centroid(ps)
        return ps.map { hypot(it.px - c.px, it.py - c.py) }.average().toFloat()
    }

    /** `ps` = the pointers still down after this event (empty after the last UP). */
    fun onEvent(action: Action, ps: List<P>, t: Long): List<Out> {
        val out = ArrayList<Out>()
        when (action) {
            Action.DOWN -> {
                state = State.ONE_PENDING; start = ps.firstOrNull(); startT = t; maxPointers = 1; multi = Multi.UNDECIDED
            }
            Action.POINTER_DOWN -> {
                if (state == State.ONE_DRAG) start?.let { s -> val cur = lastC ?: s; out += Out.Mouse("up", cur.xn, cur.yn) }
                if (state != State.MULTI) { multiStartT = t; multi = Multi.UNDECIDED; swipeDone = false; tapC = centroid(ps) }
                state = State.MULTI
                maxPointers = maxOf(maxPointers, ps.size)
                rebase(ps)
                if (ps.size >= 3 && multi != Multi.SWIPE) {
                    if (multi == Multi.ZOOM) out += Out.Zoom("end", 1.0)
                    multi = Multi.SWIPE; swipeStart = centroid(ps)
                }
            }
            Action.MOVE -> when (state) {
                State.ONE_PENDING -> {
                    val s = start ?: return out
                    val p = ps.firstOrNull() ?: return out
                    if (hypot(p.px - s.px, p.py - s.py) > slopPx) {
                        out += Out.Mouse("down", s.xn, s.yn); out += Out.Mouse("move", p.xn, p.yn)
                        state = State.ONE_DRAG; lastC = p
                    }
                }
                State.ONE_DRAG -> ps.firstOrNull()?.let { out += Out.Mouse("move", it.xn, it.yn); lastC = it }
                State.MULTI -> if (ps.size >= 2) moveMulti(ps, out)
                else -> {}
            }
            Action.POINTER_UP -> if (state == State.MULTI) {
                if (multi == Multi.SWIPE && !swipeDone) { finishSwipe(out); swipeDone = true }
                if (multi == Multi.ZOOM && ps.size < 2) { out += Out.Zoom("end", 1.0); multi = Multi.SCROLL }
                rebase(ps)
            }
            Action.UP -> {
                when (state) {
                    State.ONE_PENDING -> start?.let { out += Out.Mouse("down", it.xn, it.yn); out += Out.Mouse("up", it.xn, it.yn) }
                    State.ONE_DRAG -> (lastC ?: start)?.let { out += Out.Mouse("up", it.xn, it.yn) }
                    State.MULTI -> {
                        if (multi == Multi.ZOOM) out += Out.Zoom("end", 1.0)
                        if (multi == Multi.SWIPE && !swipeDone) finishSwipe(out)
                        if (multi == Multi.UNDECIDED && maxPointers == 2 && t - multiStartT < 350) tapC?.let {
                            out += Out.Mouse("down", it.xn, it.yn, "right"); out += Out.Mouse("up", it.xn, it.yn, "right")
                        }
                    }
                    else -> {}
                }
                reset()
            }
            Action.CANCEL -> {
                if (state == State.ONE_DRAG) (lastC ?: start)?.let { out += Out.Mouse("cancel", it.xn, it.yn) }
                if (state == State.MULTI && multi == Multi.ZOOM) out += Out.Zoom("end", 1.0)
                reset()
            }
        }
        return out
    }

    /** Call ~longPressMs after DOWN: a still finger becomes a right-click. */
    fun onTick(t: Long): List<Out> {
        if (state != State.ONE_PENDING || t - startT < longPressMs) return emptyList()
        val s = start ?: return emptyList()
        state = State.DONE
        return listOf(Out.Mouse("down", s.xn, s.yn, "right"), Out.Mouse("up", s.xn, s.yn, "right"))
    }

    private fun rebase(ps: List<P>) {
        if (ps.isEmpty()) return
        c0 = centroid(ps); lastC = c0; span0 = span(ps)
        if (multi == Multi.SWIPE && swipeStart == null) swipeStart = c0
    }

    private fun moveMulti(ps: List<P>, out: MutableList<Out>) {
        val c = centroid(ps)
        val s = span(ps)
        val base = c0 ?: c
        when (multi) {
            Multi.UNDECIDED -> {
                val ratio = if (span0 > 0) s / span0 else 1f
                val moved = hypot(c.px - base.px, c.py - base.py)
                if (ps.size == 2 && abs(ratio - 1f) > 0.12f && moved < slopPx * 2) {
                    multi = Multi.ZOOM
                    out += Out.Zoom("begin", 1.0); out += Out.Zoom("change", ratio.toDouble())
                } else if (moved > slopPx) {
                    multi = Multi.SCROLL
                    out += Out.Wheel(c.xn, c.yn, c.xn - base.xn, c.yn - base.yn)
                    lastC = c
                }
            }
            Multi.SCROLL -> {
                val l = lastC ?: c
                if (c.xn != l.xn || c.yn != l.yn) out += Out.Wheel(c.xn, c.yn, c.xn - l.xn, c.yn - l.yn)
                lastC = c
            }
            Multi.ZOOM -> if (span0 > 0) out += Out.Zoom("change", (s / span0).toDouble())
            Multi.SWIPE -> lastC = c
        }
    }

    private fun finishSwipe(out: MutableList<Out>) {
        val s = swipeStart ?: return
        val c = lastC ?: return
        val dx = c.px - s.px; val dy = c.py - s.py
        if (maxOf(abs(dx), abs(dy)) < swipeMinPx) return
        out += Out.Swipe(if (abs(dx) > abs(dy)) (if (dx < 0) "left" else "right") else (if (dy < 0) "up" else "down"))
    }

    private fun reset() {
        state = State.IDLE; start = null; multi = Multi.UNDECIDED; maxPointers = 0
        c0 = null; lastC = null; span0 = 0f; swipeStart = null; swipeDone = false; tapC = null
    }
}
