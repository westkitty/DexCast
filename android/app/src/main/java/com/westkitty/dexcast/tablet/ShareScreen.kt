package com.westkitty.dexcast.tablet

/** What the sharing page says. Kept free of Android classes so it can be tested. */
object ShareScreen {
    fun status(running: Boolean, status: String): String =
        if (!running && (status.isBlank() || status == "Stopped")) "Not sharing" else status

    fun button(running: Boolean, endedByAndroid: Boolean): String = when {
        running -> "Stop sharing"
        endedByAndroid -> "Share again"
        else -> "Start sharing"
    }

    /** The code only helps while sharing to a Mac that isn't paired yet. */
    fun showCode(running: Boolean, paired: Boolean) = running && !paired
}
