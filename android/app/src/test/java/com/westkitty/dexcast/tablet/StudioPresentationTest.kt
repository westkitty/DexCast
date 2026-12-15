package com.westkitty.dexcast.tablet

import org.junit.Assert.*
import org.junit.Test

class StudioPresentationTest {
    @Test fun phoneAndLargeTextNeverForceTwoColumns() {
        assertFalse(StudioPresentation.twoColumns(390, 1f))
        assertFalse(StudioPresentation.twoColumns(800, 1.4f))
        assertTrue(StudioPresentation.twoColumns(800, 1f))
    }

    @Test fun waitingAndStoppedDontClaimLive() {
        assertEquals("Not casting", StudioPresentation.casting(false, true, true, "Air"))
        assertEquals("Camera ready · off", StudioPresentation.casting(true, true, false, "Air"))
        assertEquals("Camera live · Air", StudioPresentation.casting(true, true, true, "Air"))
        assertEquals("Screen sharing · waiting for a viewer", StudioPresentation.casting(true, false, false, null))
        assertEquals("Casting screen to Air", StudioPresentation.casting(true, false, false, "Air"))
    }

    @Test fun viewingDoesNotConflatePairingOrReconnectWithAFeed() {
        assertEquals("Pairing with Air", StudioPresentation.viewing(StudioPresentation.Watch.PAIRING, "Air"))
        assertEquals("Reconnecting to Air", StudioPresentation.viewing(StudioPresentation.Watch.RECONNECTING, "Air"))
        assertEquals("Viewing Air", StudioPresentation.viewing(StudioPresentation.Watch.VIEWING, "Air"))
    }

    @Test fun outputIsIndependentOfDraftOrRecordingState() {
        assertEquals("Call output not reported", StudioPresentation.output(null, true, false, "", null))
        assertEquals("Draft preview · Privacy on · Recording",
            StudioPresentation.output(true, true, true, "Sending fresh frames", true))
        assertEquals("Call output paused", StudioPresentation.output(false, false, false, "Sending fresh frames", false))
    }
}
