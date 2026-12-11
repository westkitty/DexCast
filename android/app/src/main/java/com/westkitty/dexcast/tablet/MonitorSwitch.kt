package com.westkitty.dexcast.tablet

import kotlin.math.abs

/**
 * v8.11: switch which Mac monitor the tablet shows with a deliberate FOUR-finger swipe toward the other monitor.
 * Four fingers can't be mistaken for the 1-finger pointer, 2-finger scroll / pinch, the 3-finger Mac Spaces swipe,
 * or Android's edge Back gesture. Plain logic (no Android classes) so it is unit-tested on the JVM.
 */
class MonitorSwipe(private val minTravelPx: Float, private val fingers: Int = 4, private val dominance: Float = 1.5f) {
    enum class Dir { LEFT, RIGHT, UP, DOWN }

    /** True from the moment [fingers] fingers are down until every finger has lifted: the touch belongs to this gesture. */
    var active = false
        private set
    private var fired = false
    private var sx = 0f
    private var sy = 0f
    private var lastCount = 0
    private var lastX = 0f
    private var lastY = 0f

    /**
     * Feed every touch event: [down] = fingers still on the glass after the event, ([cx], [cy]) their centroid in px.
     * Returns a direction once per gesture when the centroid has travelled far enough, mostly along one axis.
     */
    fun onTouch(down: Int, cx: Float, cy: Float): Dir? {
        if (down == 0) { active = false; fired = false; lastCount = 0; return null }
        if (!active) {
            if (down < fingers) { lastCount = down; return null }
            active = true; fired = false; sx = cx; sy = cy; lastCount = down; lastX = cx; lastY = cy
            return null
        }
        // A finger added or lifted moves the centroid without the hand moving: shift the start point to match.
        if (down != lastCount) { sx += cx - lastX; sy += cy - lastY; lastCount = down }
        lastX = cx; lastY = cy
        if (fired || down < fingers - 1) return null
        val dx = cx - sx; val dy = cy - sy
        val ax = abs(dx); val ay = abs(dy)
        if (maxOf(ax, ay) < minTravelPx) return null
        val dir = when {
            ax >= ay * dominance -> if (dx > 0) Dir.RIGHT else Dir.LEFT
            ay >= ax * dominance -> if (dy > 0) Dir.DOWN else Dir.UP
            else -> return null           // diagonal: not deliberate enough
        }
        fired = true
        return dir
    }
}

/** Which monitor a swipe goes to, from the Mac's display arrangement (frames are optional on older hosts). */
object MonitorPicker {
    sealed class Pick {
        data class Go(val stream: Int) : Pick()
        /** Nothing that way; [otherWay] says where the other screen is (for the hint pill). */
        data class NoneThatWay(val otherWay: MonitorSwipe.Dir?) : Pick()
        object NoOther : Pick()
    }

    fun pick(current: Int, dir: MonitorSwipe.Dir, displays: List<DisplayInfo>): Pick {
        val others = displays.filter { it.stream != current }
        if (others.isEmpty()) return Pick.NoOther
        val cur = displays.firstOrNull { it.stream == current }
        val curC = cur?.center()
        if (curC == null || others.any { it.center() == null }) {
            // No arrangement from the host: with two screens any deliberate swipe goes to the other one.
            return Pick.Go(others.first().stream)
        }
        fun inDir(d: DisplayInfo, want: MonitorSwipe.Dir): Boolean {
            val c = d.center()!!
            val dx = c.first - curC.first; val dy = c.second - curC.second
            return when (want) {
                MonitorSwipe.Dir.RIGHT -> dx > 0 && dx >= abs(dy) * 0.5
                MonitorSwipe.Dir.LEFT -> dx < 0 && -dx >= abs(dy) * 0.5
                MonitorSwipe.Dir.DOWN -> dy > 0 && dy >= abs(dx) * 0.5
                MonitorSwipe.Dir.UP -> dy < 0 && -dy >= abs(dx) * 0.5
            }
        }
        val hit = others.filter { inDir(it, dir) }.minByOrNull { d ->
            val c = d.center()!!; abs(c.first - curC.first) + abs(c.second - curC.second)
        }
        if (hit != null) return Pick.Go(hit.stream)
        val other = others.first()
        return Pick.NoneThatWay(MonitorSwipe.Dir.values().firstOrNull { inDir(other, it) })
    }

    /** "Display 1 · MacBook screen" / "Display 2 · External (LG HDR 4K)". */
    fun label(d: DisplayInfo, displays: List<DisplayInfo>): String {
        val n = displays.indexOfFirst { it.stream == d.stream }.let { if (it < 0) d.stream else it } + 1
        return "Display $n · " + if (d.builtin) "MacBook screen" else "External (${d.name})"
    }

    fun arrow(d: MonitorSwipe.Dir) = when (d) { MonitorSwipe.Dir.LEFT -> "←"; MonitorSwipe.Dir.RIGHT -> "→"; MonitorSwipe.Dir.UP -> "↑"; MonitorSwipe.Dir.DOWN -> "↓" }
    fun word(d: MonitorSwipe.Dir) = d.name.lowercase()

    private fun DisplayInfo.center(): Pair<Double, Double>? {
        val x = frameX ?: return null; val y = frameY ?: return null
        val w = frameW ?: return null; val h = frameH ?: return null
        return (x + w / 2) to (y + h / 2)
    }
}
