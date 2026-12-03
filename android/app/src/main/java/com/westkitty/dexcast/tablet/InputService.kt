package com.westkitty.dexcast.tablet

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * Injects the Mac's clicks, drags, scrolls and typing. No root: taps and swipes go through
 * dispatchGesture, text through ACTION_SET_TEXT on the focused field, Back/Home/Recents
 * through global actions. The user turns this on in Settings > Accessibility.
 */
class InputService : AccessibilityService() {
    private val main = Handler(Looper.getMainLooper())
    private val stroke = StrokeTracker()

    override fun onServiceConnected() { instance = this }
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() {}
    override fun onDestroy() { if (instance === this) instance = null; super.onDestroy() }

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
                when (e.action) {
                    "down" -> stroke.down(px, py, now)
                    "move" -> stroke.move(px, py)
                    "up" -> stroke.up(px, py, now)?.let(::dispatch)
                    else -> stroke.cancel()
                }
            }
            is InputEvent.Scroll -> InputLogic.scrollGesture(e.x, e.y, e.dx, e.dy, w, h)?.let(::dispatch)
            is InputEvent.Text -> editFocused { cur, s, en -> TextEdit.insert(cur, s, en, e.text) }
            is InputEvent.Key -> when (e.key) {
                "backspace" -> editFocused { cur, s, en -> TextEdit.backspace(cur, s, en) }
                "enter" -> focused()?.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
                "back" -> performGlobalAction(GLOBAL_ACTION_BACK)
                "home" -> performGlobalAction(GLOBAL_ACTION_HOME)
                "recents" -> performGlobalAction(GLOBAL_ACTION_RECENTS)
            }
        }
    }

    private fun dispatch(g: GestureSpec) {
        val path = Path()
        val (x0, y0) = g.points.first()
        path.moveTo(x0, y0)
        for (i in 1 until g.points.size) path.lineTo(g.points[i].first, g.points[i].second)
        val gesture = GestureDescription.Builder()
            .addStroke(GestureDescription.StrokeDescription(path, 0, g.durationMs))
            .build()
        dispatchGesture(gesture, null, null)
    }

    private fun focused(): AccessibilityNodeInfo? =
        rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: findFocus(AccessibilityNodeInfo.FOCUS_INPUT)

    private fun editFocused(edit: (String, Int, Int) -> TextEdit.Result) {
        val node = focused() ?: return
        if (!node.isEditable) return
        val current = if (node.isShowingHintText) "" else node.text?.toString() ?: ""
        val r = edit(current, node.textSelectionStart, node.textSelectionEnd)
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, r.text)
        })
        node.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, Bundle().apply {
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, r.cursor)
            putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, r.cursor)
        })
    }

    companion object {
        @Volatile var instance: InputService? = null
        val enabled get() = instance != null
    }
}
