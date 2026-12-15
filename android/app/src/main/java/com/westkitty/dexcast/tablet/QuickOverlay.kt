package com.westkitty.dexcast.tablet

import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.provider.Settings
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.abs

/** Pure rules for the floating quick toolbar (unit tested). */
object OverlayLogic {
    /** Quality choices in toolbar order. `preset == null` means Auto. */
    val QUALITY_CYCLE: List<QualityPreset?> = listOf(null, QualityPreset.SHARP, QualityPreset.BALANCED, QualityPreset.FAST)

    fun nextQuality(current: QualityPreset?): QualityPreset? {
        val i = QUALITY_CYCLE.indexOf(current)
        return QUALITY_CYCLE[(i + 1) % QUALITY_CYCLE.size]
    }

    fun qualityLabel(p: QualityPreset?) = "Quality: " + (p?.label ?: "Auto")

    /** v8: while the camera streams, the floating pill itself says so (in red). */
    fun handleLabel(camera: Boolean, live: Boolean = true) = when {
        !camera -> "⠿  DexCast"
        live -> "●  CAMERA ON"
        else -> "○  Camera ready"          // v8.1: camera mode, camera off until a viewer connects
    }

    /** A touch that moved less than the slop is a tap (toggle the buttons); more is a drag (move the toolbar). */
    fun isTap(dx: Float, dy: Float, slopPx: Float) = abs(dx) <= slopPx && abs(dy) <= slopPx

    /** Keeps the toolbar's top-left corner on screen. */
    fun clamp(x: Int, y: Int, w: Int, h: Int, screenW: Int, screenH: Int): Pair<Int, Int> =
        x.coerceIn(0, maxOf(0, screenW - w)) to y.coerceIn(0, maxOf(0, screenH - h))
}

/**
 * v5 floating quick toolbar shown over other apps while the tablet shares its screen.
 * Needs "Display over other apps" (SYSTEM_ALERT_WINDOW); without it the share screen and the
 * notification keep the same controls. A pill you can drag anywhere; tap it to open the buttons.
 */
class QuickOverlay(private val context: Context, private val actions: Actions, private val camera: Boolean = false,
                   private val cameraLive: () -> Boolean = { true }) {
    interface Actions {
        fun muted(): Boolean
        fun toggleMute()
        fun quality(): QualityPreset?   // null = Auto
        fun setQuality(p: QualityPreset?)
        fun recording(): Boolean
        fun toggleRecording()
        fun stop()
    }

    private val wm = context.getSystemService(WindowManager::class.java)
    private var root: LinearLayout? = null
    private lateinit var buttons: LinearLayout
    private lateinit var muteButton: Button
    private lateinit var qualityButton: Button
    private lateinit var recButton: Button
    private lateinit var lp: WindowManager.LayoutParams

    val showing get() = root != null

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), context.resources.displayMetrics).toInt()
    private fun rounded(color: Int) = GradientDrawable().apply { cornerRadius = dp(16).toFloat(); setColor(color) }

    private fun button(text: String, color: Int = Color.argb(230, 44, 48, 60), onClick: () -> Unit) = Button(context).apply {
        this.text = text
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
        setTextColor(Color.WHITE)
        background = rounded(color)
        minHeight = dp(52); minimumHeight = dp(52)
        setPadding(dp(16), dp(6), dp(16), dp(6))
        stateListAnimator = null
        setOnClickListener { onClick(); refresh() }
    }

    /** Returns false when the permission is missing (caller falls back to in-app controls). */
    fun show(): Boolean {
        if (root != null) return true
        if (!Settings.canDrawOverlays(context)) return false
        val handle = TextView(context).apply {
            text = OverlayLogic.handleLabel(camera, cameraLive())
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            background = handleBackground()
            setPadding(dp(18), dp(10), dp(18), dp(10))
            gravity = Gravity.CENTER
            minimumHeight = dp(48)
            minimumWidth = dp(48)
            setOnClickListener {
                buttons.visibility = if (buttons.visibility == View.VISIBLE) View.GONE else View.VISIBLE
                refresh()
            }
        }
        muteButton = button("Mute") { actions.toggleMute() }
        qualityButton = button("Quality: Auto") { actions.setQuality(OverlayLogic.nextQuality(actions.quality())) }
        recButton = button("● Record") { actions.toggleRecording() }
        // v7.2: Stop is always visible next to the handle (it used to hide until the handle was tapped).
        val stop = button("■ Stop", Color.argb(235, 200, 50, 50)) { actions.stop() }
        handleView = handle
        buttons = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            visibility = View.GONE
            for (b in listOf(muteButton, qualityButton, recButton)) {
                addView(b, LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply { topMargin = dp(6) })
            }
        }
        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(handle)
            addView(stop, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply { marginStart = dp(6) })
        }
        val r = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            addView(header)
            addView(buttons, LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT,
            ))
            addOnLayoutChangeListener { view, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
                if (right - left != oldRight - oldLeft || bottom - top != oldBottom - oldTop) {
                    move(view, lp.x, lp.y)
                }
            }
        }
        lp = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT, WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            val p = context.getSharedPreferences(ShareService.PREFS, Context.MODE_PRIVATE)
            x = p.getInt("overlayX", dp(24)); y = p.getInt("overlayY", dp(120))
        }
        attachDrag(handle, r)
        try { wm.addView(r, lp) } catch (_: Exception) { return false }
        root = r
        refresh()
        return true
    }

    private fun attachDrag(handle: View, r: View) {
        val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
        var downX = 0f; var downY = 0f; var startX = 0; var startY = 0
        var dragging = false
        handle.setOnTouchListener { _, ev ->
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = ev.rawX; downY = ev.rawY; startX = lp.x; startY = lp.y
                    dragging = false
                    handle.isPressed = true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.rawX - downX; val dy = ev.rawY - downY
                    if (dragging || !OverlayLogic.isTap(dx, dy, slop)) {
                        dragging = true
                        handle.isPressed = false
                        move(r, startX + dx.toInt(), startY + dy.toInt())
                    }
                }
                MotionEvent.ACTION_UP -> {
                    handle.isPressed = false
                    if (!dragging && OverlayLogic.isTap(ev.rawX - downX, ev.rawY - downY, slop)) {
                        handle.performClick()
                    } else {
                        context.getSharedPreferences(ShareService.PREFS, Context.MODE_PRIVATE).edit()
                            .putInt("overlayX", lp.x).putInt("overlayY", lp.y).apply()
                    }
                }
                MotionEvent.ACTION_CANCEL -> handle.isPressed = false
            }
            true
        }
    }

    private fun move(r: View, x: Int, y: Int) {
        val b = wm.screenBounds()
        val (cx, cy) = OverlayLogic.clamp(x, y, r.width, r.height, b.width(), b.height())
        if (cx == lp.x && cy == lp.y) return
        lp.x = cx; lp.y = cy
        try { wm.updateViewLayout(r, lp) } catch (_: Exception) {}
    }

    private var handleView: TextView? = null
    private fun handleBackground() = rounded(when {
        camera && cameraLive() -> Color.argb(235, 200, 50, 50)
        camera -> Color.argb(220, 90, 90, 90)
        else -> Color.argb(200, 37, 99, 235)
    })

    fun refresh() {
        if (root == null) return
        handleView?.let {
            it.text = OverlayLogic.handleLabel(camera, cameraLive())
            it.background = handleBackground()
            val action = if (buttons.visibility == View.VISIBLE) "Close controls" else "Open controls"
            it.contentDescription = if (camera) "${it.text}. $action" else "$action for DexCast"
            it.tooltipText = action
        }
        muteButton.text = if (actions.muted()) "Unmute" else "Mute"
        qualityButton.text = OverlayLogic.qualityLabel(actions.quality())
        recButton.text = if (actions.recording()) "■ Stop rec" else "● Record"
    }

    fun hide() {
        val r = root ?: return
        root = null
        try { wm.removeView(r) } catch (_: Exception) {}
    }
}
