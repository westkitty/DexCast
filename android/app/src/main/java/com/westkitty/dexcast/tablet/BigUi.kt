package com.westkitty.dexcast.tablet

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.util.TypedValue
import android.view.Gravity
import android.view.ViewGroup
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView

/** v7: the same big, calm look as the Phone-and-tablet screen (large text, one big button per screen). */
class BigUi(private val c: Context) {
    fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), c.resources.displayMetrics).toInt()
    fun rounded(color: Int) = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(color) }
    fun title(t: String) = label(t, 34f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) }
    fun label(t: String, sp: Float, color: Int = Color.WHITE) = TextView(c).apply {
        text = t; setTextSize(TypedValue.COMPLEX_UNIT_SP, sp); setTextColor(color); setPadding(0, dp(8), 0, dp(8))
        setLineSpacing(0f, 1.25f); letterSpacing = 0.02f
    }
    /** A screen's main action, in the same Studio style as the launcher. DANGER means a Stop / Turn off action. */
    fun bigButton(t: String, color: Int = ACCENT, onClick: () -> Unit) =
        studioAction(t, primary = color != DANGER, danger = color == DANGER, onClick = onClick)
    /** A secondary action in the same Studio style. */
    fun smallButton(t: String, onClick: () -> Unit) = studioAction(t, onClick = onClick)
    fun studioSurface(color: Int = STUDIO_SURFACE, stroke: Int = STUDIO_LINE) = GradientDrawable().apply {
        cornerRadius = dp(12).toFloat()
        setColor(color)
        setStroke(dp(1), stroke)
    }

    fun studioAction(title: String, detail: String = "", primary: Boolean = false, danger: Boolean = false, onClick: () -> Unit) = Button(c).apply {
        text = if (detail.isBlank()) title else "$title\n$detail"
        if (detail.isNotBlank()) {
            val span = android.text.SpannableString(text)
            span.setSpan(android.text.style.StyleSpan(Typeface.BOLD), 0, title.length, 0)
            span.setSpan(android.text.style.ForegroundColorSpan(STUDIO_MUTED), title.length + 1, span.length, 0)
            span.setSpan(android.text.style.RelativeSizeSpan(0.9f), title.length + 1, span.length, 0)
            text = span
        }
        isAllCaps = false
        gravity = Gravity.START or Gravity.CENTER_VERTICAL
        setTextColor(Color.WHITE)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        letterSpacing = 0f
        minimumHeight = dp(if (detail.isBlank()) 56 else 84)
        minHeight = minimumHeight
        setPadding(dp(14), dp(12), dp(14), dp(12))
        background = RippleDrawable(
            ColorStateList.valueOf(0x2AFFFFFF),
            when {
                danger -> studioSurface(STUDIO_DANGER_SURFACE, STUDIO_DANGER)
                primary -> studioSurface(STUDIO_ACCENT_SURFACE, STUDIO_ACCENT)
                else -> studioSurface()
            },
            null,
        )
        setOnClickListener { onClick() }
    }

    fun centeredSetup(form: LinearLayout, maxWidthDp: Int = 640): FrameLayout {
        val maxWidth = dp(maxWidthDp)
        return object : FrameLayout(c) {
            init {
                addView(form, LayoutParams(
                    LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.CENTER_HORIZONTAL,
                ))
            }

            override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
                form.layoutParams.width = minOf(MeasureSpec.getSize(widthMeasureSpec), maxWidth)
                super.onMeasure(widthMeasureSpec, heightMeasureSpec)
            }
        }
    }

    fun full() = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(14) }

    companion object {
        val STUDIO_SURFACE = Color.rgb(28, 33, 44)
        val STUDIO_LINE = Color.rgb(73, 82, 102)
        val STUDIO_ACCENT = Color.rgb(135, 178, 255)
        val STUDIO_ACCENT_SURFACE = Color.rgb(36, 57, 88)
        val STUDIO_MUTED = Color.rgb(205, 217, 235)
        val STUDIO_DANGER = Color.rgb(255, 120, 120)
        val STUDIO_DANGER_SURFACE = Color.rgb(74, 30, 36)
        /** Live-camera indicator colour (Camera screen and launcher card). */
        val LIVE = Color.rgb(255, 90, 90)
        val BG = Color.rgb(16, 18, 24)
        val ACCENT = Color.rgb(37, 99, 235)
        val DANGER = Color.rgb(200, 50, 50)
        val BUTTON = Color.rgb(48, 54, 68)
        val FIELD = Color.rgb(36, 40, 52)
        val GOOD = Color.rgb(120, 230, 140)
        val NOTE = Color.rgb(255, 200, 110)
        val SOFT = Color.rgb(190, 190, 190)
        val CODE_COLOR = Color.rgb(0, 220, 255)
    }
}
