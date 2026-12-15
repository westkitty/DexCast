package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.net.InetAddress
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

class CastLifecycleTest {
    @Test fun peerCastStopsWhenTheViewerLeavesAndCancelsWhenItReturns() {
        assertEquals(CastLifecycle.Action.StopAfter(CastLifecycle.DROP_GRACE_MS), CastLifecycle.onViewerChanged(true, null, false))
        assertEquals(CastLifecycle.Action.CancelPendingStop, CastLifecycle.onViewerChanged(true, "SM-X910", true))
    }
    @Test fun macShareKeepsWaitingAfterADrop() {
        assertEquals(CastLifecycle.Action.None, CastLifecycle.onViewerChanged(false, null, false))
        assertEquals(CastLifecycle.Action.None, CastLifecycle.onStarted(false))
    }
    @Test fun peerCastNobodyJoinedStopsEventually() {
        assertEquals(CastLifecycle.Action.StopAfter(CastLifecycle.NO_VIEWER_MS), CastLifecycle.onStarted(true))
    }
    @Test fun stopFromThePeerViewerEndsNow() {
        assertEquals(CastLifecycle.Action.StopNow, CastLifecycle.onCastStop(true))
        assertEquals(CastLifecycle.Action.None, CastLifecycle.onCastStop(false))
        assertTrue(PeerStop.isStop(PeerStop.message()))
    }
}

class ReceiverGraceTest {
    @Test fun keepsAnsweringForAWhileAfterTheScreenCloses() {
        assertTrue(ReceiverPolicy.shouldRun(false, false, false, 10_000))
        assertFalse(ReceiverPolicy.shouldRun(false, false, false, ReceiverPolicy.SCREEN_GRACE_MS))
        assertFalse(ReceiverPolicy.shouldRun(false, false, false))   // never opened
    }
}

class AddressTest {
    private fun a(s: String) = InetAddress.getByName(s)

    @Test fun prefersIpv4OverLinkLocalIpv6() {
        val got = preferredLanAddress(listOf(a("fe80::1"), a("192.168.1.40")))
        assertEquals("192.168.1.40", got?.hostAddress)
        assertEquals(null, preferredLanAddress(emptyList()))
    }
    @Test fun typedAddressDefaultsToTheInvitePort() {
        assertEquals("192.168.1.23" to PeerDefaults.INVITE_PORT, HostAddress.parse("192.168.1.23", PeerDefaults.INVITE_PORT))
    }
}

class HomeMenuTest {
    @Test fun oneMainChoiceAndStopFirstWhenRunning() {
        val idle = HomeMenu.items(false, false)
        assertEquals(1, idle.count { it.primary })
        assertEquals(HomeMenu.Action.PHONE_TABLET, idle.first().action)
        val busy = HomeMenu.items(true, true)
        assertEquals(HomeMenu.Action.STOP_SHARING, busy[0].action)
        assertEquals(HomeMenu.Action.STOP_WATCHING, busy[1].action)
    }
}

/** The installed app must show exactly one icon. */
class SingleLauncherTest {
    @Test fun manifestHasExactlyOneLauncherEntry() {
        val f = listOf(File("src/main/AndroidManifest.xml"), File("app/src/main/AndroidManifest.xml")).first { it.exists() }
        val xml = f.readText()
        val launchers = Regex("<category android:name=\"android.intent.category.LAUNCHER\"").findAll(xml).count()
        // one in <queries> (looking up other apps' icons) + one for HomeActivity
        val inQueries = Regex("<queries>.*?</queries>", RegexOption.DOT_MATCHES_ALL).find(xml)?.value
            ?.let { q -> Regex("category.LAUNCHER").findAll(q).count() } ?: 0
        assertEquals(1, launchers - inQueries)
        assertFalse(xml.contains("activity-alias"))
    }
}

/** Receiver's Stop reaches the sender's real share server as a cast-stop (sender then ends capture). */
class CastStopEndToEndTest {
    private val loop = InetAddress.getLoopbackAddress()

    private fun connect(srv: ShareServer, peer: Boolean, welcome: CountDownLatch) =
        HostConnection(loop.hostAddress!!, srv.boundControlPort, "246802", "SM-G996U", 4096, 4096, 120, false,
            object : HostConnection.Listener {
                override fun onWelcome(w: Welcome) { welcome.countDown() }
                override fun onState(both: Boolean, stream: Int) {}
                override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {}
                override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) {}
                override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {}
            }, proto = Proto14.HELLO_PROTO, wake = false,
            helloExtras = if (peer) JSONObject().put(PeerDefaults.HELLO_PEER, true) else null, who = "SM-X910")

    private fun server(stopped: CountDownLatch) = ShareServer(PairingGate("246802"), object : ShareServer.Listener {
        override fun onInput(e: InputEvent) {}
        override fun onKeyframeRequested() {}
        override fun onViewerChanged(name: String?) {}
        override fun onCastStop() { stopped.countDown() }
    }, controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }

    @Test fun peerViewerStopEndsTheCast() {
        val stopped = CountDownLatch(1); val srv = server(stopped)
        try {
            val w = CountDownLatch(1); val c = connect(srv, true, w); c.start()
            assertTrue(w.await(5, TimeUnit.SECONDS))
            c.sendRaw(PeerStop.message())
            assertTrue(stopped.await(3, TimeUnit.SECONDS))
            c.close("done", ReconnectPolicy.Cause.USER)
        } finally { srv.stop() }
    }

    @Test fun aMacViewerCannotStopAPeerStyleCast() {
        val stopped = CountDownLatch(1); val srv = server(stopped)
        try {
            val w = CountDownLatch(1); val c = connect(srv, false, w); c.start()
            assertTrue(w.await(5, TimeUnit.SECONDS))
            c.sendRaw(PeerStop.message())
            assertFalse(stopped.await(700, TimeUnit.MILLISECONDS))
            c.close("done", ReconnectPolicy.Cause.USER)
        } finally { srv.stop() }
    }
}
