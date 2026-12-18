package com.westkitty.dexcast.tablet

import kotlin.math.abs
import kotlin.math.hypot

/**
 * The four primary DexCast device roles arranged like a compass around the central knob.
 * Top = mirror MacBook screen, Right = cast to MacBook,
 * Bottom = webcam for MacBook, Left = webcam mixer.
 */
enum class DeviceRole(
    val labelLines: List<String>,
    val contentDescription: String,
    val homeAction: HomeMenu.Action,
) {
    MIRROR_MACBOOK(
        labelLines = listOf("mirror", "MacBook", "screen"),
        contentDescription = "Mirror MacBook screen",
        homeAction = HomeMenu.Action.MAC_VIEWER,
    ),
    CAST_TO_MACBOOK(
        labelLines = listOf("cast to", "MacBook"),
        contentDescription = "Cast to MacBook",
        homeAction = HomeMenu.Action.SHARE_TO_MAC,
    ),
    WEBCAM_FOR_MACBOOK(
        labelLines = listOf("webcam", "for", "MacBook"),
        contentDescription = "Webcam for MacBook",
        homeAction = HomeMenu.Action.CAMERA,
    ),
    WEBCAM_MIXER(
        labelLines = listOf("webcam", "mixer"),
        contentDescription = "Webcam mixer",
        homeAction = HomeMenu.Action.MAC_VIEWER,
    ),
}

/** Pure formatting for the device's own friendly label and the target MacBook label. */
object DeviceLabelFormatter {
    private val knownSamsungModels: List<Pair<String, String>> = listOf(
        "SM-X920" to "Galaxy Tab S10 Ultra",
        "SM-X926" to "Galaxy Tab S10 Ultra",
        "SM-X910" to "Galaxy Tab S9 Ultra",
        "SM-X916" to "Galaxy Tab S9 Ultra",
        "SM-X918" to "Galaxy Tab S9 Ultra",
        "SM-X810" to "Galaxy Tab S9+",
        "SM-X816" to "Galaxy Tab S9+",
        "SM-X710" to "Galaxy Tab S9",
        "SM-X716" to "Galaxy Tab S9",
        "SM-X900" to "Galaxy Tab S8 Ultra",
        "SM-X906" to "Galaxy Tab S8 Ultra",
        "SM-G998" to "Galaxy S21 Ultra",
        "SM-G996" to "Galaxy S21+",
        "SM-G991" to "Galaxy S21",
        "SM-S908" to "Galaxy S22 Ultra",
        "SM-S918" to "Galaxy S23 Ultra",
        "SM-S928" to "Galaxy S24 Ultra",
        "SM-S938" to "Galaxy S25 Ultra",
    )

    fun friendlyModelName(
        model: String?,
        manufacturer: String? = null,
        customName: String? = null,
    ): String {
        val custom = customName?.trim().orEmpty()
        if (custom.isNotEmpty()) return custom
        val rawModel = model?.trim().orEmpty()
        if (rawModel.isEmpty()) return "Android device"
        val upper = rawModel.uppercase()
        for ((prefix, friendly) in knownSamsungModels) {
            if (upper.startsWith(prefix)) return friendly
        }
        val mfg = manufacturer?.trim().orEmpty()
        if (mfg.isNotEmpty() && !rawModel.startsWith(mfg, ignoreCase = true) && !mfg.equals("unknown", ignoreCase = true)) {
            val titledMfg = mfg.replaceFirstChar { if (it.isLowerCase()) it.titlecase() else it.toString() }
            return "$titledMfg $rawModel"
        }
        return rawModel
    }

    fun formatMacTarget(discovered: List<Pair<String, String>>, savedHost: String?): String {
        if (discovered.isNotEmpty()) {
            val firstName = discovered.first().first
                .removeSuffix("._dexmirror._tcp.")
                .removeSuffix("._dexmirror._tcp")
                .trim()
                .ifEmpty { "MacBook" }
            return if (discovered.size == 1) firstName else "$firstName (+${discovered.size - 1})"
        }
        val host = savedHost?.trim().orEmpty()
        if (host.isNotEmpty()) return "MacBook ($host)"
        return "Searching for MacBook…"
    }
}

/** Pure geometry and gesture classification for the 4-way radial role knob (JVM unit tested). */
object RadialRoleKnobGeometry {
    /**
     * Classifies a drag delta (dx, dy) from the hub center into one of the four compass roles,
     * or null when inside the center dead-zone.
     */
    fun classifyDirection(dx: Float, dy: Float, deadZonePx: Float): DeviceRole? {
        val dist = hypot(dx.toDouble(), dy.toDouble()).toFloat()
        if (dist < deadZonePx || dist == 0f) return null
        return if (abs(dx) >= abs(dy)) {
            if (dx >= 0f) DeviceRole.CAST_TO_MACBOOK else DeviceRole.WEBCAM_MIXER
        } else {
            if (dy < 0f) DeviceRole.MIRROR_MACBOOK else DeviceRole.WEBCAM_FOR_MACBOOK
        }
    }

    /** Normalized 0..1 progress from center toward the trigger threshold. */
    fun dragProgress(dx: Float, dy: Float, triggerRadiusPx: Float): Float {
        if (triggerRadiusPx <= 0f) return 0f
        val dist = hypot(dx.toDouble(), dy.toDouble()).toFloat()
        return (dist / triggerRadiusPx).coerceIn(0f, 1f)
    }

    /** Returns the committed role if the knob was released at or past the trigger radius, else null. */
    fun resolveRelease(dx: Float, dy: Float, triggerRadiusPx: Float): DeviceRole? {
        if (triggerRadiusPx <= 0f) return null
        val dist = hypot(dx.toDouble(), dy.toDouble()).toFloat()
        if (dist < triggerRadiusPx) return null
        return classifyDirection(dx, dy, 0f)
    }

    /** Clamps a drag vector smoothly inside a circle of radius maxTravelPx. */
    fun clampKnobOffset(dx: Float, dy: Float, maxTravelPx: Float): Pair<Float, Float> {
        if (maxTravelPx <= 0f) return 0f to 0f
        val dist = hypot(dx.toDouble(), dy.toDouble()).toFloat()
        if (dist <= maxTravelPx || dist == 0f) return dx to dy
        val scale = maxTravelPx / dist
        return (dx * scale) to (dy * scale)
    }

    /** Center offset (dx, dy) of each compass pad relative to the hub center. */
    fun padCenterOffset(role: DeviceRole, padDistancePx: Float): Pair<Float, Float> = when (role) {
        DeviceRole.MIRROR_MACBOOK -> 0f to -padDistancePx
        DeviceRole.CAST_TO_MACBOOK -> padDistancePx to 0f
        DeviceRole.WEBCAM_FOR_MACBOOK -> 0f to padDistancePx
        DeviceRole.WEBCAM_MIXER -> -padDistancePx to 0f
    }

    /** Hit-tests a tap point (x, y) against all 4 role pads for single-tap fallback. */
    fun hitTestPad(
        x: Float,
        y: Float,
        cx: Float,
        cy: Float,
        padDistancePx: Float,
        padHalfW: Float,
        padHalfH: Float,
    ): DeviceRole? {
        for (role in DeviceRole.entries) {
            val (ox, oy) = padCenterOffset(role, padDistancePx)
            val px = cx + ox
            val py = cy + oy
            if (x >= px - padHalfW && x <= px + padHalfW && y >= py - padHalfH && y <= py + padHalfH) {
                return role
            }
        }
        return null
    }
}
