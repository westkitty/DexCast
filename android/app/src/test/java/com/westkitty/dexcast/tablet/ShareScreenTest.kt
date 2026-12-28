package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ShareScreenTest {
    @Test fun idleReadsAsNotSharing() {
        assertEquals("Not sharing", ShareScreen.status(false, "Stopped"))
        assertEquals("Not sharing", ShareScreen.status(false, ""))
    }

    @Test fun anEndReasonStaysVisible() {
        val why = "Android ended sharing. Tap Share again to continue."
        assertEquals(why, ShareScreen.status(false, why))
        assertEquals("Share again", ShareScreen.button(running = false, endedByAndroid = true))
    }

    @Test fun oneButtonStartsAndStops() {
        assertEquals("Start sharing", ShareScreen.button(running = false, endedByAndroid = false))
        assertEquals("Stop sharing", ShareScreen.button(running = true, endedByAndroid = true))
    }

    @Test fun codeShowsOnlyWhenItIsNeeded() {
        assertTrue(ShareScreen.showCode(running = true, paired = false))
        assertFalse(ShareScreen.showCode(running = true, paired = true))
        assertFalse(ShareScreen.showCode(running = false, paired = false))
    }

    @Test fun aPhoneIsNotCalledATablet() {
        assertEquals("phone", DeviceWord.forWidth(411))
        assertEquals("tablet", DeviceWord.forWidth(600))
    }
}
