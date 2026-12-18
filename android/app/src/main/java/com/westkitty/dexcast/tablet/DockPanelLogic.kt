package com.westkitty.dexcast.tablet

/** v0.9.7: pure layout rules for the draggable blue "DexCast controls" panel that now also holds the mixer controls. */
internal object DockPanelLogic {
    /** Keep [pos] so a panel of [size] stays fully inside a screen of [parent]; pinned to 0 if it is bigger than the screen. */
    fun clamp(pos: Float, parent: Float, size: Float): Float =
        pos.coerceIn(0f, (parent - size).coerceAtLeast(0f))

    /** The mixer section shows only while the blue panel is open and the Mac reports mixer state. */
    fun showMixerSection(hasMixerState: Boolean, panelOpen: Boolean): Boolean = hasMixerState && panelOpen

    /** Tallest the open panel body may be: the screen minus the blue pill, its gap and a small margin, never below [minPx]. */
    fun bodyMaxHeight(rootHeight: Int, handleHeight: Int, gapPx: Int, marginPx: Int, minPx: Int = 0): Int =
        (rootHeight - handleHeight - gapPx - 2 * marginPx).coerceAtLeast(minPx.coerceAtLeast(1))
}

/** A vertical ScrollView that never grows past [maxHeightPx] (so the unified panel stays on screen and scrolls instead). */
internal class MaxHeightScrollView(context: android.content.Context) : android.widget.ScrollView(context) {
    var maxHeightPx: Int = Int.MAX_VALUE

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val spec = if (maxHeightPx == Int.MAX_VALUE) heightMeasureSpec else {
            val mode = MeasureSpec.getMode(heightMeasureSpec)
            val size = MeasureSpec.getSize(heightMeasureSpec)
            val limit = if (mode == MeasureSpec.UNSPECIFIED) maxHeightPx else minOf(size, maxHeightPx)
            MeasureSpec.makeMeasureSpec(limit, MeasureSpec.AT_MOST)
        }
        super.onMeasure(widthMeasureSpec, spec)
    }
}
