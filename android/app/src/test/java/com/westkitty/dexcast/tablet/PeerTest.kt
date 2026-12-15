package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.DataInputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** v6 (protocol 1.5) Phone and tablet: invite messages, receiver token book, touch mapping. */
class PeerProtocolTest {
    private val id = "0123456789abcdef0123456789abcdef"

    @Test fun inviteRoundTripsAndRejectsJunk() {
        val inv = PeerInvite(id, "SM-G991U", 47110)
        assertEquals(inv, PeerInvite.parse(JSONObject(inv.encode().toString())))
        assertNull(PeerInvite.parse(JSONObject("""{"type":"hello","id":"$id","name":"x","port":1}""")))
        assertNull(PeerInvite.parse(inv.encode().put("id", "NOT VALID!")))
        assertNull(PeerInvite.parse(inv.encode().put("id", "short")))
        assertNull(PeerInvite.parse(inv.encode().put("port", 0)))
        assertNull(PeerInvite.parse(inv.encode().put("port", 70000)))
        assertNull(PeerInvite.parse(inv.encode().put("name", "   ")))
        assertNull(PeerInvite.parse(inv.encode().remove("port").let { inv.encode().apply { remove("port") } }))
        // Names are cleaned: control characters dropped, capped at 64.
        assertEquals("Tab", PeerInvite.parse(inv.encode().put("name", "\u0007Tab\n"))!!.name)
        assertEquals(64, PeerInvite.parse(inv.encode().put("name", "x".repeat(300)))!!.name.length)
    }

    @Test fun replyRoundTrips() {
        val ok = PeerReply(true, paired = true, name = "SM-X910")
        assertEquals(ok, PeerReply.parse(JSONObject(ok.encode().toString())))
        val busy = PeerReply.busy("SM-X910", "already showing Phone")
        assertEquals(busy, PeerReply.parse(busy.encode()))
        assertFalse(busy.accepted)
        assertNull(PeerReply.parse(JSONObject("""{"type":"welcome"}""")))
    }

    @Test fun peerIdsAreRandomAndValid() {
        val a = PeerId.generate(); val b = PeerId.generate()
        assertTrue(PeerId.isValid(a)); assertTrue(a != b); assertEquals(32, a.length)
        assertFalse(PeerId.isValid(null)); assertFalse(PeerId.isValid("ABCDEF0123")); assertFalse(PeerId.isValid("a".repeat(65)))
    }

    @Test fun tokenBookStoresPerDeviceAndDropsOldest() {
        val t = PeerTokens(max = 2)
        val a = DeviceToken.generate(); val b = DeviceToken.generate(); val c = DeviceToken.generate()
        t.put("aaaaaaaa1", a); t.put("bbbbbbbb2", b)
        val copy = PeerTokens(t.serialize(), max = 2)
        assertEquals(a, copy.get("aaaaaaaa1")); assertEquals(b, copy.get("bbbbbbbb2"))
        t.put("aaaaaaaa1", a)            // touching a makes b the oldest
        t.put("cccccccc3", c)
        assertNull(t.get("bbbbbbbb2")); assertEquals(a, t.get("aaaaaaaa1")); assertEquals(c, t.get("cccccccc3"))
        t.remove("aaaaaaaa1"); assertNull(t.get("aaaaaaaa1"))
        t.put("dddddddd4", "not-a-token"); assertNull(t.get("dddddddd4"))
        assertEquals(0, PeerTokens("{broken").size())
        assertEquals(0, PeerTokens("""{"BAD ID":"${DeviceToken.generate()}","eeeeeeee5":"short"}""").size())
    }

    @Test fun touchMapsToUnitCoordinatesAndThinsMoves() {
        val m = PeerTouchMapper(minMoveMs = 8)
        val down = m.map("down", 540f, 1200f, 1080, 2400, 0)!!
        assertEquals(InputEvent.Pointer("down", 0.5f, 0.5f), ShareControl.parseInput(down))
        assertNull(m.map("move", 600f, 1200f, 1080, 2400, 4))                // too soon
        val mv = ShareControl.parseInput(m.map("move", 1080f, 0f, 1080, 2400, 10)!!) as InputEvent.Pointer
        assertEquals(1f, mv.x); assertEquals(0f, mv.y)
        val clamped = ShareControl.parseInput(m.map("move", -50f, 9999f, 1080, 2400, 20)!!) as InputEvent.Pointer
        assertEquals(0f, clamped.x); assertEquals(1f, clamped.y)
        assertEquals("up", m.map("up", 10f, 10f, 1080, 2400, 30)!!.getString("action"))
        assertNull(m.map("up", 10f, 10f, 1080, 2400, 31))                    // no finger down
        assertNull(m.map("move", 10f, 10f, 1080, 2400, 50))
        assertNull(m.map("down", 1f, 1f, 0, 0, 60))                          // view not laid out
    }

    @Test fun secondFingerCancelsTheGesture() {
        val m = PeerTouchMapper()
        m.map("down", 1f, 1f, 100, 100, 0)
        assertEquals("cancel", m.map("second-down", 1f, 1f, 100, 100, 1)!!.getString("action"))
        assertNull(m.map("move", 5f, 5f, 100, 100, 100))
        assertNull(m.map("up", 5f, 5f, 100, 100, 101))
    }

    @Test fun controlStatusMessage() {
        assertEquals(true, PeerControl.parse(PeerControl.status(true)))
        assertEquals(false, PeerControl.parse(JSONObject(PeerControl.status(false).toString())))
        assertNull(PeerControl.parse(JSONObject("""{"type":"size","width":1,"height":2}""")))
    }
}

class PeerLinkLoopbackTest {
    private val loop = InetAddress.getLoopbackAddress()
    private val id = "fedcba9876543210fedcba9876543210"

    @Test fun inviteReachesReceiverAndReplyComesBack() {
        val got = LinkedBlockingQueue<Pair<PeerInvite, InetAddress>>()
        val srv = PeerLinkServer({ inv, from -> got += inv to from; PeerReply(true, paired = false, name = "SM-X910") },
            port = 0, bindAddress = loop).apply { start() }
        try {
            val r = PeerLinkClient.invite(loop.hostAddress!!, srv.boundPort, PeerInvite(id, "SM-G991U", 47110))
            assertTrue(r.accepted); assertFalse(r.paired); assertEquals("SM-X910", r.name)
            val (inv, from) = got.poll(3, TimeUnit.SECONDS)!!
            assertEquals(PeerInvite(id, "SM-G991U", 47110), inv)
            assertTrue(from.isLoopbackAddress)
        } finally { srv.stop() }
    }

    @Test fun malformedInviteIsRefusedWithoutCallingTheReceiver() {
        var called = false
        val srv = PeerLinkServer({ _, _ -> called = true; PeerReply(true) }, port = 0, bindAddress = loop).apply { start() }
        try {
            Socket(loop, srv.boundPort).use { s ->
                s.soTimeout = 3000
                s.getOutputStream().write(Control.frame(JSONObject().put("type", "cast-invite").put("id", "x")))
                val d = DataInputStream(s.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                val r = PeerReply.parse(JSONObject(String(b)))!!
                assertFalse(r.accepted); assertEquals("bad invite", r.reason)
            }
            assertFalse(called)
        } finally { srv.stop() }
    }

    @Test fun nonLanCallersAreDropped() {
        val srv = PeerLinkServer({ _, _ -> PeerReply(true) }, port = 0, isAllowed = { false }, bindAddress = loop).apply { start() }
        try {
            PeerLinkClient.invite(loop.hostAddress!!, srv.boundPort, PeerInvite(id, "x", 47110), timeoutMs = 2000)
            fail("expected the connection to be dropped")
        } catch (_: Exception) {
        } finally { srv.stop() }
    }
}

/**
 * End to end on loopback: the receiver's real HostConnection (with the v6 peer hello) against the
 * sender's real ShareServer. Proves the existing sender and viewer code talk to each other.
 */
class PeerShareEndToEndTest {
    private val loop = InetAddress.getLoopbackAddress()

    private class Sender : ShareServer.Listener {
        val inputs = LinkedBlockingQueue<InputEvent>()
        val viewers = LinkedBlockingQueue<String>()
        val keyframes = LinkedBlockingQueue<Boolean>()
        @Volatile var macTrusted: String? = null
        @Volatile var peerTrusted: String? = null
        override fun onInput(e: InputEvent) { inputs += e }
        override fun onKeyframeRequested() { keyframes += true }
        override fun onViewerChanged(name: String?) { viewers += name ?: "-" }
        override fun onTrusted(token: String, issuedNew: Boolean) { macTrusted = token }
        override fun onPeerTrusted(token: String, issuedNew: Boolean) { peerTrusted = token }
    }

    private class Receiver : HostConnection.Listener {
        val welcome = CountDownLatch(1)
        val closed = CountDownLatch(1)
        @Volatile var w: Welcome? = null
        @Volatile var token: String? = null
        @Volatile var closeReason = ""
        @Volatile var closeCause: ReconnectPolicy.Cause? = null
        val frames = ConcurrentLinkedQueue<Reassembler.Frame>()
        val controls = LinkedBlockingQueue<JSONObject>()
        val r = Reassembler(0)
        override fun onWelcome(w: Welcome) { this.w = w; welcome.countDown() }
        override fun onState(both: Boolean, stream: Int) {}
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {
            for (e in r.push(data, len)) if (e is Reassembler.Event.Delivered) frames += e.frame
        }
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) { closeReason = reason; closeCause = cause; closed.countDown() }
        override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) { this.token = token }
        override fun onControl(o: JSONObject) { controls += o }
    }

    private fun receiver(port: Int, code: String, token: String?, l: Receiver) = HostConnection(
        loop.hostAddress!!, port, code, "SM-G991U", 4096, 4096, 120, false, l,
        token = token, proto = Proto14.HELLO_PROTO, wake = false, autoQuality = true,
        helloExtras = JSONObject().put(PeerDefaults.HELLO_PEER, true).put(PeerDefaults.HELLO_PEER_ID, PeerId.generate()),
        who = "SM-X910")

    /** The server sends welcome before it calls its trust listener, so wait briefly for the listener. */
    private fun <T> settle(get: () -> T?): T? {
        val end = System.currentTimeMillis() + 3000
        while (get() == null && System.currentTimeMillis() < end) Thread.sleep(10)
        return get()
    }

    private fun keyframe(n: Int): ByteArray {
        // Annex B: SPS-ish start (HEVC VPS type 32) then filler bytes.
        val b = ByteArray(n) { (it * 31 + 7).toByte() }
        b[0] = 0; b[1] = 0; b[2] = 0; b[3] = 1; b[4] = (32 shl 1).toByte()
        return b
    }

    @Test fun phoneWatchesTabletPairsOnceControlsAndKeepsMacPairing() {
        val sender = Sender()
        val macTrust = DeviceTrust()
        val srv = ShareServer(PairingGate("135790"), sender, macTrust, controlPort = 0, udpPort = 0,
            bindAddress = loop, silenceTimeoutMs = 3000).apply { width = 2960; height = 1848; screenName = "SM-X910"; start() }
        try {
            // The Mac pairs first (protocol 1.2, unchanged).
            val macToken = Socket(loop, srv.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.getOutputStream().write(Control.frame(ShareControl.hello(pairCode = "135790", name = "MacBook")))
                val d = DataInputStream(c.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                Control.parseWelcome(JSONObject(String(b))).trust!!
            }
            assertEquals(macToken, settle { sender.macTrusted })

            // The phone pairs with the code.
            val rx = Receiver()
            val conn = receiver(srv.boundControlPort, "135790", null, rx)
            conn.start()
            assertTrue("welcome", rx.welcome.await(5, TimeUnit.SECONDS))
            assertEquals(2960, rx.w!!.displays.single().width)
            assertNotNull(rx.token)
            assertEquals(rx.token, settle { sender.peerTrusted })
            // (The Mac's earlier visit is in the queue first.)
            var named: String? = null
            while (named != "SM-G991U") named = sender.viewers.poll(3, TimeUnit.SECONDS) ?: break
            assertEquals("SM-G991U", named)
            // Wait for the UDP hello so the server knows where to send video.
            val deadline = System.currentTimeMillis() + 5000
            while (!srv.hasViewer && System.currentTimeMillis() < deadline) Thread.sleep(20)
            assertTrue("udp registered", srv.hasViewer)
            assertTrue(srv.viewerIsPeer)

            // Video: a 20 KB keyframe crosses as 1200-byte pieces + FEC and reassembles byte-identical.
            val frame = keyframe(20_000)
            srv.sendFrame(frame, keyframe = true, parameterSets = true, captureUs = 1, encodeUs = 2)
            val t0 = System.currentTimeMillis()
            while (rx.frames.isEmpty() && System.currentTimeMillis() - t0 < 3000) Thread.sleep(10)
            assertTrue("frame arrived", rx.frames.isNotEmpty())
            assertTrue(frame.contentEquals(rx.frames.first().data))

            // Touch: the receiver's pointer message reaches the sender's input handler.
            val m = PeerTouchMapper()
            conn.sendRaw(m.map("down", 50f, 25f, 100, 100, 0)!!)
            assertEquals(InputEvent.Pointer("down", 0.5f, 0.25f), sender.inputs.poll(3, TimeUnit.SECONDS))

            // Sender -> receiver status and rotation messages reach onControl.
            srv.sendControl(PeerControl.status(true))
            srv.sendControl(Control13.size(1848, 2960))
            val seen = listOf(rx.controls.poll(3, TimeUnit.SECONDS)!!, rx.controls.poll(3, TimeUnit.SECONDS)!!)
            assertEquals(true, PeerControl.parse(seen.first { it.optString("type") == "peer-control" }))
            assertEquals(2960, seen.first { it.optString("type") == "size" }.getInt("height"))
            val phoneToken = rx.token!!
            conn.close("done", ReconnectPolicy.Cause.USER)

            // One-tap reconnect: the saved token works with no code.
            val rx2 = Receiver()
            receiver(srv.boundControlPort, "", phoneToken, rx2).apply { start() }.also {
                assertTrue("token reconnect", rx2.welcome.await(5, TimeUnit.SECONDS))
                assertEquals(phoneToken, rx2.token)
                it.close("done", ReconnectPolicy.Cause.USER)
            }

            // Pairing the phone did not unpair the Mac.
            Socket(loop, srv.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.getOutputStream().write(Control.frame(ShareControl.hello(deviceToken = macToken, name = "MacBook")))
                val d = DataInputStream(c.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                assertEquals(macToken, Control.parseWelcome(JSONObject(String(b))).trust)
            }
        } finally { srv.stop() }
    }

    @Test fun wrongCodeIsRejectedAndNotRetried() {
        val srv = ShareServer(PairingGate("135790"), Sender(), controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }
        try {
            val rx = Receiver()
            receiver(srv.boundControlPort, "000000", null, rx).start()
            assertTrue(rx.closed.await(5, TimeUnit.SECONDS))
            assertEquals(ReconnectPolicy.Cause.REJECTED, rx.closeCause)
            assertEquals("wrong pairing code", rx.closeReason)
            assertNull(ReconnectPolicy().nextDelayMs(rx.closeCause!!))
        } finally { srv.stop() }
    }

    @Test fun macTokenDoesNotUnlockThePeerSlot() {
        val sender = Sender()
        val srv = ShareServer(PairingGate("135790"), sender, controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }
        try {
            val macToken = Socket(loop, srv.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.getOutputStream().write(Control.frame(ShareControl.hello(pairCode = "135790", name = "MacBook")))
                val d = DataInputStream(c.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                Control.parseWelcome(JSONObject(String(b))).trust!!
            }
            val rx = Receiver()
            receiver(srv.boundControlPort, "", macToken, rx).start()
            assertTrue(rx.closed.await(5, TimeUnit.SECONDS))
            assertEquals("unknown device", rx.closeReason)
        } finally { srv.stop() }
    }
}
