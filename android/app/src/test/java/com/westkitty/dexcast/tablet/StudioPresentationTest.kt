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

    @Test fun screenAndCameraHaveTheirOwnStopWords() {
        assertEquals("Stop casting", StudioPresentation.stopShareLabel(false))
        assertEquals("Stop camera", StudioPresentation.stopShareLabel(true))
        assertEquals("Your screen is being shared too.", StudioPresentation.SCREEN_SHARED_TOO)
    }

    @Test fun castingABusyShareSaysItMoves() {
        assertEquals("Your camera is showing on Air. Casting it moves it to Tab.", StudioPresentation.movesFrom(true, " Air ", "Tab"))
        assertEquals("Your screen is showing on Air. Casting it moves it to Tab.", StudioPresentation.movesFrom(false, "Air", "Tab"))
        assertNull(StudioPresentation.movesFrom(true, null, "Tab"))
        assertNull(StudioPresentation.movesFrom(false, "  ", "Tab"))
    }

    @Test fun viewingDoesNotConflatePairingOrReconnectWithAFeed() {
        assertEquals("Pairing with Air", StudioPresentation.viewing(StudioPresentation.Watch.PAIRING, "Air"))
        assertEquals("Reconnecting to Air", StudioPresentation.viewing(StudioPresentation.Watch.RECONNECTING, "Air"))
        assertEquals("Viewing Air", StudioPresentation.viewing(StudioPresentation.Watch.VIEWING, "Air"))
        assertEquals("Lost connection to Air", StudioPresentation.viewing(StudioPresentation.Watch.LOST, "Air"))
    }

    @Test fun notificationsUseTheLauncherWords() {
        for (w in StudioPresentation.Watch.values()) if (w != StudioPresentation.Watch.OFF)
            assertEquals(StudioPresentation.viewing(w, "Air"), StudioPresentation.viewingNotice(w, "Air").first)
        assertEquals("Tap to reconnect", StudioPresentation.viewingNotice(StudioPresentation.Watch.LOST, "Air").second)
        assertEquals("Tap to type the code", StudioPresentation.viewingNotice(StudioPresentation.Watch.PAIRING, null).second)
        assertEquals("DexCast is ready to receive", StudioPresentation.viewingNotice(StudioPresentation.Watch.OFF, null).first)
        assertEquals("Casting screen to Air", StudioPresentation.castingNotice(" Air "))
        assertEquals("Casting this screen", StudioPresentation.castingNotice(null))
        assertEquals("Casting this screen", StudioPresentation.castingNotice("  "))
    }

    @Test fun outputIsIndependentOfDraftOrRecordingState() {
        assertEquals("Call output not reported", StudioPresentation.output(null, true, false, "", null))
        assertEquals("Draft preview · Privacy on · Recording",
            StudioPresentation.output(true, true, true, "Sending fresh frames", true))
        assertEquals("Call output paused", StudioPresentation.output(false, false, false, "Sending fresh frames", false))
    }
}
