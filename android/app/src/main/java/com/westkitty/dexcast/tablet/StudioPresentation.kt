package com.westkitty.dexcast.tablet

/** Display policy only: don't infer that a call is live from a connected device or a command tap. */
internal object StudioPresentation {
    fun twoColumns(widthDp: Int, fontScale: Float) = widthDp >= 680 && fontScale <= 1.25f

    enum class Watch { OFF, PAIRING, CONNECTING, VIEWING, RECONNECTING, LOST }

    fun casting(sharing: Boolean, camera: Boolean, live: Boolean, destination: String?): String {
        val name = destination?.trim()?.takeIf { it.isNotEmpty() }
        return when {
            !sharing -> "Not casting"
            camera && !live -> "Camera ready · off"
            camera -> name?.let { "Camera live · $it" } ?: "Camera live"
            name != null -> "Casting screen to $name"
            else -> "Screen sharing · waiting for a viewer"
        }
    }

    fun viewing(state: Watch, source: String?): String {
        val name = source?.takeIf { it.isNotBlank() } ?: "device"
        return when (state) {
            Watch.OFF -> "Not viewing"
            Watch.PAIRING -> "Pairing with $name"
            Watch.CONNECTING -> "Connecting to $name"
            Watch.VIEWING -> "Viewing $name"
            Watch.RECONNECTING -> "Reconnecting to $name"
            Watch.LOST -> "Lost connection to $name"
        }
    }

    /** Title and detail for the receive notification; same words as the launcher's Current activity card. */
    fun viewingNotice(state: Watch, source: String?): Pair<String, String> = when (state) {
        Watch.OFF -> "DexCast is ready to receive" to "Your phone or tablet can cast here"
        Watch.PAIRING -> viewing(state, source) to "Tap to type the code"
        Watch.CONNECTING, Watch.VIEWING, Watch.RECONNECTING -> viewing(state, source) to "Tap to open"
        Watch.LOST -> viewing(state, source) to "Tap to reconnect"
    }

    /** Title for the screen-sharing notification. Never claims a viewer it doesn't know about. */
    fun castingNotice(viewer: String?): String =
        viewer?.trim()?.takeIf { it.isNotEmpty() }?.let { "Casting screen to $it" } ?: "Casting this screen"

    const val STOP_CASTING = "Stop casting"
    const val STOP_VIEWING = "Stop viewing"
    const val STOP_CAMERA = "Stop camera"
    /** Camera screen: the screen share is separate and keeps going. */
    const val SCREEN_SHARED_TOO = "Your screen is being shared too."
    const val SEND_CLIPBOARD = "Send clipboard"
    const val RECORD = "Record"

    /** Phone and tablet: one share has one viewer, so say when casting it here takes it from another one. */
    fun movesFrom(camera: Boolean, viewer: String?, target: String): String? {
        val name = viewer?.trim()?.takeIf { it.isNotEmpty() } ?: return null
        val what = if (camera) "camera" else "screen"
        return "Your $what is showing on $name. Casting it moves it to $target."
    }

    /** The home card's stop button: the same words as the Camera screen and its notification. */
    fun stopShareLabel(camera: Boolean): String = if (camera) STOP_CAMERA else STOP_CASTING

    /**
     * Third action on the screen-sharing notification. While anyone watches (the Mac viewer or a phone/tablet)
     * it is "Send clipboard"; with nobody watching there is nowhere to send it, so it stays "Record".
     */
    fun shareThirdAction(viewer: String?): String =
        if (viewer?.trim().isNullOrEmpty()) RECORD else SEND_CLIPBOARD

    fun output(privacy: Boolean?, enabled: Boolean?, preview: Boolean, reported: String?, recording: Boolean?): String {
        val destination = when {
            enabled == false -> "Call output paused"
            privacy == true -> "Privacy on"
            !reported.isNullOrBlank() -> reported
            else -> "Call output not reported"
        }
        val mode = if (preview) "Draft preview · " else ""
        return mode + destination + if (recording == true) " · Recording" else ""
    }
}
