package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import kotlin.math.hypot

class RadialRoleKnobTest {
    @Test fun classifyDirectionMatchesAllFourCompassRoles() {
        assertEquals(DeviceRole.MIRROR_MACBOOK, RadialRoleKnobGeometry.classifyDirection(0f, -80f, 20f))
        assertEquals(DeviceRole.CAST_TO_MACBOOK, RadialRoleKnobGeometry.classifyDirection(90f, 10f, 20f))
        assertEquals(DeviceRole.WEBCAM_FOR_MACBOOK, RadialRoleKnobGeometry.classifyDirection(-15f, 85f, 20f))
        assertEquals(DeviceRole.WEBCAM_MIXER, RadialRoleKnobGeometry.classifyDirection(-95f, -20f, 20f))
    }

    @Test fun classifyDirectionReturnsNullInsideDeadZone() {
        assertNull(RadialRoleKnobGeometry.classifyDirection(0f, 0f, 20f))
        assertNull(RadialRoleKnobGeometry.classifyDirection(10f, -10f, 20f))
    }

    @Test fun resolveReleaseRequiresCrossingTriggerRadius() {
        assertNull(RadialRoleKnobGeometry.resolveRelease(50f, 0f, 100f))
        assertNull(RadialRoleKnobGeometry.resolveRelease(0f, -99.5f, 100f))
        assertEquals(DeviceRole.CAST_TO_MACBOOK, RadialRoleKnobGeometry.resolveRelease(100f, 0f, 100f))
        assertEquals(DeviceRole.MIRROR_MACBOOK, RadialRoleKnobGeometry.resolveRelease(0f, -120f, 100f))
        assertEquals(DeviceRole.WEBCAM_FOR_MACBOOK, RadialRoleKnobGeometry.resolveRelease(5f, 110f, 100f))
        assertEquals(DeviceRole.WEBCAM_MIXER, RadialRoleKnobGeometry.resolveRelease(-105f, 12f, 100f))
    }

    @Test fun dragProgressClampsBetweenZeroAndOne() {
        assertEquals(0f, RadialRoleKnobGeometry.dragProgress(0f, 0f, 100f), 0.001f)
        assertEquals(0.5f, RadialRoleKnobGeometry.dragProgress(50f, 0f, 100f), 0.001f)
        assertEquals(1f, RadialRoleKnobGeometry.dragProgress(0f, 180f, 100f), 0.001f)
        assertEquals(0f, RadialRoleKnobGeometry.dragProgress(50f, 50f, 0f), 0.001f)
    }

    @Test fun clampKnobOffsetCapsTravelRadiusPreservingDirection() {
        val (insideX, insideY) = RadialRoleKnobGeometry.clampKnobOffset(30f, -40f, 100f)
        assertEquals(30f, insideX, 0.001f)
        assertEquals(-40f, insideY, 0.001f)

        val (clampedX, clampedY) = RadialRoleKnobGeometry.clampKnobOffset(300f, -400f, 100f)
        assertEquals(100f, hypot(clampedX.toDouble(), clampedY.toDouble()).toFloat(), 0.01f)
        assertEquals(60f, clampedX, 0.01f)
        assertEquals(-80f, clampedY, 0.01f)
    }

    @Test fun hitTestPadFindsEachRoleAndIgnoresCenter() {
        val cx = 500f
        val cy = 500f
        val dist = 200f
        val hw = 90f
        val hh = 70f
        assertNull(RadialRoleKnobGeometry.hitTestPad(cx, cy, cx, cy, dist, hw, hh))
        assertEquals(DeviceRole.MIRROR_MACBOOK, RadialRoleKnobGeometry.hitTestPad(cx, cy - dist, cx, cy, dist, hw, hh))
        assertEquals(DeviceRole.CAST_TO_MACBOOK, RadialRoleKnobGeometry.hitTestPad(cx + dist, cy, cx, cy, dist, hw, hh))
        assertEquals(DeviceRole.WEBCAM_FOR_MACBOOK, RadialRoleKnobGeometry.hitTestPad(cx, cy + dist, cx, cy, dist, hw, hh))
        assertEquals(DeviceRole.WEBCAM_MIXER, RadialRoleKnobGeometry.hitTestPad(cx - dist, cy, cx, cy, dist, hw, hh))
    }

    @Test fun roleLabelsAndHomeActionsMatchDesign() {
        assertEquals("mirror MacBook screen", DeviceRole.MIRROR_MACBOOK.labelLines.joinToString(" "))
        assertEquals("cast to MacBook", DeviceRole.CAST_TO_MACBOOK.labelLines.joinToString(" "))
        assertEquals("webcam for MacBook", DeviceRole.WEBCAM_FOR_MACBOOK.labelLines.joinToString(" "))
        assertEquals("webcam mixer", DeviceRole.WEBCAM_MIXER.labelLines.joinToString(" "))
        assertEquals(HomeMenu.Action.MAC_VIEWER, DeviceRole.MIRROR_MACBOOK.homeAction)
        assertEquals(HomeMenu.Action.SHARE_TO_MAC, DeviceRole.CAST_TO_MACBOOK.homeAction)
        assertEquals(HomeMenu.Action.CAMERA, DeviceRole.WEBCAM_FOR_MACBOOK.homeAction)
        assertEquals(HomeMenu.Action.MAC_VIEWER, DeviceRole.WEBCAM_MIXER.homeAction)
    }

    @Test fun deviceLabelFormatterMapsKnownModelsAndCustomNames() {
        assertEquals("Galaxy S21+", DeviceLabelFormatter.friendlyModelName("SM-G996U", "samsung"))
        assertEquals("Galaxy Tab S9 Ultra", DeviceLabelFormatter.friendlyModelName("SM-X910", "samsung"))
        assertEquals("Andrew's Studio Tab", DeviceLabelFormatter.friendlyModelName("SM-X910", "samsung", "  Andrew's Studio Tab "))
        assertEquals("Google Pixel 9", DeviceLabelFormatter.friendlyModelName("Pixel 9", "google"))
        assertEquals("Android device", DeviceLabelFormatter.friendlyModelName("", null))
    }

    @Test fun formatMacTargetUsesDiscoveredOrSavedHost() {
        assertEquals(
            "MacBook Air",
            DeviceLabelFormatter.formatMacTarget(listOf("MacBook Air._dexmirror._tcp." to "192.168.1.10:5555"), null),
        )
        assertEquals(
            "MacBook Air (+1)",
            DeviceLabelFormatter.formatMacTarget(
                listOf("MacBook Air" to "192.168.1.10:5555", "Big Mac" to "192.168.1.11:5555"),
                null,
            ),
        )
        assertEquals("MacBook (192.168.1.10)", DeviceLabelFormatter.formatMacTarget(emptyList(), "192.168.1.10"))
        assertEquals("Searching for MacBook…", DeviceLabelFormatter.formatMacTarget(emptyList(), ""))
    }
}
