package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.InputStream

/** The screen and the camera shared at the same time. */
class ShareStateTest {
    private class Link(override val peerName: String, override val secondary: Boolean) : PeerLink {
        override val peerFeatures = emptySet<String>()
        override fun send(o: JSONObject) = true
        override fun sendFile(name: String, size: Long, open: () -> InputStream) = false
    }

    @After fun clear() { PeerBus.handler = null; PeerBus.link?.let(PeerBus::detach) }

    @Test fun eachShareKeepsItsOwnState() {
        val screen = ShareState(); val cam = ShareState()
        cam.running = true; cam.cameraOn = true; cam.status = "Camera on"; cam.muted = true
        assertFalse(screen.running); assertFalse(screen.cameraOn); assertFalse(screen.muted)
        assertEquals("Stopped", screen.status)
    }

    @Test fun cameraViewerNeverTakesOverOrEndsTheScreenViewersLink() {
        val screen = Link("tablet", false); val cam = Link("mixer", true)
        PeerBus.attach(screen); PeerBus.attach(cam)
        assertSame(screen, PeerBus.link)
        PeerBus.detach(cam)
        assertSame(screen, PeerBus.link)
        PeerBus.detach(screen)
        assertNull(PeerBus.link)
    }

    @Test fun cameraLinkWaitsWhileAScreenIsWatchedThenComesBack() {
        val seen = ArrayList<String>()
        PeerBus.handler = object : PeerBus.Handler {
            override fun onAttached(link: PeerLink) { seen += "+" + link.peerName }
            override fun onDetached(link: PeerLink) { seen += "-" + link.peerName }
        }
        val screen = Link("tablet", false); val cam = Link("mixer", true)
        PeerBus.attach(cam); PeerBus.attach(screen)
        assertSame(screen, PeerBus.link)
        PeerBus.detach(screen)
        assertSame(cam, PeerBus.link)
        assertEquals(listOf("+mixer", "+tablet", "-tablet", "+mixer"), seen)
    }

    @Test fun pairingThroughOneShareSurvivesPairingThroughTheOther() {
        val trust = DeviceTrust()   // both servers hold this one object
        val viaScreen = trust.accept(null, "111111", PairingGate("111111"), 0) as DeviceTrust.Result.Accepted
        val viaCamera = trust.accept(null, "222222", PairingGate("222222"), 0) as DeviceTrust.Result.Accepted
        assertEquals(listOf(viaScreen.token, viaCamera.token), DeviceTrust.decode(trust.stored))
        trust.restore(DeviceToken.generate())   // the other share starting must not replace the list
        assertEquals(2, DeviceTrust.decode(trust.stored).size)
        trust.forget()
        assertTrue(trust.accept(viaScreen.token, null, PairingGate("333333"), 0) is DeviceTrust.Result.UnknownDevice)
    }

    @Test fun savedViewersLoadIntoAnEmptyList() {
        val saved = DeviceToken.generate()
        val trust = DeviceTrust(); trust.restore(saved)
        assertNotNull(trust.stored)
        assertEquals(saved, trust.token)
    }
}
