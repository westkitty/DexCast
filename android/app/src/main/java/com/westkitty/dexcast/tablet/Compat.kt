package com.westkitty.dexcast.tablet

import android.graphics.Point
import android.graphics.Rect
import android.os.Build
import android.view.WindowManager

/** Window bounds on API 30+, fallback to the real display size on older devices. */
fun WindowManager.screenBounds(): Rect {
    return if (Build.VERSION.SDK_INT >= 30) currentWindowMetrics.bounds
    else {
        val p = Point()
        @Suppress("DEPRECATION")
        defaultDisplay.getRealSize(p)
        Rect(0, 0, p.x, p.y)
    }
}
