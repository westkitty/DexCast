package com.westkitty.dexcast.tablet

import org.json.JSONArray
import org.json.JSONObject

/**
 * DexCast v7 (protocol 1.5 additions): full touch control and typing from an Android receiver.
 * Pure logic so it runs in JVM unit tests; InputService and PeerActivity do the Android parts.
 *
 * Wire: `{"type":"touch","phase":"down"|"move"|"up"|"cancel","pointers":[{"id":0,"x":0.5,"y":0.25},...]}`
 * Coordinates are 0..1 of the sender's screen. A pointer missing from a later frame has lifted.
 * Only sent when the sender's welcome lists feature `multitouch`. One finger keeps using 1.1 `pointer`.
 * Typing reuses 1.1 `text` and `key` (backspace, enter), advertised as feature `typing`.
 */
object MultiTouch {
    const val FEATURE = "multitouch"
    const val TYPING = "typing"
    const val MAX_POINTERS = 10
    val PHASES = setOf("down", "move", "up", "cancel")

    fun message(phase: String, pointers: Map<Int, Pair<Double, Double>>): JSONObject {
        val a = JSONArray()
        pointers.entries.sortedBy { it.key }.forEach { (id, p) -> a.put(JSONObject().put("id", id).put("x", p.first).put("y", p.second)) }
        return JSONObject().put("type", "touch").put("phase", phase).put("pointers", a)
    }

    /** Null for anything malformed. Coordinates are clamped to 0..1; at most 10 pointers; ids unique 0..31. */
    fun parse(o: JSONObject): InputEvent.Touch? {
        if (o.optString("type") != "touch") return null
        val phase = o.optString("phase").takeIf { it in PHASES } ?: return null
        val a = o.optJSONArray("pointers") ?: return null
        if (a.length() > MAX_POINTERS) return null
        val out = LinkedHashMap<Int, Pair<Float, Float>>()
        for (i in 0 until a.length()) {
            val p = a.optJSONObject(i) ?: return null
            val id = p.optInt("id", -1).takeIf { it in 0..31 } ?: return null
            val x = p.optDouble("x", Double.NaN); val y = p.optDouble("y", Double.NaN)
            if (x.isNaN() || y.isNaN() || x.isInfinite() || y.isInfinite()) return null
            if (out.containsKey(id)) return null
            out[id] = x.coerceIn(0.0, 1.0).toFloat() to y.coerceIn(0.0, 1.0).toFloat()
        }
        if (out.isEmpty() && phase != "cancel") return null
        return InputEvent.Touch(phase, out)
    }
}

/**
 * Receiver side: turns the picture's MotionEvents into messages. One finger = 1.1 `pointer`
 * (unchanged, proven with the Mac). When a second finger lands and the sender supports `multitouch`,
 * the one-finger gesture is cancelled and the whole gesture continues as `touch` frames until every
 * finger is up. Without `multitouch` a second finger just cancels (v6 behaviour).
 */
class PeerGestureMapper(private val minMoveMs: Long = 8) {
    private val single = PeerTouchMapper(minMoveMs)
    private var multi = false
    private var lastMultiMs = Long.MIN_VALUE / 2

    /**
     * action: "down" | "move" | "up" | "cancel" | "pointer-down" | "pointer-up".
     * pointers: every finger currently on the glass (view pixels), including the one that is lifting
     * for "pointer-up"/"up"; liftId names it. Returns the messages to send (may be empty).
     */
    @Synchronized fun map(action: String, pointers: Map<Int, Pair<Float, Float>>, liftId: Int?, viewW: Int, viewH: Int,
                          nowMs: Long, multiTouch: Boolean): List<JSONObject> {
        if (viewW <= 0 || viewH <= 0 || pointers.isEmpty()) return emptyList()
        fun norm(m: Map<Int, Pair<Float, Float>>) = m.entries.take(MultiTouch.MAX_POINTERS).associate { (id, p) ->
            id to ((p.first / viewW).toDouble().coerceIn(0.0, 1.0) to (p.second / viewH).toDouble().coerceIn(0.0, 1.0))
        }
        if (!multi) {
            if (action == "pointer-down" && multiTouch) {
                val out = ArrayList<JSONObject>()
                val first = pointers.entries.first()
                single.map("cancel", first.value.first, first.value.second, viewW, viewH, nowMs)?.let { out += it }
                multi = true; lastMultiMs = nowMs
                out += MultiTouch.message("down", norm(pointers))
                return out
            }
            val first = pointers.entries.first().value
            val a = when (action) { "pointer-down" -> "second-down"; "pointer-up" -> return emptyList(); else -> action }
            return listOfNotNull(single.map(a, first.first, first.second, viewW, viewH, nowMs))
        }
        return when (action) {
            "move" -> if (nowMs - lastMultiMs < minMoveMs) emptyList() else { lastMultiMs = nowMs; listOf(MultiTouch.message("move", norm(pointers))) }
            "pointer-down" -> { lastMultiMs = nowMs; listOf(MultiTouch.message("move", norm(pointers))) }
            "pointer-up" -> { lastMultiMs = nowMs; listOf(MultiTouch.message("move", norm(pointers.filterKeys { it != liftId }))) }
            "up" -> { multi = false; listOf(MultiTouch.message("up", norm(pointers))) }
            "cancel" -> { multi = false; listOf(MultiTouch.message("cancel", emptyMap())) }
            else -> emptyList()
        }
    }

    @Synchronized fun reset() { multi = false; single.reset() }
}

/**
 * Sender side: plans live multi-stroke gestures for AccessibilityService.dispatchGesture.
 * Each segment holds one stroke per finger; a finger that was already down continues its previous
 * stroke (continueStroke), a new finger starts a fresh stroke, a lifted finger's stroke ends.
 * Only one segment is in flight; the next is built when it completes. Everything is also recorded
 * so the whole gesture can be replayed at once if the system cancels the live chain.
 */
class MultiTouchPlanner(private val minSegmentMs: Long = 8, private val maxSegmentMs: Long = 100, private val maxStrokes: Int = 10) {
    data class StrokePlan(val id: Int, val points: List<Pair<Float, Float>>, val durationMs: Long, val continues: Boolean, val willContinue: Boolean)
    data class Segment(val strokes: List<StrokePlan>)
    data class ReplayStroke(val id: Int, val points: List<Pair<Float, Float>>, val startMs: Long, val durationMs: Long)

    private class Finger {
        var lastSent: Pair<Float, Float>? = null
        val pending = ArrayList<Pair<Float, Float>>()
        var lifted = false
        val history = ArrayList<Pair<Long, Pair<Float, Float>>>()
    }

    private val fingers = LinkedHashMap<Int, Finger>()
    private val replay = ArrayList<ReplayStroke>()
    private var inFlight = false
    private var stopped = false
    private var lastSegmentMs = 0L
    private var nowMs = 0L
    private var gestureStartMs = -1L
    var active = false; private set

    /** One received frame (pixels). ended = phase "up": every finger lifts after this frame. */
    @Synchronized fun frame(pointers: Map<Int, Pair<Float, Float>>, now: Long, ended: Boolean): Segment? {
        nowMs = now
        if (!active) { active = true; gestureStartMs = now; lastSegmentMs = now; replay.clear() }
        for ((id, p) in pointers) {
            var f = fingers[id]
            if (f == null) {
                if (fingers.count { !it.value.lifted } >= maxStrokes) continue   // GestureDescription stroke limit
                f = Finger(); fingers[id] = f
            }
            if (f.lifted) continue   // same id reused before its last segment went out; picked up next frame
            if (f.pending.lastOrNull() != p) f.pending += p
            f.history += now to p
        }
        for ((id, f) in fingers) if (!f.lifted && (ended || id !in pointers)) f.lifted = true
        fingers.entries.removeAll { it.value.lifted && it.value.history.isEmpty() }
        return nextLocked()
    }

    /** The in-flight segment finished; returns the next one if anything is waiting. */
    @Synchronized fun completed(): Segment? { inFlight = false; return nextLocked() }

    /** The system cancelled the chain: stop live output; [takeReplay] gives the whole gesture at the end. */
    @Synchronized fun cancelled() { stopped = true }   // no more live segments until reset

    /** Strokes for a one-shot replay of everything recorded so far, timed from the gesture start. Clears state. */
    @Synchronized fun takeReplay(): List<ReplayStroke> {
        for ((id, f) in fingers) addReplay(id, f)
        val out = ArrayList(replay)
        reset()
        return out.take(maxStrokes)
    }

    @Synchronized fun reset() { fingers.clear(); replay.clear(); inFlight = false; stopped = false; active = false; gestureStartMs = -1 }

    /** True when every finger has lifted and its last segment was planned. */
    @Synchronized fun finished(): Boolean = active && fingers.isEmpty()

    private fun addReplay(id: Int, f: Finger) {
        if (f.history.isEmpty()) return
        val start = (f.history.first().first - gestureStartMs).coerceIn(0, 59_000)
        val dur = (f.history.last().first - f.history.first().first).coerceIn(1, 59_000 - start)
        replay += ReplayStroke(id, f.history.map { it.second }, start, dur)
    }

    private fun nextLocked(): Segment? {
        if (inFlight || stopped) return null
        val needs = fingers.values.any { it.pending.isNotEmpty() || it.lifted }
        if (!needs) return null
        val dur = (nowMs - lastSegmentMs).coerceIn(minSegmentMs, maxSegmentMs)
        val strokes = ArrayList<StrokePlan>()
        val done = ArrayList<Int>()
        for ((id, f) in fingers) {
            val last = f.lastSent
            if (last == null) {
                if (f.pending.isEmpty()) { if (f.lifted) done += id; continue }
                strokes += StrokePlan(id, ArrayList(f.pending), dur, continues = false, willContinue = !f.lifted)
            } else {
                // A stroke that was marked willContinue must be continued in the very next segment.
                strokes += StrokePlan(id, listOf(last) + f.pending, dur, continues = true, willContinue = !f.lifted)
            }
            f.lastSent = (f.pending.lastOrNull() ?: last)
            f.pending.clear()
            if (f.lifted) done += id
        }
        for (id in done) fingers.remove(id)?.let { addReplay(id, it) }
        if (strokes.isEmpty()) return null
        lastSegmentMs = nowMs
        inFlight = true
        return Segment(strokes)
    }
}

/**
 * Receiver keyboard: turns what the soft keyboard does into `text` / `key` messages.
 * Handles keyboards that "compose" a word (Samsung, Gboard) by sending only the difference.
 */
class TypingTranslator {
    private var composing = ""

    fun setComposing(text: String): List<JSONObject> { val out = diff(composing, text); composing = text; return out }
    fun commit(text: String): List<JSONObject> { val out = diff(composing, text); composing = ""; return out }
    fun finishComposing() { composing = "" }
    fun deleteBefore(n: Int): List<JSONObject> {
        if (n <= 0) return emptyList()
        // Deleting inside the word being composed: keep our copy in step.
        if (composing.isNotEmpty()) composing = composing.dropLast(minOf(n, composing.length))
        return List(minOf(n, 64)) { ShareControl.key("backspace") }
    }
    fun enter(): List<JSONObject> { composing = ""; return listOf(ShareControl.key("enter")) }
    fun reset() { composing = "" }

    private fun diff(old: String, new: String): List<JSONObject> {
        var common = 0
        while (common < old.length && common < new.length && old[common] == new[common]) common++
        val out = ArrayList<JSONObject>()
        repeat(minOf(old.length - common, 64)) { out += ShareControl.key("backspace") }
        val add = new.substring(common)
        if (add.isNotEmpty()) add.chunked(ShareControl.MAX_TEXT).forEach { out += ShareControl.text(it) }
        return out
    }
}
