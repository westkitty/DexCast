package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DockPanelLogicTest {
    @Test fun clampKeepsPanelInsideScreen() {
        assertEquals(0f, DockPanelLogic.clamp(-40f, 1000f, 300f))
        assertEquals(700f, DockPanelLogic.clamp(900f, 1000f, 300f))
        assertEquals(250f, DockPanelLogic.clamp(250f, 1000f, 300f))
    }

    @Test fun clampPinsOversizedPanelToTopLeft() {
        assertEquals(0f, DockPanelLogic.clamp(120f, 300f, 500f))
    }

    @Test fun panelGrownByMixerControlsIsPulledBackOnScreen() {
        // Collapsed pill parked near the bottom; opening adds the mixer section and makes the panel taller.
        val parkedY = 520f
        assertEquals(parkedY, DockPanelLogic.clamp(parkedY, 600f, 60f))
        assertEquals(300f, DockPanelLogic.clamp(parkedY, 600f, 300f))
    }

    @Test fun mixerSectionOnlyShowsInsideOpenPanel() {
        assertTrue(DockPanelLogic.showMixerSection(hasMixerState = true, panelOpen = true))
        assertFalse(DockPanelLogic.showMixerSection(hasMixerState = true, panelOpen = false))
        assertFalse(DockPanelLogic.showMixerSection(hasMixerState = false, panelOpen = true))
        assertFalse(DockPanelLogic.showMixerSection(hasMixerState = false, panelOpen = false))
    }

    @Test fun bodyMaxHeightLeavesRoomForPillAndMargins() {
        assertEquals(600 - 48 - 6 - 16, DockPanelLogic.bodyMaxHeight(600, 48, 6, 8))
        assertEquals(1, DockPanelLogic.bodyMaxHeight(20, 48, 6, 8))
    }
}
