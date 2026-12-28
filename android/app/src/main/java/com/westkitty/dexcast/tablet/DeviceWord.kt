package com.westkitty.dexcast.tablet

import android.content.Context

/** "tablet" or "phone", so text never calls a phone a tablet. */
object DeviceWord {
    fun forWidth(smallestWidthDp: Int) = if (smallestWidthDp >= 600) "tablet" else "phone"
    fun of(c: Context) = forWidth(c.resources.configuration.smallestScreenWidthDp)
}
