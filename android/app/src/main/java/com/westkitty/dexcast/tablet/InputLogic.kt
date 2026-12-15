package com.westkitty.dexcast.tablet

import kotlin.math.hypot

/** A finished gesture in screen pixels, ready for AccessibilityService.dispatchGesture. */
data class GestureSpec(val points: List<Pair<Float, Float>>, val durationMs: Long)

/**
 * Collects pointer down/move/up from the Mac into one stroke. v1 dispatches the whole stroke
 * when the mouse button is released, keeping the real duration so long-press and slow drags
 * still behave (Android traverses the path at constant speed over that duration).
 */
class StrokeTracker(private val maxPoints: Int = 120) {
    private val points = ArrayList<Pair<Float, Float>>()
    private var startMs = -1L

    val active get() = startMs >= 0

    fun down(x: Float, y: Float, tMs: Long) { points.clear(); points += x to y; startMs = tMs }

    fun move(x: Float, y: Float) {
        if (!active) return
        val last = points.last()
        if (hypot(x - last.first, y - last.second) >= 1f) points += x to y
    }

    fun up(x: Float, y: Float, tMs: Long): GestureSpec? {
        if (!active) return null
        move(x, y)
        val duration = (tMs - startMs).coerceIn(MIN_MS, MAX_MS)
        val spec = GestureSpec(downsample(points), duration)
        cancel()
        return spec
    }

    fun cancel() { points.clear(); startMs = -1 }

    private fun downsample(p: List<Pair<Float, Float>>): List<Pair<Float, Float>> {
        if (p.size <= maxPoints) return p.toList()
        val step = (p.size - 1).toDouble() / (maxPoints - 1)
        return (0 until maxPoints).map { p[Math.round(it * step).toInt().coerceAtMost(p.size - 1)] }
    }

    companion object {
        const val MIN_MS = 1L
        const val MAX_MS = 10_000L
    }
}

object InputLogic {
    const val SCROLL_MS = 120L

    /** Normalized (0..1) to pixels, clamped inside the screen. */
    fun toPixels(x: Float, y: Float, width: Int, height: Int): Pair<Float, Float> =
        (x * width).coerceIn(0f, (width - 1).toFloat()) to (y * height).coerceIn(0f, (height - 1).toFloat())

    /** A scroll becomes a short swipe in the finger direction (dx/dy are screen fractions). */
    fun scrollGesture(x: Float, y: Float, dx: Float, dy: Float, width: Int, height: Int): GestureSpec? {
        val start = toPixels(x, y, width, height)
        val end = toPixels(x + dx, y + dy, width, height)
        if (hypot(end.first - start.first, end.second - start.second) < 4f) return null
        return GestureSpec(listOf(start, end), SCROLL_MS)
    }
}

/** Text edits applied with ACTION_SET_TEXT on the focused field. */
object TextEdit {
    data class Result(val text: String, val cursor: Int)

    private fun range(len: Int, selStart: Int, selEnd: Int): Pair<Int, Int> {
        if (selStart < 0 || selEnd < 0) return len to len
        val a = minOf(selStart, selEnd).coerceIn(0, len)
        val b = maxOf(selStart, selEnd).coerceIn(0, len)
        return a to b
    }

    fun insert(current: String, selStart: Int, selEnd: Int, typed: String): Result {
        val (a, b) = range(current.length, selStart, selEnd)
        return Result(current.substring(0, a) + typed + current.substring(b), a + typed.length)
    }

    /** Deletes the selection, or the one character (a whole surrogate pair) after the cursor. */
    fun forwardDelete(current: String, selStart: Int, selEnd: Int): Result {
        val (a, b) = range(current.length, selStart, selEnd)
        if (a != b) return Result(current.substring(0, a) + current.substring(b), a)
        if (a >= current.length) return Result(current, a)
        val end = current.offsetByCodePoints(a, 1)
        return Result(current.substring(0, a) + current.substring(end), a)
    }

    /**
     * Cursor keys on a text field: returns the new (selectionStart, selectionEnd).
     * shiftLeft/shiftRight extend the selection from its anchor (selectionStart).
     */
    fun moveCursor(len: Int, selStart: Int, selEnd: Int, key: String): Pair<Int, Int> {
        val s = if (selStart < 0) len else selStart.coerceIn(0, len)
        val e = if (selEnd < 0) len else selEnd.coerceIn(0, len)
        val lo = minOf(s, e); val hi = maxOf(s, e)
        return when (key) {
            "left" -> if (lo != hi) lo to lo else maxOf(0, lo - 1).let { it to it }
            "right" -> if (lo != hi) hi to hi else minOf(len, hi + 1).let { it to it }
            "shiftLeft" -> s to maxOf(0, e - 1)
            "shiftRight" -> s to minOf(len, e + 1)
            "lineStart" -> 0 to 0
            "lineEnd" -> len to len
            else -> s to e
        }
    }

    /** Deletes the selection, or the one character (a whole surrogate pair) before the cursor. */
    fun backspace(current: String, selStart: Int, selEnd: Int): Result {
        val (a, b) = range(current.length, selStart, selEnd)
        if (a != b) return Result(current.substring(0, a) + current.substring(b), a)
        if (a == 0) return Result(current, 0)
        val start = current.offsetByCodePoints(a, -1)
        return Result(current.substring(0, start) + current.substring(a), start)
    }
}
