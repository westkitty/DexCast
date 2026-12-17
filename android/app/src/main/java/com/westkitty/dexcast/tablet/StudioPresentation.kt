package com.westkitty.dexcast.tablet

/** Display policy only: don't infer that a call is live from a connected device or a command tap. */
internal object StudioPresentation {
    fun twoColumns(widthDp: Int, fontScale: Float) = widthDp >= 680 && fontScale <= 1.25f

    enum class Watch { OFF, PAIRING, CONNECTING, VIEWING, RECONNECTING }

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
        }
    }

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
