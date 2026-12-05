package com.westkitty.dexcast.tablet

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ClipData
import android.content.ClipboardManager
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Injects the Mac's clicks, drags, scrolls and typing. No root: taps and swipes go through
 * dispatchGesture, text through ACTION_SET_TEXT on the focused field, Back/Home/Recents
 * through global actions. The user turns this on in Settings > Accessibility.
 *
 * v4: drags are live (chained strokes with willContinue), more keys and shortcuts, and copy/cut
 * report the selected text so the Mac clipboard gets it (Android blocks background clipboard reads).
 */
class InputService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())
    private val stroke = StrokeTracker()
    private val live = LiveStroke()
    /** Set when a live chain was cancelled by the system; that drag is replayed on release instead. */
    private var liveBroken = false
    private var lastLiveDown = 0L

    override fun onServiceConnected() { instance = this; RemoteHost.attach(this) }   // v7: phone remote listener
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}
    override fun onDestroy() { RemoteHost.detach(this); if (instance === this) instance = null; super.onDestroy() }

    private fun screenSize(): Pair<Int, Int> {
        val b = (getSystemService(WINDOW_SERVICE) as WindowManager).currentWindowMetrics.bounds
        return b.width() to b.height()
    }

    fun handle(e: InputEvent) = main.post { apply(e) }

    private fun apply(e: InputEvent) {
        val (w, h) = screenSize()
        when (e) {
            is InputEvent.Pointer -> {
                val (px, py) = InputLogic.toPixels(e.x, e.y, w, h)
                val now = SystemClock.uptimeMillis()
                // The replay tracker always records, so a broken live chain still lands on release.
                when (e.action) {
                    "down" -> {
                        stroke.down(px, py, now)
                        liveBroken = !liveEnabled
                        lastLiveDown = now
                        if (!liveBroken) dispatchLive(live.down(px, py))
                    }
                    "move" -> {
                        stroke.move(px, py)
                        if (!liveBroken) live.move(px, py)?.let(::dispatchLive)
                    }
                    "up" -> {
                        val replay = stroke.up(px, py, now)
                        if (liveBroken) { live.reset(); replay?.let(::dispatch) } else live.up(px, py)?.let(::dispatchLive)
                    }
                    else -> { stroke.cancel(); live.reset() }
                }
            }
            is InputEvent.Scroll -> InputLogic.scrollGesture(e.x, e.y, e.dx, e.dy, w, h)?.let(::dispatch)
            is InputEvent.Text -> editFocused { cur, s, en -> TextEdit.insert(cur, s, en, e.text) }
            is InputEvent.Key -> key(e.key)
            is InputEvent.Touch -> touch(e, w, h)
        }
    }

    // ------------------------------------------------------------ v7 multi-touch (pinch, two-finger scroll/drag)

    private val multi = MultiTouchPlanner()
    private val multiPrev = HashMap<Int, GestureDescription.StrokeDescription>()
    /** The live chain was cancelled or rejected: replay the whole gesture when the fingers lift. */
    private var multiBroken = false

    private fun touch(e: InputEvent.Touch, w: Int, h: Int) {
        if (e.phase == "cancel") { multi.reset(); multiPrev.clear(); multiBroken = false; return }
        if (e.phase == "down") { stroke.cancel(); live.reset(); previous = null; multi.reset(); multiPrev.clear(); multiBroken = !liveEnabled }
        val px = e.pointers.mapValues { (_, p) -> InputLogic.toPixels(p.first, p.second, w, h) }
        val seg = multi.frame(px, SystemClock.uptimeMillis(), ended = e.phase == "up")
        if (!multiBroken) seg?.let(::dispatchMulti)
        if (e.phase == "up" && multiBroken) replayMulti()
    }

    private fun dispatchMulti(seg: MultiTouchPlanner.Segment) {
        val b = GestureDescription.Builder()
        val next = HashMap<Int, GestureDescription.StrokeDescription>()
        try {
            for (st in seg.strokes) {
                val path = pathOf(st.points)
                val prev = multiPrev[st.id]
                val sd = if (st.continues && prev != null) prev.continueStroke(path, 0, st.durationMs, st.willContinue)
                         else GestureDescription.StrokeDescription(path, 0, st.durationMs, st.willContinue)
                b.addStroke(sd)
                if (st.willContinue) next[st.id] = sd
            }
        } catch (ex: Exception) {
            Log.w(TAG, "multi-touch segment rejected, replaying on release", ex)
            multiBroken = true; multi.cancelled(); multiPrev.clear(); return
        }
        multiPrev.clear(); multiPrev.putAll(next)
        val ok = dispatchGesture(b.build(), object : AccessibilityService.GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) {
                main.post { if (!multiBroken) multi.completed()?.let(::dispatchMulti); if (multi.finished()) { multi.reset(); multiPrev.clear() } }
            }
            override fun onCancelled(g: GestureDescription?) {
                main.post { multiBroken = true; multi.cancelled(); multiPrev.clear() }
            }
        }, main)
        if (!ok) { multiBroken = true; multi.cancelled(); multiPrev.clear() }
    }

    private fun replayMulti() {
        val strokes = multi.takeReplay()
        multiPrev.clear(); multiBroken = false
        if (strokes.isEmpty()) return
        val b = GestureDescription.Builder()
        try {
            strokes.forEach { b.addStroke(GestureDescription.StrokeDescription(pathOf(it.points), it.startMs, it.durationMs)) }
            dispatchGesture(b.build(), null, null)
        } catch (ex: Exception) { Log.w(TAG, "multi-touch replay rejected", ex) }
    }

    // ------------------------------------------------------------ live strokes

    private var previous: GestureDescription.StrokeDescription? = null

    private fun pathOf(points: List<Pair<Float, Float>>): Path {
        val p = Path()
        val (x0, y0) = points.first()
        p.moveTo(x0, y0)
        var lx = x0; var ly = y0
        for (i in 1 until points.size) {
            val (x, y) = points[i]
            if (x != lx || y != ly) { p.lineTo(x, y); lx = x; ly = y }
        }
        return p
    }

    private fun dispatchLive(seg: LiveStroke.Segment) {
        val path = pathOf(seg.points)
        val sd = try {
            if (seg.first || previous == null) GestureDescription.StrokeDescription(path, 0, seg.durationMs, seg.willContinue)
            else previous!!.continueStroke(path, 0, seg.durationMs, seg.willContinue)
        } catch (e: Exception) {
            Log.w(TAG, "live stroke rejected, replaying on release", e)
            liveBroken = true; live.reset(); previous = null
            return
        }
        previous = if (seg.willContinue) sd else null
        val ok = dispatchGesture(GestureDescription.Builder().addStroke(sd).build(), object : AccessibilityService.GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) { main.post { live.completed()?.let(::dispatchLive) } }
            override fun onCancelled(g: GestureDescription?) {
                main.post {
                    // Another gesture or a window change broke the chain: replay this drag when the mouse is released.
                    liveBroken = true; live.cancelled(); previous = null
                }
            }
        }, main)
        if (!ok) { liveBroken = true; live.reset(); previous = null }
    }

    private fun dispatch(g: GestureSpec) {
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(pathOf(g.points), 0, g.durationMs))
            .build()
        dispatchGesture(gesture, null, null)
    }

    // ------------------------------------------------------------ keys

    private fun key(k: String) {
        when (k) {
            "backspace" -> editFocused { cur, s, en -> TextEdit.backspace(cur, s, en) }
            "delete" -> editFocused { cur, s, en -> TextEdit.forwardDelete(cur, s, en) }
            "enter" -> focused()?.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
            "tab" -> focused()?.let { moveFocus(it) } ?: Unit
            "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
            "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
            "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            "notifications" -> performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS)
            "quickSettings" -> performGlobalAction(GLOBAL_ACTION_QUICK_SETTINGS)
            "lock" -> performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN)
            "screenshot" -> performGlobalAction(GLOBAL_ACTION_TAKE_SCREENSHOT)
            "left", "right", "shiftLeft", "shiftRight", "lineStart", "lineEnd" -> cursor(k)
            "up", "down" -> {
                val node = focused()
                if (node != null && node.isEditable) {
                    val action = if (k == "up") AccessibilityNodeInfo.ACTION_PREVIOUS_AT_MOVEMENT_GRANULARITY
                                 else AccessibilityNodeInfo.ACTION_NEXT_AT_MOVEMENT_GRANULARITY
                    node.performAction(action, Bundle().apply {
                        putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_MOVEMENT_GRANULARITY_INT, AccessibilityNodeInfo.MOVEMENT_GRANULARITY_LINE)
                        putBoolean(AccessibilityNodeInfo.ACTION_ARGUMENT_EXTEND_SELECTION_BOOLEAN, false)
                    })
                } else if (Build.VERSION.SDK_INT >= 33) {
                    performGlobalAction(if (k == "up") GLOBAL_ACTION_DPAD_UP else GLOBAL_ACTION_DPAD_DOWN)
                }
            }
            "selectAll" -> focused()?.takeIf { it.isEditable }?.let { n ->
                val len = currentText(n).length
                setSelection(n, 0, len)
            }
            "copy", "cut" -> focused()?.let { n ->
                selectedText(n)?.let { reportClipboard(it) }
                n.performAction(if (k == "copy") AccessibilityNodeInfo.ACTION_COPY else AccessibilityNodeInfo.ACTION_CUT)
            }
            "paste" -> focused()?.let { n ->
                if (!n.performAction(AccessibilityNodeInfo.ACTION_PASTE)) {
                    // Some fields don't implement paste: insert the clipboard text directly.
                    pendingPaste?.let { t -> editFocused { cur, s, en -> TextEdit.insert(cur, s, en, t) } }
                }
            }
        }
    }

    private fun moveFocus(n: AccessibilityNodeInfo) {
        val next = n.focusSearch(android.view.View.FOCUS_FORWARD)
        if (next != null) next.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        else if (Build.VERSION.SDK_INT >= 33) performGlobalAction(GLOBAL_ACTION_DPAD_RIGHT)
    }

    private fun cursor(k: String) {
        val n = focused() ?: run {
            if (Build.VERSION.SDK_INT >= 33 && (k == "left" || k == "right"))
                performGlobalAction(if (k == "left") GLOBAL_ACTION_DPAD_LEFT else GLOBAL_ACTION_DPAD_RIGHT)
            return
        }
        if (!n.isEditable) return
        val len = currentText(n).length
        val r = TextEdit.moveCursor(len, n.textSelectionStart, n.textSelectionEnd, k)
        setSelection(n, r.first, r.second)
    }

    private fun setSelection(n: AccessibilityNodeInfo, a: Int, b: Int) {
        n.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, a)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, b)
        })
    }

    private fun currentText(n: AccessibilityNodeInfo) = if (n.isShowingHintText) "" else n.text?.toString() ?: ""

    private fun selectedText(n: AccessibilityNodeInfo): String? {
        val t = currentText(n)
        val a = minOf(n.textSelectionStart, n.textSelectionEnd).coerceIn(0, t.length)
        val b = maxOf(n.textSelectionStart, n.textSelectionEnd).coerceIn(0, t.length)
        return if (n.textSelectionStart >= 0 && b > a) t.substring(a, b) else null
    }

    private fun reportClipboard(text: String) { onClipboard?.invoke(text.take(Control13.MAX_CLIPBOARD)) }

    /** Mac clipboard arrived: put it on the tablet clipboard (writing is allowed from the background). */
    fun setClipboard(text: String) = main.post {
        pendingPaste = text
        try {
            getSystemService(ClipboardManager::class.java)?.setPrimaryClip(ClipData.newPlainText("From Mac", text))
        } catch (e: Exception) { Log.w(TAG, "clipboard write failed", e) }
    }

    private fun focused(): AccessibilityNodeInfo? =
        rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: findFocus(AccessibilityNodeInfo.FOCUS_INPUT)

    private fun editFocused(edit: (String, Int, Int) -> TextEdit.Result) {
        val node = focused() ?: return
        if (!node.isEditable) return
        val current = currentText(node)
        val r = edit(current, node.textSelectionStart, node.textSelectionEnd)
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, r.text)
        })
        setSelection(node, r.cursor, r.cursor)
    }

    companion object {
        private const val TAG = "DexInput"
        @Volatile var instance: InputService? = null
        val enabled get() = instance != null
        /** Live drag can be switched off from the share screen if an app misbehaves with chained strokes. */
        @Volatile var liveEnabled = true
        /** Called with text the user copied/cut on the tablet via the Mac (⌘C / ⌘X). */
        @Volatile var onClipboard: ((String) -> Unit)? = null
        @Volatile var pendingPaste: String? = null
    }
}
