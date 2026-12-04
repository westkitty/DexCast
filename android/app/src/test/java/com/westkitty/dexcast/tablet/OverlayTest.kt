package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class OverlayTest {
    @Test fun qualityCyclesAutoThenPresetsAndBack() {
        var q: QualityPreset? = null
        val seen = mutableListOf<QualityPreset?>()
        repeat(5) { q = OverlayLogic.nextQuality(q); seen += q }
        assertEquals(listOf(QualityPreset.SHARP, QualityPreset.BALANCED, QualityPreset.FAST, null, QualityPreset.SHARP), seen)
    }

    @Test fun autoIsTheDefaultLabel() {
        assertEquals("Quality: Auto", OverlayLogic.qualityLabel(null))
        assertEquals("Quality: Faster", OverlayLogic.qualityLabel(QualityPreset.FAST))
        assertNull(OverlayLogic.QUALITY_CYCLE.first())
    }

    @Test fun tapVersusDrag() {
        assertTrue(OverlayLogic.isTap(3f, -4f, 8f))
        assertTrue(OverlayLogic.isTap(8f, 8f, 8f))
        assertFalse(OverlayLogic.isTap(9f, 0f, 8f))
        assertFalse(OverlayLogic.isTap(0f, -30f, 8f))
    }

    @Test fun toolbarStaysOnScreen() {
        assertEquals(0 to 0, OverlayLogic.clamp(-50, -10, 200, 60, 2960, 1848))
        assertEquals(2760 to 1788, OverlayLogic.clamp(5000, 5000, 200, 60, 2960, 1848))
        assertEquals(100 to 200, OverlayLogic.clamp(100, 200, 200, 60, 2960, 1848))
        // A toolbar wider than the screen pins to the left edge instead of going negative.
        assertEquals(0 to 0, OverlayLogic.clamp(40, 0, 4000, 60, 2960, 1848))
    }
}
