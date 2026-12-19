package com.westkitty.dexcast.tablet

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.view.animation.DecelerateInterpolator
import android.widget.Button

/** Local settings only. Appearance does not change the stream or require recreating an activity. */
internal enum class StudioAppearance(val title: String) {
    SYSTEM("System"), DARK("Dark"), CLOUDY("Cloudy"), EMBER("Ember");

    data class Palette(val base: Int, val raised: Int, val ink: Int, val line: Int, val accent: Int)
    fun palette(context: Context): Palette = when (this) {
        SYSTEM -> if ((context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES) DARK.palette(context)
            else Palette(0xFFEDF4FC.toInt(), 0xFFDFEAF6.toInt(), 0xFF142940.toInt(),
                0xFF667E97.toInt(), 0x48245397)
        DARK -> Palette(0xFF202833.toInt(), 0xFF34445A.toInt(), Color.WHITE, 0xFF8298B2.toInt(), 0x60AACBFF)
        CLOUDY -> Palette(0xFF253B54.toInt(), 0xFF456382.toInt(), Color.WHITE, 0xFFC1DCF6.toInt(), 0x80CEDFFF.toInt())
        EMBER -> Palette(0xFF392826.toInt(), 0xFF563730.toInt(), Color.WHITE, 0xFFD8A18B.toInt(), 0x72FFAC8D)
    }

    companion object {
        private const val KEY = "studioAppearance"
        fun current(context: Context): StudioAppearance {
            val raw = context.getSharedPreferences("dexcast", Context.MODE_PRIVATE).getString(KEY, null)
            return entries.firstOrNull { it.name == raw } ?: SYSTEM
        }
        fun save(context: Context, choice: StudioAppearance) {
            context.getSharedPreferences("dexcast", Context.MODE_PRIVATE).edit().putString(KEY, choice.name).apply()
        }
    }
}

/** The feedback is painted in this button, never in the decoded video surface. */
internal class StudioPressButton(context: Context) : Button(context) {
    private var painter = Paint(Paint.ANTI_ALIAS_FLAG)
    private var puff: ValueAnimator? = null
    private var progress = 1f
    private var cloudy = false

    fun useGlass(danger: Boolean = false) {
        val theme = StudioAppearance.current(context)
        val palette = theme.palette(context)
        cloudy = theme == StudioAppearance.CLOUDY && !danger
        setTextColor(if (danger) Color.WHITE else palette.ink)
        val density = resources.displayMetrics.density
        val surface = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,
            if (danger) intArrayOf(0xFF843842.toInt(), 0xFF532630.toInt()) else intArrayOf(palette.raised, palette.base)
        ).apply {
            cornerRadius = 14f * density
            setStroke(density.toInt().coerceAtLeast(1), if (danger) 0xFFFFA6AD.toInt() else palette.line)
        }
        val ripple = if (danger) 0x56FFFFFF else palette.accent
        background = RippleDrawable(ColorStateList(
            arrayOf(intArrayOf(android.R.attr.state_focused), intArrayOf()),
            intArrayOf(ripple, ripple)), surface, null)
    }

    override fun performClick(): Boolean {
        if (isEnabled && cloudy && ValueAnimator.areAnimatorsEnabled()) {
            puff?.cancel()
            puff = ValueAnimator.ofFloat(0f, 1f).apply {
                duration = 280L
                interpolator = DecelerateInterpolator()
                addUpdateListener { progress = it.animatedValue as Float; invalidate() }
                start()
            }
        }
        return super.performClick()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (progress >= 1f || !cloudy) return
        val dp = resources.displayMetrics.density
        val x = width - 18f * dp + 5f * dp * progress
        val y = (13f - 7f * progress) * dp
        val r = (3f + 2f * progress) * dp
        painter.color = Color.WHITE
        painter.alpha = (160 * (1f - progress)).toInt()
        canvas.drawCircle(x - r, y + r / 3, r * .8f, painter)
        canvas.drawCircle(x, y, r, painter)
        canvas.drawCircle(x + r, y + r / 3, r * .8f, painter)
    }

    override fun onDetachedFromWindow() {
        puff?.cancel()
        puff = null
        progress = 1f
        super.onDetachedFromWindow()
    }
}
