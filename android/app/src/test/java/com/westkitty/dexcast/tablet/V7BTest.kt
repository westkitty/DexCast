package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** DexCast v7 B (protocol 1.5 B): notifications, clipboard/files between Android devices, the phone remote. */
class V7BMessagesTest {
    @Test fun notificationRoundTripsAndIsCleaned() {
        val n = PhoneNotification.of("0|com.whatsapp|1|null|10123", "com.whatsapp", "WhatsApp", "Mum", "Dinner at 6?\nBring Dexter",
            "iVBORw0KGgo=", canReply = true, whenMs = 1733400000000)!!
        assertEquals("Dinner at 6? Bring Dexter", n.text)
        assertEquals(n, PhoneNotification.parse(JSONObject(n.encode().toString())))
        assertEquals(NotifControl.Event.Post(n), NotifControl.parse(n.encode()))
        assertEquals(PhoneNotification.MAX_TEXT, PhoneNotification.of("k", "a.b", "A", "t", "x".repeat(5000), null, false, 0)!!.text.length)
        assertNull(PhoneNotification.of("k", "a.b", "A", " ", "\u0007", null, false, 0))
        assertNull(PhoneNotification.of("", "a.b", "A", "t", "x", null, false, 0))
        assertNull(PhoneNotification.of("k", "bad pkg!", "A", "t", "x", null, false, 0))
        assertNull(PhoneNotification.of("k", "a.b", "A", "t", "x", "not base64 <script>", false, 0)!!.icon)
        assertNull(PhoneNotification.of("k", "a.b", "A", "t", "x", "A".repeat(PhoneNotification.MAX_ICON_B64 + 1), false, 0)!!.icon)
        assertEquals("a.b", PhoneNotification.of("k", "a.b", "", "t", "x", null, false, 0)!!.app)
    }

    @Test fun replyDismissRemoveMessages() {
        assertEquals(NotifControl.Event.Reply("k1", "on my way"), NotifControl.parse(NotifControl.reply("k1", "on my way")))
        assertEquals(NotifControl.Event.Dismiss("k1"), NotifControl.parse(NotifControl.dismiss("k1")))
        assertEquals(NotifControl.Event.Remove("k1"), NotifControl.parse(NotifControl.remove("k1")))
        assertNull(NotifControl.parse(NotifControl.reply("k1", "   ")))
        assertNull(NotifControl.parse(NotifControl.dismiss("")))
        assertEquals(NotifControl.MAX_REPLY, (NotifControl.parse(NotifControl.reply("k", "y".repeat(9000))) as NotifControl.Event.Reply).text.length)
        assertNull(NotifControl.parse(JSONObject().put("type", "notif-explode").put("key", "k")))
    }

    @Test fun filterSkipsOngoingOwnMutedAndEmpty() {
        val m = MuteList()
        fun f(enabled: Boolean = true, pkg: String = "com.x", ongoing: Boolean = false, summary: Boolean = false, title: String? = "t", text: String? = "x") =
            NotifFilter.shouldForward(enabled, pkg, "com.westkitty.dexcast.tablet", ongoing, summary, title, text, m)
        assertTrue(f())
        assertFalse(f(enabled = false))
        assertFalse(f(pkg = "com.westkitty.dexcast.tablet"))
        assertFalse(f(ongoing = true))
        assertFalse(f(summary = true))
        assertFalse(f(title = null, text = " "))
        m.set("com.x", true)
        assertFalse(f())
        assertTrue(f(pkg = "com.y"))
        val m2 = MuteList(m.serialize())
        assertTrue(m2.isMuted("com.x"))
        m2.set("com.x", false)
        assertFalse(m2.isMuted("com.x"))
        assertTrue(MuteList("garbage").all().isEmpty())
    }

    @Test fun seenAppsNewestFirstAndCapped() {
        val s = SeenApps(max = 3)
        assertTrue(s.record("a", "A")); assertTrue(s.record("b", "B")); assertFalse(s.record("a", "A"))
        s.record("c", "C"); s.record("d", "D")
        assertEquals(listOf("d", "c", "a"), s.list().map { it.first })
        assertEquals(s.list(), SeenApps(s.serialize(), 3).list())
    }

    @Test fun inboxKeepsStableIdsAndDropsOldest() {
        val inbox = NotifInbox(max = 2, firstId = 100)
        fun n(k: String) = PhoneNotification.of(k, "a.b", "A", "t$k", "x", null, false, 0)!!
        val (a, d0) = inbox.put(n("a")); assertEquals(100, a); assertTrue(d0.isEmpty())
        assertEquals(a, inbox.put(n("a")).first)
        val (b, _) = inbox.put(n("b"))
        val (_, dropped) = inbox.put(n("c"))
        assertEquals(listOf(a), dropped)
        assertNull(inbox.idOf("a"))
        assertEquals(b, inbox.remove("b"))
        assertEquals(1, inbox.size())
        assertEquals(1, inbox.clear().size)
    }

    @Test fun clipboardSyncHasNoEcho() {
        val c = ClipSync()
        assertEquals("hello", c.outgoing("hello"))
        assertNull(c.outgoing("hello"))
        assertEquals("hello", c.outgoing("hello", force = true))
        assertEquals("from tablet", c.incoming("from tablet"))
        assertNull(c.outgoing("from tablet"))
        assertNull(c.incoming("from tablet"))
        assertNull(c.outgoing(""))
        assertNull(c.outgoing(null))
        assertEquals(Control13.MAX_CLIPBOARD, c.outgoing("z".repeat(20_000))!!.length)
    }

    @Test fun fileSendAndInboxRoundTripWithHashCheck() {
        val data = ByteArray(FileTransfer.CHUNK_BYTES * 2 + 123) { (it * 7).toByte() }
        val sent = ArrayList<JSONObject>()
        val id = FileSend.send("../../evil name.jpg", data.size.toLong(), { ByteArrayInputStream(data) }, { sent += JSONObject(it.toString()); true }, id = "f-1")
        assertEquals("f-1", id)
        assertEquals(listOf("file-begin", "file-chunk", "file-chunk", "file-chunk", "file-end"), sent.map { it.getString("type") })
        assertFalse(sent[0].getString("name").contains("/"))

        val saved = ByteArrayOutputStream()
        val replies = ArrayList<JSONObject>()
        val got = ArrayList<String>()
        val store = object : ShareServer.IncomingFiles {
            override fun open(name: String, size: Long) = object : ShareServer.Incoming {
                override fun write(b: ByteArray) { saved.write(b) }
                override fun commit() = "Downloads/DexCast/$name"
                override fun abort() { saved.reset() }
            }
        }
        val inbox = FileInbox({ store }, { replies += it }, object : FileInbox.Events {
            override fun received(name: String, savedAs: String) { got += savedAs }
        })
        sent.forEach { assertTrue(inbox.handle(it)) }
        assertTrue(saved.toByteArray().contentEquals(data))
        assertEquals(true, replies.single().getBoolean("ok"))
        assertTrue(got.single().startsWith("Downloads/DexCast/"))
        assertFalse(inbox.handle(JSONObject().put("type", "clipboard")))

        saved.reset(); replies.clear()
        val bad = sent.map { JSONObject(it.toString()) }
        bad[2].put("data", java.util.Base64.getEncoder().encodeToString(ByteArray(FileTransfer.CHUNK_BYTES)))
        bad.forEach { inbox.handle(it) }
        assertEquals(false, replies.single().getBoolean("ok"))

        val refuse = FileInbox({ null }, { replies += it }, object : FileInbox.Events {})
        replies.clear(); refuse.handle(sent[0]); assertEquals(false, replies.single().getBoolean("ok"))
        assertNull(FileSend.send("a", data.size.toLong(), { ByteArrayInputStream(data) }, { false }))
        assertNull(FileSend.send("a", 5, { ByteArrayInputStream(data) }, { true }))
    }

    @Test fun remoteMessagesParseAndClamp() {
        assertEquals(RemoteEvent.Pad(3.5, -2.0), RemoteControl.parse(RemoteControl.pad(3.5, -2.0)))
        assertEquals(RemoteEvent.Pad(RemoteControl.MAX_STEP, 0.0), RemoteControl.parse(JSONObject().put("type", "pad").put("dx", 1e9).put("dy", "x")))
        assertEquals(RemoteEvent.Click("right", "click"), RemoteControl.parse(RemoteControl.click("right")))
        assertEquals(RemoteEvent.Click("left", "down"), RemoteControl.parse(RemoteControl.click("left", "down")))
        assertNull(RemoteControl.parse(RemoteControl.click("middle")))
        assertEquals(RemoteEvent.Wheel(0.0, -0.25), RemoteControl.parse(RemoteControl.wheel(0.0, -0.25)))
        assertEquals(RemoteEvent.Wheel(1.0, 0.0), RemoteControl.parse(RemoteControl.wheel(9.0, 0.0)))
        assertEquals(RemoteEvent.Text("hi"), RemoteControl.parse(RemoteControl.text("hi")))
        assertEquals(RemoteEvent.Key("enter"), RemoteControl.parse(RemoteControl.key("enter")))
        assertNull(RemoteControl.parse(RemoteControl.key("format-c")))
        val h = RemoteControl.hello("SM-G996U", "abcdef0123", "123456", null).getJSONObject("hello")
        assertEquals(5, h.getInt("proto")); assertTrue(h.getBoolean("remote")); assertEquals("udp", h.getString("transport"))
        assertTrue(h.has("maxWidth") && h.has("maxHeight") && h.has("maxFps"))
    }

    @Test fun cursorStaysOnScreen() {
        val c = RemoteCursor(1000, 500, pxPerPoint = 2f)
        assertEquals(500f, c.x); assertEquals(250f, c.y)
        c.move(10.0, -5.0); assertEquals(520f, c.x); assertEquals(240f, c.y)
        c.move(1e6, 1e6); assertEquals(999f, c.x); assertEquals(499f, c.y)
        c.resize(400, 300); assertEquals(399f, c.x); assertEquals(299f, c.y)
        c.move(Double.NaN, -1e6); assertEquals(399f, c.x); assertEquals(0f, c.y)
        assertEquals(0f, c.normalized().second)
    }

    @Test fun typingDiff() {
        assertEquals(TypingDiff.Ops(0, "o"), TypingDiff.diff("hell", "hello"))
        assertEquals(TypingDiff.Ops(2, ""), TypingDiff.diff("hello", "hel"))
        assertEquals(TypingDiff.Ops(2, "p!"), TypingDiff.diff("help", "hep!"))
        assertEquals(TypingDiff.Ops(0, ""), TypingDiff.diff("same", "same"))
    }
}

class TouchpadMapperTest {
    private fun p(x: Float, y: Float) = listOf(x to y)
    private val m get() = TouchpadMapper(density = 2f, padHeightPx = 1000f, minGapMs = 0)
    private val D = TouchpadMapper.Action.DOWN
    private val MV = TouchpadMapper.Action.MOVE
    private val U = TouchpadMapper.Action.UP
    private val PD = TouchpadMapper.Action.POINTER_DOWN
    private val PU = TouchpadMapper.Action.POINTER_UP

    @Test fun tapClicks() {
        val t = m
        assertTrue(t.onEvent(D, p(100f, 100f), 0).isEmpty())
        assertEquals(listOf(TouchpadMapper.Out.Click("left")), t.onEvent(U, p(102f, 101f), 120))
    }

    @Test fun moveSendsDpDeltasWithSpeedUp() {
        val t = m
        t.onEvent(D, p(100f, 100f), 0)
        val mv = t.onEvent(MV, p(140f, 100f), 16).single() as TouchpadMapper.Out.Move
        assertTrue(mv.dx > 20.0)
        assertEquals(0.0, mv.dy, 1e-9)
        val slow = t.onEvent(MV, p(141f, 100f), 32).single() as TouchpadMapper.Out.Move
        assertEquals(0.5, slow.dx, 1e-9)
        assertTrue(t.onEvent(U, p(141f, 100f), 40).none { it is TouchpadMapper.Out.Click })
    }

    @Test fun holdThenLiftIsRightClickAndHoldThenMoveDrags() {
        val t = m
        t.onEvent(D, p(100f, 100f), 0)
        assertEquals(listOf(TouchpadMapper.Out.Click("right")), t.onEvent(U, p(100f, 100f), 600))
        t.onEvent(D, p(100f, 100f), 1000)
        val start = t.onEvent(MV, p(160f, 100f), 1500)
        assertEquals(TouchpadMapper.Out.Button("left", true), start.first())
        assertTrue(start[1] is TouchpadMapper.Out.Move)
        assertEquals(TouchpadMapper.Out.Button("left", false), t.onEvent(U, p(160f, 100f), 1700).last())
    }

    @Test fun twoFingerTapRightClicksAndTwoFingerMoveScrolls() {
        val t = m
        t.onEvent(D, p(100f, 100f), 0)
        t.onEvent(PD, listOf(100f to 100f, 200f to 100f), 20)
        assertEquals(listOf(TouchpadMapper.Out.Click("right")), t.onEvent(PU, listOf(100f to 100f, 200f to 100f), 150))
        assertTrue(t.onEvent(U, p(100f, 100f), 160).isEmpty())
        t.onEvent(D, p(100f, 500f), 1000)
        t.onEvent(PD, listOf(100f to 500f, 200f to 500f), 1010)
        val s = t.onEvent(MV, listOf(100f to 400f, 200f to 400f), 1030).single() as TouchpadMapper.Out.Scroll
        assertEquals(-0.1, s.dy, 1e-9)
        assertTrue(t.onEvent(PU, listOf(100f to 400f, 200f to 400f), 1100).none { it is TouchpadMapper.Out.Click })
    }

    @Test fun cancelReleasesADrag() {
        val t = m
        t.onEvent(D, p(0f, 0f), 0)
        t.onEvent(MV, p(100f, 0f), 600)
        assertEquals(listOf(TouchpadMapper.Out.Button("left", false)), t.onEvent(TouchpadMapper.Action.CANCEL, emptyList(), 700))
    }

    @Test fun outputsMapToRemoteMessages() {
        assertEquals("pad", TouchpadMapper.toMessage(TouchpadMapper.Out.Move(1.0, 2.0)).getString("type"))
        assertEquals("down", TouchpadMapper.toMessage(TouchpadMapper.Out.Button("left", true)).getString("phase"))
        assertEquals("wheel", TouchpadMapper.toMessage(TouchpadMapper.Out.Scroll(0.0, 0.1)).getString("type"))
        assertEquals("right", TouchpadMapper.toMessage(TouchpadMapper.Out.Click("right")).getString("button"))
    }
}

/** The phone remote over real sockets on loopback. */
class RemoteLoopbackTest {
    private val loop = InetAddress.getLoopbackAddress()

    private class Tab : RemoteServer.Listener {
        val events = LinkedBlockingQueue<RemoteEvent>()
        val connected = LinkedBlockingQueue<String>()
        @Volatile var token: String? = null
        override fun onEvent(e: RemoteEvent) { events += e }
        override fun onConnected(name: String) { connected += name }
        override fun onTrusted(token: String, issuedNew: Boolean) { this.token = token }
        override fun screen() = Triple("SM-X910", 2960, 1848)
    }

    private class Phone : RemoteClient.Listener {
        val welcome = CountDownLatch(1)
        val closed = CountDownLatch(1)
        @Volatile var target = ""
        @Volatile var token: String? = null
        @Volatile var reason = ""
        @Volatile var rejected = false
        override fun onWelcome(target: String, token: String?, features: Set<String>) { this.target = target; this.token = token; welcome.countDown() }
        override fun onClosed(reason: String, rejected: Boolean) { this.reason = reason; this.rejected = rejected; closed.countDown() }
    }

    private fun server(tab: Tab, trust: DeviceTrust = DeviceTrust()) =
        RemoteServer(PairingGate("246810"), trust, tab, port = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }

    @Test fun pairsOnceThenReconnectsWithTokenAndDeliversInput() {
        val tab = Tab(); val trust = DeviceTrust()
        val srv = server(tab, trust)
        try {
            val ph = Phone()
            val c = RemoteClient(loop.hostAddress!!, srv.boundPort, "SM-G996U", "abcdef0123", "246810", null, ph).apply { start() }
            assertTrue(ph.welcome.await(5, TimeUnit.SECONDS))
            assertEquals("SM-X910", ph.target)
            // The server's callbacks run on its own thread and onConnected comes after onTrusted, so wait for it
            // before reading the server-side token instead of racing the welcome.
            assertEquals("SM-G996U", tab.connected.poll(3, TimeUnit.SECONDS))
            assertNotNull(ph.token); assertEquals(ph.token, tab.token)
            c.send(RemoteControl.pad(4.0, -3.0))
            c.send(RemoteControl.click("left"))
            c.send(RemoteControl.wheel(0.0, 0.2))
            c.send(RemoteControl.text("hi Dexter"))
            c.send(RemoteControl.key("enter"))
            c.send(JSONObject().put("type", "display-mode").put("extend", true))
            c.send(RemoteControl.key("back"))
            val got = (1..6).map { tab.events.poll(3, TimeUnit.SECONDS) }
            assertEquals(listOf(RemoteEvent.Pad(4.0, -3.0), RemoteEvent.Click("left", "click"), RemoteEvent.Wheel(0.0, 0.2),
                RemoteEvent.Text("hi Dexter"), RemoteEvent.Key("enter"), RemoteEvent.Key("back")), got)
            c.close()

            val ph2 = Phone()
            val c2 = RemoteClient(loop.hostAddress!!, srv.boundPort, "SM-G996U", "abcdef0123", null, ph.token, ph2).apply { start() }
            assertTrue(ph2.welcome.await(5, TimeUnit.SECONDS))
            c2.close()
        } finally { srv.stop() }
    }

    @Test fun wrongCodeUnknownTokenAndPlainHelloAreRejected() {
        val srv = server(Tab())
        try {
            val bad = Phone()
            RemoteClient(loop.hostAddress!!, srv.boundPort, "P", "abcdef0123", "000000", null, bad).start()
            assertTrue(bad.closed.await(5, TimeUnit.SECONDS)); assertTrue(bad.rejected); assertTrue(bad.reason.startsWith("wrong pairing code"))

            val unknown = Phone()
            RemoteClient(loop.hostAddress!!, srv.boundPort, "P", "abcdef0123", null, "a".repeat(64), unknown).start()
            assertTrue(unknown.closed.await(5, TimeUnit.SECONDS)); assertEquals("unknown device", unknown.reason)

            Socket(loop, srv.boundPort).use { s ->
                s.soTimeout = 3000
                s.getOutputStream().write(Control.frame(ShareControl.hello(pairCode = "246810", name = "MacBook")))
                val d = DataInputStream(s.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                assertEquals("reject", JSONObject(String(b)).getString("type"))
            }
        } finally { srv.stop() }
    }

    @Test fun oldHostsSayUnsupportedAndThePhoneExplainsTheUpdate() {
        val ss = java.net.ServerSocket(0, 1, loop)
        Thread {
            ss.accept().use { s ->
                val d = DataInputStream(s.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                s.getOutputStream().write(Control.frame(ShareControl.reject("Unsupported protocol 5"))); s.getOutputStream().flush()
                Thread.sleep(200)
            }
        }.start()
        val ph = Phone()
        RemoteClient(loop.hostAddress!!, ss.localPort, "P", "abcdef0123", "123456", null, ph).start()
        assertTrue(ph.closed.await(5, TimeUnit.SECONDS))
        assertTrue(ph.rejected)
        assertTrue(ph.reason.contains("update"))
        ss.close()
    }
}

/** Notifications, clipboard and files over a real phone<->tablet link (share server + viewer connection). */
class PeerExtrasEndToEndTest {
    private val loop = InetAddress.getLoopbackAddress()

    private class Bus : PeerBus.Handler {
        val attached = LinkedBlockingQueue<PeerLink>()
        val detached = LinkedBlockingQueue<PeerLink>()
        val msgs = LinkedBlockingQueue<Pair<String, JSONObject>>()
        override fun onAttached(link: PeerLink) { attached += link }
        override fun onDetached(link: PeerLink) { detached += link }
        override fun onMessage(o: JSONObject, link: PeerLink): Boolean { msgs += link.peerName to o; return o.optString("type") != "file-result" }
    }

    private class Sender : ShareServer.Listener {
        val clipboards = LinkedBlockingQueue<String>()
        val files = LinkedBlockingQueue<String>()
        val saved = ByteArrayOutputStream()
        override fun onInput(e: InputEvent) {}
        override fun onKeyframeRequested() {}
        override fun onViewerChanged(name: String?) {}
        override fun onClipboard(text: String) { clipboards += text }
        override fun incomingFiles() = object : ShareServer.IncomingFiles {
            override fun open(name: String, size: Long) = object : ShareServer.Incoming {
                override fun write(b: ByteArray) { saved.write(b) }
                override fun commit(): String = "Downloads/DexCast/$name"
                override fun abort() {}
            }
        }
        override fun onFileReceived(name: String, savedAs: String) { files += savedAs }
    }

    private class Rx : HostConnection.Listener {
        val welcome = CountDownLatch(1)
        val controls = LinkedBlockingQueue<JSONObject>()
        override fun onWelcome(w: Welcome) { welcome.countDown() }
        override fun onState(both: Boolean, stream: Int) {}
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {}
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) {}
        override fun onControl(o: JSONObject) { controls += o }
    }

    @After fun clear() { PeerBus.handler = null }

    @Test fun notificationsClipboardAndFilesBothWays() {
        val bus = Bus(); PeerBus.handler = bus
        val sender = Sender()
        val srv = ShareServer(PairingGate("135790"), sender, controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000)
            .apply { screenName = "SM-G996U"; start() }
        val rx = Rx()
        val conn = HostConnection(loop.hostAddress!!, srv.boundControlPort, "135790", "SM-X910", 4096, 4096, 120, false, rx,
            proto = Proto14.HELLO_PROTO, wake = false,
            helloExtras = JSONObject().put(PeerDefaults.HELLO_PEER, true).put(PeerDefaults.HELLO_PEER_ID, PeerId.generate()), who = "SM-G996U")
        try {
            conn.start()
            assertTrue(rx.welcome.await(5, TimeUnit.SECONDS))
            val l1 = bus.attached.poll(3, TimeUnit.SECONDS)!!; val l2 = bus.attached.poll(3, TimeUnit.SECONDS)!!
            val serverLink = listOf(l1, l2).first { it.peerName == "SM-X910" }
            val viewerLink = listOf(l1, l2).first { it.peerName == "SM-G996U" }
            assertTrue(ProtoB.NOTIFY in serverLink.peerFeatures)
            assertTrue(ProtoB.NOTIFY in viewerLink.peerFeatures)

            val n = PhoneNotification.of("k1", "com.whatsapp", "WhatsApp", "Mum", "Dinner?", null, true, 1)!!
            assertTrue(serverLink.send(n.encode()))
            val (from, got) = bus.msgs.poll(3, TimeUnit.SECONDS)!!
            assertEquals("SM-G996U", from)
            assertEquals(NotifControl.Event.Post(n), NotifControl.parse(got))
            assertNull("bus messages don't leak to the activity", rx.controls.poll(200, TimeUnit.MILLISECONDS))

            assertTrue(viewerLink.send(NotifControl.reply("k1", "On my way")))
            assertEquals(NotifControl.Event.Reply("k1", "On my way"), NotifControl.parse(bus.msgs.poll(3, TimeUnit.SECONDS)!!.second))
            viewerLink.send(NotifControl.dismiss("k1"))
            assertEquals(NotifControl.Event.Dismiss("k1"), NotifControl.parse(bus.msgs.poll(3, TimeUnit.SECONDS)!!.second))

            viewerLink.send(Control13.clipboard("from tablet"))
            assertEquals("from tablet", bus.msgs.poll(3, TimeUnit.SECONDS)!!.second.getString("text"))
            assertNull(sender.clipboards.poll(200, TimeUnit.MILLISECONDS))
            serverLink.send(Control13.clipboard("from phone"))
            assertEquals("from phone", bus.msgs.poll(3, TimeUnit.SECONDS)!!.second.getString("text"))

            val data = ByteArray(80_000) { (it % 251).toByte() }
            assertTrue(viewerLink.sendFile("photo.jpg", data.size.toLong()) { ByteArrayInputStream(data) })
            assertEquals("Downloads/DexCast/photo.jpg", sender.files.poll(5, TimeUnit.SECONDS))
            assertTrue(sender.saved.toByteArray().contentEquals(data))
            var res: JSONObject? = null
            while (res == null) { val m = bus.msgs.poll(3, TimeUnit.SECONDS) ?: break; if (m.second.optString("type") == "file-result") res = m.second }
            assertEquals(true, res!!.getBoolean("ok"))

            assertTrue(serverLink.sendFile("note.txt", 5) { ByteArrayInputStream("hello".toByteArray()) })
            val types = (1..3).map { bus.msgs.poll(3, TimeUnit.SECONDS)!!.second.getString("type") }
            assertEquals(listOf("file-begin", "file-chunk", "file-end"), types)

            conn.close()
            // One process holds both ends here, so only the newest link is current; it detaches when the viewer closes.
            assertNotNull(bus.detached.poll(3, TimeUnit.SECONDS))
            var waited = 0
            while (PeerBus.link != null && waited++ < 50) Thread.sleep(20)
            assertNull(PeerBus.link)
        } finally { conn.close(); srv.stop() }
    }

    @Test fun aMacViewerWithoutNotifyOnlyGetsDeliberateSends() {
        val bus = Bus(); PeerBus.handler = bus
        val sender = Sender()
        val srv = ShareServer(PairingGate("135790"), sender, controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }
        try {
            Socket(loop, srv.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.getOutputStream().write(Control.frame(ShareControl.hello(pairCode = "135790", name = "MacBook")))
                val d = DataInputStream(c.getInputStream()); val b = ByteArray(d.readInt()); d.readFully(b)
                val w = JSONObject(String(b)).getJSONObject("welcome")
                assertFalse(w.getJSONArray("features").toString().contains(ProtoB.NOTIFY))
                // The Mac rides the bus (so "Send clipboard" and files reach it) but carries no phone features.
                val link = bus.attached.poll(3, TimeUnit.SECONDS)!!
                assertEquals("MacBook", link.peerName)
                assertTrue(link.peerFeatures.isEmpty())
                assertFalse(PeerBus.has(ProtoB.NOTIFY))
                assertFalse(PeerBus.has(ProtoB.CLIP))
                // Its clipboard keeps the 1.3 path (InputService), not the phone<->tablet sync.
                c.getOutputStream().write(Control.frame(Control13.clipboard("mac text")))
                assertEquals("mac text", sender.clipboards.poll(3, TimeUnit.SECONDS))
                // Not negotiated: a Mac's notification answers are dropped.
                c.getOutputStream().write(Control.frame(NotifControl.dismiss("k")))
                // A deliberate send from this device reaches the Mac with the push flag.
                assertTrue(PeerBus.send(ClipPush.message("phone text")))
                var m: JSONObject
                do { m = JSONObject(String(ByteArray(d.readInt()).also { d.readFully(it) })) } while (m.optString("type") != "clipboard")
                assertEquals("phone text", m.getString("text")); assertTrue(ClipPush.isPush(m))
            }
            assertTrue(bus.msgs.isEmpty())
        } finally { srv.stop() }
    }

    @Test fun aMacThatAsksForNotificationsGetsThemAndMayAnswer() {
        val bus = Bus(); PeerBus.handler = bus
        val srv = ShareServer(PairingGate("135790"), Sender(), controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }
        try {
            Socket(loop, srv.boundControlPort).use { c ->
                c.soTimeout = 3000
                c.getOutputStream().write(Control.frame(ShareControl.hello(pairCode = "135790", name = "MacBook").also {
                    it.getJSONObject("hello").put("features", org.json.JSONArray(listOf("audio", ProtoB.NOTIFY)))
                }))
                val d = DataInputStream(c.getInputStream())
                fun next(): JSONObject { val b = ByteArray(d.readInt()); d.readFully(b); return JSONObject(String(b)) }
                val w = next().getJSONObject("welcome")
                assertTrue(ProtoB.features(w.getJSONArray("features")).contains(ProtoB.NOTIFY))
                val link = bus.attached.poll(3, TimeUnit.SECONDS)!!
                assertEquals(setOf(ProtoB.NOTIFY), link.peerFeatures)
                assertTrue(PeerBus.has(ProtoB.NOTIFY))
                assertFalse("no automatic clipboard sync to a Mac", PeerBus.has(ProtoB.CLIP))

                val n = PhoneNotification.of("k1", "com.whatsapp", "WhatsApp", "Sam", "On my way", null, true, 5)!!
                assertTrue(PeerBus.send(n.encode()))
                var posted: JSONObject
                do { posted = next() } while (posted.optString("type") != "notif-post")
                assertEquals(NotifControl.Event.Post(n), NotifControl.parse(posted))

                // A Mac may answer; it may not post notifications of its own.
                c.getOutputStream().write(Control.frame(PhoneNotification.of("x", "com.a", "A", "t", "", null, false, 0)!!.encode()))
                c.getOutputStream().write(Control.frame(NotifControl.reply("k1", "thanks")))
                c.getOutputStream().write(Control.frame(NotifControl.dismiss("k1")))
                val (from, reply) = bus.msgs.poll(3, TimeUnit.SECONDS)!!
                assertEquals("MacBook", from)
                assertEquals(NotifControl.Event.Reply("k1", "thanks"), NotifControl.parse(reply))
                assertEquals(NotifControl.Event.Dismiss("k1"), NotifControl.parse(bus.msgs.poll(3, TimeUnit.SECONDS)!!.second))
                assertNull(bus.msgs.poll(200, TimeUnit.MILLISECONDS))
            }
            assertNotNull(bus.detached.poll(3, TimeUnit.SECONDS))
        } finally { srv.stop() }
    }
}
