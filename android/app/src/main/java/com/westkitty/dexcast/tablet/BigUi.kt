package com.westkitty.dexcast.tablet

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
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
    fun bigButton(t: String, color: Int = ACCENT, onClick: () -> Unit) = Button(c).apply {
        text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 26f)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        background = rounded(color); minHeight = dp(96); setPadding(dp(20), dp(16), dp(20), dp(16))
        setOnClickListener { onClick() }
    }
    fun smallButton(t: String, onClick: () -> Unit) = Button(c).apply {
        text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        background = rounded(BUTTON); minHeight = dp(64); setPadding(dp(16), dp(8), dp(16), dp(8))
        setOnClickListener { onClick() }
    }
    fun centeredSetup(form: LinearLayout): FrameLayout {
        val maxWidth = dp(640)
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
