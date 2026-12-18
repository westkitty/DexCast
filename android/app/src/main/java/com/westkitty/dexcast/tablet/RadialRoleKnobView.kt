package com.westkitty.dexcast.tablet

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Build
import android.util.TypedValue
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.min
import kotlin.math.sin

/**
 * 4-way radial role-knob control matching Andrew's hand-drawn sketches:
 * - Soft dark-slate circular hub behind 4 bold teal compass role pads
 * - Tactile glowing cyan central knob that stretches like a liquid beam into the chosen pad
 * - Supports both pull/drag/push from the center knob AND direct single-tap on any role pad
 */
class RadialRoleKnobView(
    context: Context,
    private val onRoleSelected: (DeviceRole) -> Unit,
) : View(context) {

    private val density = resources.displayMetrics.density
    private fun dp(v: Float) = v * density
    private fun sp(v: Float) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, v, resources.displayMetrics)

    // Visual geometry (recomputed on size change)
    private var cx = 0f
    private var cy = 0f
    private var hubRadius = 0f
    private var padDistance = 0f
    private var padHalfW = 0f
    private var padHalfH = 0f
    private var knobRadius = 0f
    private var deadZone = 0f
    private var triggerRadius = 0f
    private var maxTravel = 0f

    // Active drag / animation state
    private var knobDx = 0f
    private var knobDy = 0f
    private var dragging = false
    private var activeRole: DeviceRole? = null
    private var crossedTrigger = false
    private var touchDownX = 0f
    private var touchDownY = 0f
    private var animator: ValueAnimator? = null
    private var pendingLaunch = false

    // Paints
    private val hubPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = HUB_COLOR
        style = Paint.Style.FILL
    }
    private val padPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = PAD_COLOR
        style = Paint.Style.FILL
    }
    private val padActiveStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = CYAN_GLOW
        style = Paint.Style.STROKE
        strokeWidth = dp(2.5f)
    }
    private val cyanGlowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.argb(65, 28, 232, 255)
        style = Paint.Style.FILL
    }
    private val cyanPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = CYAN_COLOR
        style = Paint.Style.FILL
    }
    private val textStrokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.rgb(18, 22, 26)
        style = Paint.Style.STROKE
        strokeWidth = dp(3.5f)
        strokeJoin = Paint.Join.ROUND
        textAlign = Paint.Align.CENTER
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
    }
    private val textFillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.rgb(238, 244, 247)
        style = Paint.Style.FILL
        textAlign = Paint.Align.CENTER
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
    }
    private val activeTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.rgb(14, 20, 24)
        style = Paint.Style.FILL
        textAlign = Paint.Align.CENTER
        typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
    }

    private val beamPath = Path()
    private val padRect = RectF()
    private val highlightRect = RectF()

    init {
        isClickable = true
        isFocusable = true
        isHapticFeedbackEnabled = true
        contentDescription = "Role selector knob. Drag the center cyan knob up to mirror MacBook screen, right to cast to MacBook, down for webcam for MacBook, or left for webcam mixer. You can also tap any pad."
    }

    /** Resets the knob cleanly to idle center (e.g. when returning to HomeActivity). */
    fun resetToIdle() {
        animator?.cancel()
        animator = null
        dragging = false
        pendingLaunch = false
        knobDx = 0f
        knobDy = 0f
        activeRole = null
        crossedTrigger = false
        invalidate()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        cx = w / 2f
        cy = h / 2f
        val minDim = min(w, h).toFloat().coerceAtLeast(dp(240f))
        hubRadius = minDim * 0.27f
        padDistance = minDim * 0.305f
        padHalfW = minDim * 0.165f
        padHalfH = minDim * 0.138f
        knobRadius = minDim * 0.072f
        deadZone = minDim * 0.055f
        triggerRadius = minDim * 0.175f
        maxTravel = padDistance * 0.96f

        val labelSize = (minDim * 0.048f).coerceIn(sp(15f), sp(24f))
        textStrokePaint.textSize = labelSize
        textFillPaint.textSize = labelSize
        activeTextPaint.textSize = labelSize
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (width == 0 || height == 0) return

        // 1. Central dark-slate circular hub
        canvas.drawCircle(cx, cy, hubRadius, hubPaint)

        val progress = RadialRoleKnobGeometry.dragProgress(knobDx, knobDy, triggerRadius)
        val targeted = activeRole

        // 2. Four teal compass pads
        val cornerR = dp(16f)
        for (role in DeviceRole.entries) {
            val (ox, oy) = RadialRoleKnobGeometry.padCenterOffset(role, padDistance)
            val px = cx + ox
            val py = cy + oy
            padRect.set(px - padHalfW, py - padHalfH, px + padHalfW, py + padHalfH)
            canvas.drawRoundRect(padRect, cornerR, cornerR, padPaint)
            if (role == targeted && progress > 0.25f) {
                padActiveStrokePaint.alpha = (progress * 210).toInt().coerceIn(0, 210)
                canvas.drawRoundRect(padRect, cornerR, cornerR, padActiveStrokePaint)
            }
        }

        // 3. Stretchy liquid cyan beam & knob (or idle center cyan blob)
        drawCyanKnobAndBeam(canvas, targeted, progress)

        // 4. Crisp role labels drawn on top so they stay legible over both teal and cyan
        for (role in DeviceRole.entries) {
            val (ox, oy) = RadialRoleKnobGeometry.padCenterOffset(role, padDistance)
            val px = cx + ox
            val py = cy + oy
            val highlighted = role == targeted && progress >= 0.55f
            drawRoleLabel(canvas, role.labelLines, px, py, highlighted)
        }
    }

    private fun drawCyanKnobAndBeam(canvas: Canvas, targeted: DeviceRole?, progress: Float) {
        val kx = cx + knobDx
        val ky = cy + knobDy
        val dist = hypot(knobDx.toDouble(), knobDy.toDouble()).toFloat()

        if (dist < dp(3f)) {
            // Idle state (sketch 3): soft glowing organic cyan knob resting in the center
            val idleRx = knobRadius * 1.18f
            val idleRy = knobRadius * 0.92f
            canvas.drawOval(
                cx - idleRx * 1.24f, cy - idleRy * 1.28f,
                cx + idleRx * 1.24f, cy + idleRy * 1.28f,
                cyanGlowPaint,
            )
            canvas.drawOval(cx - idleRx, cy - idleRy, cx + idleRx, cy + idleRy, cyanPaint)
            return
        }

        // Drag / pull state (sketches 1 & 2): stretchy waisted liquid beam from center to knob
        val angle = atan2(knobDy.toDouble(), knobDx.toDouble()).toFloat()
        val perpX = -sin(angle.toDouble()).toFloat()
        val perpY = cos(angle.toDouble()).toFloat()

        val baseHalf = knobRadius * (0.68f - 0.16f * progress)
        val tipHalf = knobRadius * (0.86f + 0.18f * progress)
        val waistHalf = knobRadius * (0.44f - 0.10f * progress)
        val midX = cx + knobDx * 0.48f
        val midY = cy + knobDy * 0.48f

        beamPath.reset()
        beamPath.moveTo(cx + perpX * baseHalf, cy + perpY * baseHalf)
        beamPath.quadTo(midX + perpX * waistHalf, midY + perpY * waistHalf, kx + perpX * tipHalf, ky + perpY * tipHalf)
        beamPath.lineTo(kx - perpX * tipHalf, ky - perpY * tipHalf)
        beamPath.quadTo(midX - perpX * waistHalf, midY - perpY * waistHalf, cx - perpX * baseHalf, cy - perpY * baseHalf)
        beamPath.close()

        canvas.drawPath(beamPath, cyanPaint)
        canvas.drawCircle(cx, cy, baseHalf, cyanPaint)
        canvas.drawCircle(kx, ky, tipHalf * 1.22f, cyanGlowPaint)
        canvas.drawCircle(kx, ky, tipHalf, cyanPaint)

        // When pulled into a pad, expand the cyan liquid pill smoothly behind that pad's text
        if (targeted != null && progress > 0.35f) {
            val fill = ((progress - 0.35f) / 0.65f).coerceIn(0f, 1f)
            val (ox, oy) = RadialRoleKnobGeometry.padCenterOffset(targeted, padDistance)
            val px = cx + ox
            val py = cy + oy
            val hw = padHalfW * (0.42f + 0.42f * fill)
            val hh = padHalfH * (0.46f + 0.34f * fill)
            highlightRect.set(px - hw, py - hh, px + hw, py + hh)
            canvas.drawRoundRect(highlightRect, dp(14f), dp(14f), cyanPaint)
        }
    }

    private fun drawRoleLabel(canvas: Canvas, lines: List<String>, centerX: Float, centerY: Float, highlighted: Boolean) {
        val fm = textFillPaint.fontMetrics
        val lineH = (fm.descent - fm.ascent) * 1.06f
        val totalH = lineH * lines.size
        var baseline = centerY - totalH / 2f - fm.ascent
        for (line in lines) {
            if (highlighted) {
                canvas.drawText(line, centerX, baseline, activeTextPaint)
            } else {
                canvas.drawText(line, centerX, baseline, textStrokePaint)
                canvas.drawText(line, centerX, baseline, textFillPaint)
            }
            baseline += lineH
        }
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (pendingLaunch) return true
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                animator?.cancel()
                touchDownX = event.x
                touchDownY = event.y
                val distFromCenter = hypot((event.x - cx).toDouble(), (event.y - cy).toDouble()).toFloat()
                if (distFromCenter <= hubRadius * 1.15f) {
                    dragging = true
                    parent?.requestDisallowInterceptTouchEvent(true)
                    hapticTick()
                    updateDrag(event.x - cx, event.y - cy)
                    return true
                }
                val tappedPad = RadialRoleKnobGeometry.hitTestPad(event.x, event.y, cx, cy, padDistance, padHalfW, padHalfH)
                if (tappedPad != null) {
                    dragging = false
                    return true
                }
                return false
            }

            MotionEvent.ACTION_MOVE -> {
                if (dragging) {
                    updateDrag(event.x - cx, event.y - cy)
                    return true
                }
                return false
            }

            MotionEvent.ACTION_UP -> {
                parent?.requestDisallowInterceptTouchEvent(false)
                if (dragging) {
                    dragging = false
                    val chosen = RadialRoleKnobGeometry.resolveRelease(knobDx, knobDy, triggerRadius)
                    if (chosen != null) {
                        commitRole(chosen)
                    } else {
                        val moved = hypot((event.x - touchDownX).toDouble(), (event.y - touchDownY).toDouble()).toFloat()
                        val tappedPad = if (moved < dp(18f)) {
                            RadialRoleKnobGeometry.hitTestPad(event.x, event.y, cx, cy, padDistance, padHalfW, padHalfH)
                        } else null
                        if (tappedPad != null) {
                            commitRole(tappedPad)
                        } else {
                            springBackToCenter()
                        }
                    }
                    performClick()
                    return true
                }
                val tappedPad = RadialRoleKnobGeometry.hitTestPad(event.x, event.y, cx, cy, padDistance, padHalfW, padHalfH)
                if (tappedPad != null) {
                    commitRole(tappedPad)
                    performClick()
                    return true
                }
                return false
            }

            MotionEvent.ACTION_CANCEL -> {
                parent?.requestDisallowInterceptTouchEvent(false)
                dragging = false
                springBackToCenter()
                return true
            }
        }
        return super.onTouchEvent(event)
    }

    override fun performClick(): Boolean {
        super.performClick()
        return true
    }

    private fun updateDrag(rawDx: Float, rawDy: Float) {
        val (clampedX, clampedY) = RadialRoleKnobGeometry.clampKnobOffset(rawDx, rawDy, maxTravel)
        knobDx = clampedX
        knobDy = clampedY
        val newRole = RadialRoleKnobGeometry.classifyDirection(knobDx, knobDy, deadZone)
        val nowCrossed = RadialRoleKnobGeometry.resolveRelease(knobDx, knobDy, triggerRadius) != null
        if (newRole != activeRole && newRole != null) {
            hapticTick()
        } else if (nowCrossed && !crossedTrigger) {
            hapticTick()
        }
        activeRole = newRole
        crossedTrigger = nowCrossed
        invalidate()
    }

    private fun commitRole(role: DeviceRole) {
        pendingLaunch = true
        activeRole = role
        hapticConfirm()
        val (targetX, targetY) = RadialRoleKnobGeometry.padCenterOffset(role, padDistance * 0.88f)
        val startX = knobDx
        val startY = knobDy
        animator?.cancel()
        if (!ValueAnimator.areAnimatorsEnabled()) {
            knobDx = targetX
            knobDy = targetY
            invalidate()
            pendingLaunch = false
            onRoleSelected(role)
            return
        }
        animator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = 150L
            interpolator = DecelerateInterpolator()
            addUpdateListener { anim ->
                val f = anim.animatedValue as Float
                knobDx = startX + (targetX - startX) * f
                knobDy = startY + (targetY - startY) * f
                invalidate()
            }
            addListener(object : AnimatorListenerAdapter() {
                override fun onAnimationEnd(animation: Animator) {
                    if (pendingLaunch) {
                        pendingLaunch = false
                        onRoleSelected(role)
                    }
                }
            })
            start()
        }
    }

    private fun springBackToCenter() {
        val startX = knobDx
        val startY = knobDy
        activeRole = null
        crossedTrigger = false
        animator?.cancel()
        if (!ValueAnimator.areAnimatorsEnabled()) {
            knobDx = 0f
            knobDy = 0f
            invalidate()
            return
        }
        animator = ValueAnimator.ofFloat(1f, 0f).apply {
            duration = 240L
            interpolator = OvershootInterpolator(1.3f)
            addUpdateListener { anim ->
                val f = anim.animatedValue as Float
                knobDx = startX * f
                knobDy = startY * f
                invalidate()
            }
            start()
        }
    }

    private fun hapticTick() {
        performHapticFeedback(HapticFeedbackConstants.CLOCK_TICK)
    }

    private fun hapticConfirm() {
        val code = if (Build.VERSION.SDK_INT >= 30) {
            HapticFeedbackConstants.CONFIRM
        } else {
            HapticFeedbackConstants.VIRTUAL_KEY
        }
        performHapticFeedback(code)
    }

    companion object {
        val BG_COLOR = Color.rgb(29, 29, 36)
        val HUB_COLOR = Color.rgb(53, 64, 67)
        val PAD_COLOR = Color.rgb(29, 99, 107)
        val CYAN_COLOR = Color.rgb(28, 232, 255)
        val CYAN_GLOW = Color.rgb(98, 240, 255)
    }
}
