package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.DataInputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Protocol 1.1 (Tablet -> Mac): sender-side fragmenter, input messages and helpers. */
class ShareProtocolTest {
    @Test fun fragmenterIsByteIdenticalToReferenceAndReassembles() {
        val frame = frameBytes(20000, seed = 5)
        val mine = Fragmenter().packets(frame, 0, 4, keyframe = true, parameterSets = true, captureUs = 1000, encodeUs = 2000)
        val ref = fragment(frame, seq = 4, key = true)
        assertEquals(ref.size, mine.size)
        ref.zip(mine).forEach { (a, b) -> assertArrayEquals(a, b) }
        // Lose one data packet per FEC group; the receiver still rebuilds the frame.
        val dataIdx = mine.indices.filter { PacketHeader.decode(mine[it])!!.parity.not() }
        val dropped = mine.filterIndexed { i, _ -> i != dataIdx[0] && i != dataIdx[9] }
        val r = Reassembler(0)
        val f = dropped.flatMap { r.push(it) }.filterIsInstance<Reassembler.Event.Delivered>().single().frame
        assertArrayEquals(frame, f.data)
        assertTrue(f.keyframe && f.hasParameterSets)
    }

    @Test fun emptyAndExactMultipleFrames() {
        assertEquals(2, Fragmenter().packets(ByteArray(0), 0, 1, false, false, 0, 0).size)
        val p = Fragmenter(fecGroup = 0).packets(ByteArray(2400), 0, 1, false, false, 0, 0)
        assertEquals(2, p.size); assertEquals(Wire.HEADER_SIZE + 1200, p[1].size)
    }

    @Test fun parsesInputMatchingSwiftEncoding() {
        // Exactly what the Mac's JSONEncoder (sortedKeys) produces.
        assertEquals(InputEvent.Pointer("down", 0.5f, 0.25f),
            ShareControl.parseInput(JSONObject("""{"action":"down","type":"pointer","x":0.5,"y":0.25}""")))
        assertEquals(InputEvent.Scroll(0.1f, 0.2f, 0f, -0.3f),
            ShareControl.parseInput(JSONObject("""{"dx":0,"dy":-0.3,"type":"scroll","x":0.1,"y":0.2}""")))
        assertEquals(InputEvent.Text("héllo 👋"), ShareControl.parseInput(JSONObject("""{"text":"héllo 👋","type":"text"}""")))
        assertEquals(InputEvent.Key("home"), ShareControl.parseInput(JSONObject("""{"key":"home","type":"key"}""")))
    }

    @Test fun rejectsOrClampsBadInput() {
        assertNull(ShareControl.parseInput(JSONObject("""{"type":"pointer","action":"hover","x":0.1,"y":0.1}""")))
        assertNull(ShareControl.parseInput(JSONObject("""{"type":"pointer","action":"down","x":0.1}""")))
        assertNull(ShareControl.parseInput(JSONObject("""{"type":"key","key":"power"}""")))
        assertNull(ShareControl.parseInput(JSONObject("""{"type":"text","text":""}""")))
        assertNull(ShareControl.parseInput(JSONObject("""{"type":"select","mode":"single"}""")))
        assertEquals(InputEvent.Pointer("move", 1f, 0f),
            ShareControl.parseInput(JSONObject("""{"type":"pointer","action":"move","x":7,"y":-2}""")))
        assertEquals(InputEvent.Scroll(0.5f, 0.5f, 1f, -1f),
            ShareControl.parseInput(JSONObject("""{"type":"scroll","x":0.5,"y":0.5,"dx":9,"dy":-9}""")))
        val long = "a".repeat(5000)
        assertEquals(ShareControl.MAX_TEXT, (ShareControl.parseInput(ShareControl.text(long)) as InputEvent.Text).text.length)
    }

    @Test fun welcomeParsesWithTheClientParser() {
        val w = Control.parseWelcome(ShareControl.welcome(-2L, 47112, "hevc", 60, "SM-X910", 2960, 1848))
        assertEquals(-2L, w.session)   // 18446744073709551614 as unsigned
        assertEquals("18446744073709551614", ShareControl.welcome(-2L, 1, "h264", 60, "x", 2, 2).getJSONObject("welcome").getString("session"))
        assertEquals(47112, w.udpPort); assertEquals(2960, w.displays.single().width); assertTrue(w.displays.single().builtin)
    }

    @Test fun pairingGateLocksOutAfterFiveFailures() {
        val g = PairingGate("123456")
        assertEquals(PairingGate.Result.ACCEPTED, g.check("123456", 0))
        repeat(4) { assertEquals(PairingGate.Result.REJECTED, g.check("000000", 1)) }
        assertEquals(PairingGate.Result.REJECTED, g.check("000000", 2))
        assertEquals(PairingGate.Result.LOCKED_OUT, g.check("123456", 3))
        assertEquals(PairingGate.Result.ACCEPTED, g.check("123456", 30_003))
        assertTrue(PairingGate.randomCode().matches(Regex("\\d{6}")))
    }

    @Test fun lanRule() {
        for (a in listOf("10.1.2.3", "192.168.0.9", "172.20.0.1", "169.254.1.1", "127.0.0.1", "fe80::1", "fd00::5", "::1"))
            assertTrue(a, isLanAddress(InetAddress.getByName(a)))
        for (a in listOf("8.8.8.8", "172.32.0.1", "2001:4860::8888", "100.64.0.1"))
            assertFalse(a, isLanAddress(InetAddress.getByName(a)))
    }

    @Test fun sizesAndParameterSetDetection() {
        assertEquals(2960 to 1848, fitEven(2960, 1848, 2960, 1848))
        assertEquals(1480 to 924, fitEven(2960, 1848, 1480, 1848))
        assertEquals(1920 to 1080, fitEven(1921, 1081, 4000, 4000))
        assertTrue(startsWithParameterSets(byteArrayOf(0, 0, 0, 1, 0x40, 1), hevc = true))
        assertFalse(startsWithParameterSets(byteArrayOf(0, 0, 0, 1, 0x26, 1), hevc = true))
        assertTrue(startsWithParameterSets(byteArrayOf(0, 0, 1, 0x67, 1), hevc = false))
        assertFalse(startsWithParameterSets(byteArrayOf(0, 0, 1, 0x65, 1), hevc = false))
    }
}

class InputLogicTest {
    @Test fun tapKeepsDurationAndSinglePoint() {
        val t = StrokeTracker()
        t.down(100f, 200f, 1000); t.move(100.4f, 200.2f)
        val g = t.up(100f, 200f, 1090)!!
        assertEquals(listOf(100f to 200f), g.points); assertEquals(90, g.durationMs)
        assertFalse(t.active); assertNull(t.up(1f, 1f, 2000))
    }

    @Test fun dragKeepsPathAndClampsDuration() {
        val t = StrokeTracker(maxPoints = 10)
        t.down(0f, 0f, 0)
        for (i in 1..100) t.move(i * 10f, 0f)
        val g = t.up(1000f, 0f, 60_000)!!
        assertEquals(10, g.points.size); assertEquals(0f to 0f, g.points.first()); assertEquals(1000f to 0f, g.points.last())
        assertEquals(StrokeTracker.MAX_MS, g.durationMs)
        t.down(5f, 5f, 10); assertEquals(StrokeTracker.MIN_MS, t.up(5f, 5f, 10)!!.durationMs)
        t.move(1f, 1f)   // move without down is ignored
        assertFalse(t.active)
    }

    @Test fun scrollBecomesSwipeInFingerDirection() {
        val g = InputLogic.scrollGesture(0.5f, 0.5f, 0f, 0.25f, 2000, 1000)!!
        assertEquals(listOf(1000f to 500f, 1000f to 750f), g.points)
        assertEquals(InputLogic.SCROLL_MS, g.durationMs)
        assertEquals(1999f to 999f, InputLogic.scrollGesture(0.9f, 0.9f, 0.5f, 0.5f, 2000, 1000)!!.points[1])
        assertNull(InputLogic.scrollGesture(0.5f, 0.5f, 0.0001f, 0f, 2000, 1000))
    }

    @Test fun textInsertAndBackspace() {
        assertEquals(TextEdit.Result("abXc", 3), TextEdit.insert("abc", 2, 2, "X"))
        assertEquals(TextEdit.Result("aXc", 2), TextEdit.insert("abc", 1, 2, "X"))
        assertEquals(TextEdit.Result("abcX", 4), TextEdit.insert("abc", -1, -1, "X"))
        assertEquals(TextEdit.Result("ab", 2), TextEdit.backspace("abc", 3, 3))
        assertEquals(TextEdit.Result("c", 0), TextEdit.backspace("abc", 2, 0))
        assertEquals(TextEdit.Result("", 0), TextEdit.backspace("", -1, -1))
        assertEquals(TextEdit.Result("a", 1), TextEdit.backspace("a👋", -1, -1))
    }
}

/** Real sockets on loopback: pairing, welcome, UDP video hello, video delivery, input. */
class ShareServerLoopbackTest {
    private class Events : ShareServer.Listener {
        val inputs = LinkedBlockingQueue<InputEvent>()
        val keyframes = LinkedBlockingQueue<Unit>()
        val viewers = LinkedBlockingQueue<String>()
        override fun onInput(e: InputEvent) { inputs.add(e) }
        override fun onKeyframeRequested() { keyframes.add(Unit) }
        override fun onViewerChanged(name: String?) { viewers.add(name ?: "<none>") }
    }

    private fun server(ev: Events) = ShareServer(PairingGate("424242"), ev, controlPort = 0, udpPort = 0,
        bindAddress = InetAddress.getLoopbackAddress(), silenceTimeoutMs = 3000).apply { start() }

    private fun Socket.sendJson(o: JSONObject) { getOutputStream().write(Control.frame(o)); getOutputStream().flush() }
    private fun Socket.readJson(): JSONObject {
        val d = DataInputStream(getInputStream())
        val n = d.readInt(); val b = ByteArray(n); d.readFully(b)
        return JSONObject(String(b))
    }

    /** 0.9.5: both usual ports busy -> start() falls back to free OS-assigned ports instead of EADDRINUSE. */
    @Test fun occupiedPortsFallBackToFreePorts() {
        val loop = InetAddress.getLoopbackAddress()
        java.net.ServerSocket().use { tcp ->
            tcp.reuseAddress = true
            tcp.bind(InetSocketAddress(loop, 0))
            val occupiedTcpPort = tcp.localPort
            DatagramSocket(null).use { u ->
                u.reuseAddress = false   // so a second UDP bind on this port is refused
                u.bind(InetSocketAddress(loop, 0))
                val occupiedUdpPort = u.localPort
                val s = ShareServer(PairingGate("424242"), Events(), controlPort = occupiedTcpPort, udpPort = occupiedUdpPort,
                    bindAddress = loop, silenceTimeoutMs = 3000)
                var fallbackTcp = -1; var fallbackUdp = -1
                try {
                    s.start()
                    fallbackTcp = s.boundControlPort; fallbackUdp = s.boundUdpPort
                    assertTrue("control port bound", s.boundControlPort > 0)
                    assertTrue("udp port bound", s.boundUdpPort > 0)
                    assertNotEquals(occupiedTcpPort, s.boundControlPort)
                    assertNotEquals(occupiedUdpPort, s.boundUdpPort)
                    // The fallback control port actually accepts connections.
                    Socket(loop, s.boundControlPort).use { c -> assertTrue(c.isConnected) }
                } finally { s.stop() }
                // stop() released the fallback ports: both can be bound again (short retry; the OS may lag a moment).
                fun rebound(what: String, bind: () -> java.io.Closeable) {
                    var last: Exception? = null
                    repeat(20) {
                        try { bind().close(); return } catch (e: Exception) { last = e; Thread.sleep(100) }
                    }
                    throw AssertionError("$what port $fallbackTcp/$fallbackUdp still held after stop(): $last")
                }
                rebound("control") { java.net.ServerSocket().apply { reuseAddress = true; bind(InetSocketAddress(loop, fallbackTcp)) } }
                rebound("udp") { DatagramSocket(null).apply { bind(InetSocketAddress(loop, fallbackUdp)) } }
            }
        }
    }

    /** 0.9.5: free ports are still used as requested (no unnecessary fallback). */
    @Test fun freePortsAreKept() {
        val loop = InetAddress.getLoopbackAddress()
        val tcpPort = java.net.ServerSocket(0, 1, loop).use { it.localPort }
        val udpPort = DatagramSocket(null).use { it.bind(InetSocketAddress(loop, 0)); it.localPort }
        val s = ShareServer(PairingGate("424242"), Events(), controlPort = tcpPort, udpPort = udpPort,
            bindAddress = loop, silenceTimeoutMs = 3000)
        try {
            s.start()
            assertEquals(tcpPort, s.boundControlPort)
            assertEquals(udpPort, s.boundUdpPort)
        } finally { s.stop() }
    }

    @Test fun wrongCodeGetsRejectThenClose() {
        val ev = Events(); val s = server(ev)
        try {
            Socket(InetAddress.getLoopbackAddress(), s.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.sendJson(Control.hello("000000", "Mac", 2560, 1600, 120, false))
                assertEquals("reject", c.readJson().getString("type"))
                assertEquals(-1, c.getInputStream().read())
            }
        } finally { s.stop() }
    }

    @Test fun pairedViewerGetsVideoAndSendsInput() {
        val ev = Events(); val s = server(ev)
        try {
            Socket(InetAddress.getLoopbackAddress(), s.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.sendJson(JSONObject().put("type", "pointer").put("action", "down").put("x", 0.1).put("y", 0.1))  // before hello: ignored
                c.sendJson(Control.hello("424242", "MacBook Air", 2560, 1600, 120, false))
                val w = Control.parseWelcome(c.readJson())
                assertEquals(s.boundUdpPort, w.udpPort)
                assertEquals("MacBook Air", ev.viewers.poll(2, TimeUnit.SECONDS))

                c.sendJson(Control.ping(77))
                val pong = c.readJson()
                assertEquals("pong", pong.getString("type")); assertEquals(77, pong.getLong("t"))

                DatagramSocket(0, InetAddress.getLoopbackAddress()).use { u ->
                    u.soTimeout = 3000
                    val target = InetSocketAddress(InetAddress.getLoopbackAddress(), w.udpPort)
                    u.send(DatagramPacket(ClientHello.encode(w.session xor 1), 12, target))   // wrong token: ignored
                    u.send(DatagramPacket(ClientHello.encode(w.session), 12, target))
                    assertNotNull(ev.keyframes.poll(2, TimeUnit.SECONDS))
                    val frame = byteArrayOf(0, 0, 0, 1, 0x40, 1) + frameBytes(5000)
                    s.sendFrame(frame, keyframe = true, parameterSets = true, captureUs = 5, encodeUs = 6)
                    val r = Reassembler(0)
                    val buf = ByteArray(2048)
                    var got: Reassembler.Frame? = null
                    while (got == null) {
                        val p = DatagramPacket(buf, buf.size); u.receive(p)
                        got = r.push(buf.copyOf(p.length)).filterIsInstance<Reassembler.Event.Delivered>().firstOrNull()?.frame
                    }
                    assertArrayEquals(frame, got.data); assertEquals(1, s.framesSent)
                }

                c.sendJson(ShareControl.pointer("down", 0.25, 0.5))
                c.sendJson(ShareControl.key("back"))
                c.sendJson(ShareControl.key("reboot"))   // unknown key: dropped
                c.sendJson(ShareControl.text("hi"))
                assertEquals(InputEvent.Pointer("down", 0.25f, 0.5f), ev.inputs.poll(2, TimeUnit.SECONDS))
                assertEquals(InputEvent.Key("back"), ev.inputs.poll(2, TimeUnit.SECONDS))
                assertEquals(InputEvent.Text("hi"), ev.inputs.poll(2, TimeUnit.SECONDS))
                c.sendJson(Control.keyframe(0))
                assertNotNull(ev.keyframes.poll(2, TimeUnit.SECONDS))
            }
            assertEquals("<none>", ev.viewers.poll(4, TimeUnit.SECONDS))
            assertFalse(s.hasViewer)
        } finally { s.stop() }
    }

    @Test fun nonLanPeerIsDropped() {
        val ev = Events()
        val s = ShareServer(PairingGate("424242"), ev, controlPort = 0, udpPort = 0,
            isAllowed = { false }, bindAddress = InetAddress.getLoopbackAddress()).apply { start() }
        try {
            Socket(InetAddress.getLoopbackAddress(), s.boundControlPort).use { c ->
                c.soTimeout = 3000
                assertEquals(-1, c.getInputStream().read())
            }
        } finally { s.stop() }
    }
}


class DeviceTrustTest {
    @Test fun firstPairIssuesTokenAndResumeWorks() {
        val gate = PairingGate("123456")
        val trust = DeviceTrust()
        assertEquals(DeviceTrust.Result.Rejected, trust.accept(null, "000000", gate, 0))
        val first = trust.accept(null, "123456", gate, 1) as DeviceTrust.Result.Accepted
        assertTrue(first.issuedNew)
        assertTrue(DeviceToken.isWellFormed(first.token))
        assertEquals(DeviceTrust.Result.Accepted(first.token, false), trust.accept(first.token, null, gate, 2))
        assertEquals(DeviceTrust.Result.UnknownDevice, trust.accept(DeviceToken.generate(), null, gate, 3))
        assertEquals(DeviceTrust.Result.UnknownDevice, trust.accept(DeviceToken.generate(), null, gate, 4))
        trust.forget()
        val again = trust.accept(null, "123456", gate, 5) as DeviceTrust.Result.Accepted
        assertNotEquals(first.token, again.token)
        assertEquals(DeviceTrust.Result.UnknownDevice, trust.accept(first.token, null, gate, 6))
    }

    @Test fun unknownTokenWithValidCodeAddsSecondViewer() {
        // v8.3: pairing a second viewer (View Tablet + Webcam Mixer, or a second Mac) keeps the first one paired.
        val gate = PairingGate("654321")
        val trust = DeviceTrust()
        val first = trust.accept(null, "654321", gate, 0) as DeviceTrust.Result.Accepted
        val second = trust.accept(DeviceToken.generate(), "654321", gate, 1) as DeviceTrust.Result.Accepted
        assertTrue(second.issuedNew)
        assertNotEquals(first.token, second.token)
        assertEquals(DeviceTrust.Result.Accepted(first.token, false), trust.accept(first.token, null, gate, 2))
        assertEquals(DeviceTrust.Result.Accepted(second.token, false), trust.accept(second.token, null, gate, 3))
        assertEquals(second.token, trust.token)
    }

    @Test fun forgettingOneViewerKeepsTheOther() {
        val gate = PairingGate("111222")
        val trust = DeviceTrust()
        val a = (trust.accept(null, "111222", gate, 0) as DeviceTrust.Result.Accepted).token
        val b = (trust.accept(null, "111222", gate, 1) as DeviceTrust.Result.Accepted).token
        trust.forget(a)
        assertEquals(DeviceTrust.Result.UnknownDevice, trust.accept(a, null, gate, 2))
        assertEquals(DeviceTrust.Result.Accepted(b, false), trust.accept(b, null, gate, 3))
        trust.forget(b)
        assertNull(trust.stored)
    }

    @Test fun storedTokensRoundTripAndOldSingleTokenStillWorks() {
        val gate = PairingGate("333444")
        val old = DeviceToken.generate()
        val trust = DeviceTrust(old)   // a 0.8.1 install stored exactly one token
        assertEquals(DeviceTrust.Result.Accepted(old, false), trust.accept(old, null, gate, 0))
        val added = (trust.accept(null, "333444", gate, 1) as DeviceTrust.Result.Accepted).token
        val reloaded = DeviceTrust(trust.stored)
        assertEquals(DeviceTrust.Result.Accepted(old, false), reloaded.accept(old, null, gate, 2))
        assertEquals(DeviceTrust.Result.Accepted(added, false), reloaded.accept(added, null, gate, 3))
        assertEquals(listOf(old, added), DeviceTrust.decode(trust.stored))
        assertEquals(emptyList<String>(), DeviceTrust.decode("garbage,123"))
    }

    @Test fun keepsOnlyTheNewestFewViewers() {
        val gate = PairingGate("555666")
        val trust = DeviceTrust()
        val all = (0 until DeviceTrust.MAX_TOKENS + 1).map {
            (trust.accept(null, "555666", gate, it.toLong()) as DeviceTrust.Result.Accepted).token
        }
        assertEquals(DeviceTrust.MAX_TOKENS, DeviceTrust.decode(trust.stored).size)
        assertEquals(DeviceTrust.Result.UnknownDevice, trust.accept(all.first(), null, gate, 99))
        assertEquals(DeviceTrust.Result.Accepted(all.last(), false), trust.accept(all.last(), null, gate, 100))
    }

    @Test fun malformedTokensRejected() {
        assertFalse(DeviceToken.isWellFormed("123456"))
        assertFalse(DeviceToken.isWellFormed("G".repeat(64)))
        assertTrue(DeviceToken.isWellFormed(DeviceToken.generate()))
        assertEquals(
            """{"type":"revoke"}""",
            ShareControl.revoke().toString()
        )
    }
}

class ShareServerTrustLoopbackTest {
    private class Events : ShareServer.Listener {
        override fun onInput(e: InputEvent) {}
        override fun onKeyframeRequested() {}
        override fun onViewerChanged(name: String?) {}
    }

    private fun connect(port: Int): Socket = Socket(InetAddress.getLoopbackAddress(), port).also { it.soTimeout = 3000 }
    private fun send(s: Socket, o: JSONObject) { s.getOutputStream().write(Control.frame(o)); s.getOutputStream().flush() }
    private fun read(s: Socket): JSONObject {
        val d = DataInputStream(s.getInputStream())
        val n = d.readInt(); val b = ByteArray(n); d.readFully(b)
        return JSONObject(String(b))
    }

    @Test fun resumeWithTrustThenRevoke() {
        val trust = DeviceTrust()
        val server = ShareServer(PairingGate("424242"), Events(), trust, controlPort = 0, udpPort = 0,
            bindAddress = InetAddress.getLoopbackAddress(), silenceTimeoutMs = 3000).apply { start() }
        try {
            val token = connect(server.boundControlPort).use { c ->
                send(c, ShareControl.hello(pairCode = "424242", name = "MacBook"))
                val w = Control.parseWelcome(read(c))
                assertNotNull(w.trust)
                assertTrue(DeviceToken.isWellFormed(w.trust!!))
                w.trust!!
            }
            connect(server.boundControlPort).use { c ->
                send(c, ShareControl.hello(deviceToken = token, name = "MacBook"))
                assertEquals(token, Control.parseWelcome(read(c)).trust)
            }
            connect(server.boundControlPort).use { c ->
                send(c, ShareControl.hello(deviceToken = DeviceToken.generate(), name = "Mac"))
                val r = read(c)
                assertEquals("reject", r.getString("type"))
                assertEquals("unknown device", r.getString("reason"))
            }
            connect(server.boundControlPort).use { c ->
                send(c, ShareControl.hello(deviceToken = token, name = "Mac"))
                Control.parseWelcome(read(c))
                send(c, ShareControl.revoke())
                assertEquals(-1, c.getInputStream().read())
            }
            connect(server.boundControlPort).use { c ->
                send(c, ShareControl.hello(deviceToken = token, name = "Mac"))
                assertEquals("unknown device", read(c).getString("reason"))
            }
        } finally { server.stop() }
    }

    /** v8.3: View Tablet + Webcam Mixer (two Mac viewers) — both stay paired, the replaced one is told why. */
    @Test fun secondViewerReplacesFirstWithNoticeAndBothStayPaired() {
        val server = ShareServer(PairingGate("515151"), Events(), DeviceTrust(), controlPort = 0, udpPort = 0,
            bindAddress = InetAddress.getLoopbackAddress(), silenceTimeoutMs = 3000).apply { start() }
        try {
            val a = connect(server.boundControlPort)
            send(a, ShareControl.hello(pairCode = "515151", name = "MacBook"))
            val tokenA = Control.parseWelcome(read(a)).trust!!
            connect(server.boundControlPort).use { b ->
                send(b, ShareControl.hello(pairCode = "515151", name = "Webcam Mixer on MacBook"))
                val tokenB = Control.parseWelcome(read(b)).trust!!
                assertNotEquals(tokenA, tokenB)
                var notice: JSONObject? = null
                while (true) {
                    val m = try { read(a) } catch (_: Exception) { break }
                    if (m.optString("type") == "reject") { notice = m; break }
                }
                assertEquals(ShareControl.replacedReason("Webcam Mixer on MacBook"), notice?.getString("reason"))
                assertTrue(notice!!.getString("reason").startsWith(ShareControl.REPLACED_PREFIX))
            }
            a.close()
            connect(server.boundControlPort).use { c ->   // the first viewer's pairing still works
                send(c, ShareControl.hello(deviceToken = tokenA, name = "MacBook"))
                assertEquals(tokenA, Control.parseWelcome(read(c)).trust)
            }
        } finally { server.stop() }
    }
}
