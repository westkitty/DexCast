package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.DataInputStream
import java.net.InetAddress
import java.net.Socket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** v7 (protocol 1.5): multi-touch messages, the sender's stroke planner, the receiver keyboard, the receiver service rule. */
class MultiTouchMessageTest {
    @Test fun roundTripsAndParsesThroughShareControl() {
        val m = MultiTouch.message("move", mapOf(1 to (0.75 to 0.5), 0 to (0.25 to 0.5)))
        assertEquals("touch", m.getString("type")); assertEquals("move", m.getString("phase"))
        assertEquals(0, m.getJSONArray("pointers").getJSONObject(0).getInt("id"))   // sorted by id
        assertEquals(0.75, m.getJSONArray("pointers").getJSONObject(1).getDouble("x"), 1e-9)
        val e = ShareControl.parseInput(JSONObject(m.toString())) as InputEvent.Touch
        assertEquals("move", e.phase)
        assertEquals(mapOf(0 to (0.25f to 0.5f), 1 to (0.75f to 0.5f)), e.pointers)
    }

    @Test fun rejectsJunkAndClamps() {
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"hover","pointers":[{"id":0,"x":0,"y":0}]}""")))
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"move","pointers":[]}""")))
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"move","pointers":[{"id":0,"x":0}]}""")))
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"move","pointers":[{"id":99,"x":0,"y":0}]}""")))
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"move","pointers":[{"id":1,"x":0,"y":0},{"id":1,"x":1,"y":1}]}""")))
        val eleven = (0..10).joinToString(",") { """{"id":$it,"x":0.1,"y":0.1}""" }
        assertNull(MultiTouch.parse(JSONObject("""{"type":"touch","phase":"move","pointers":[$eleven]}""")))
        assertEquals(mapOf(0 to (1f to 0f)), MultiTouch.parse(JSONObject("""{"type":"touch","phase":"down","pointers":[{"id":0,"x":7,"y":-3}]}"""))!!.pointers)
        assertEquals(InputEvent.Touch("cancel", emptyMap()), MultiTouch.parse(MultiTouch.message("cancel", emptyMap())))
    }

    @Test fun shareWelcomeAdvertisesTheNewFeaturesAndKeepsTheOldOnes() {
        assertTrue(MultiTouch.FEATURE in Proto14.SHARE_FEATURES && MultiTouch.TYPING in Proto14.SHARE_FEATURES)
        assertTrue(Proto14.SHARE_FEATURES.containsAll(Proto13.FEATURES + listOf("autotune", "record")))
    }
}

class PeerGestureMapperTest {
    private fun p(vararg xs: Pair<Int, Pair<Float, Float>>) = linkedMapOf(*xs)

    @Test fun oneFingerStaysOnTheProvenPointerPath() {
        val m = PeerGestureMapper()
        val a = m.map("down", p(0 to (50f to 50f)), null, 100, 100, 0, multiTouch = true)
        assertEquals("pointer", a.single().getString("type"))
        val b = m.map("move", p(0 to (60f to 50f)), null, 100, 100, 20, true)
        assertEquals("move", b.single().getString("action"))
        val c = m.map("up", p(0 to (60f to 50f)), 0, 100, 100, 30, true)
        assertEquals("up", c.single().getString("action"))
    }

    @Test fun pinchBecomesTouchFramesUntilEveryFingerLifts() {
        val m = PeerGestureMapper()
        m.map("down", p(0 to (40f to 50f)), null, 100, 100, 0, true)
        val start = m.map("pointer-down", p(0 to (40f to 50f), 1 to (60f to 50f)), null, 100, 100, 5, true)
        assertEquals(listOf("pointer", "touch"), start.map { it.getString("type") })
        assertEquals("cancel", start[0].getString("action"))
        assertEquals("down", start[1].getString("phase"))
        assertEquals(2, start[1].getJSONArray("pointers").length())
        assertTrue(m.map("move", p(0 to (39f to 50f), 1 to (61f to 50f)), null, 100, 100, 7, true).isEmpty())   // thinned
        val mv = MultiTouch.parse(m.map("move", p(0 to (30f to 50f), 1 to (70f to 50f)), null, 100, 100, 20, true).single())!!
        assertEquals(0.3f, mv.pointers[0]!!.first, 1e-6f); assertEquals(0.7f, mv.pointers[1]!!.first, 1e-6f)
        // One finger lifts: the next frame no longer has it, the gesture stays multi-touch.
        val lift = MultiTouch.parse(m.map("pointer-up", p(0 to (30f to 50f), 1 to (70f to 50f)), 0, 100, 100, 30, true).single())!!
        assertEquals(setOf(1), lift.pointers.keys)
        val end = MultiTouch.parse(m.map("up", p(1 to (72f to 50f)), 1, 100, 100, 40, true).single())!!
        assertEquals("up", end.phase)
        // Next gesture starts on the one-finger path again.
        assertEquals("pointer", m.map("down", p(0 to (1f to 1f)), null, 100, 100, 50, true).single().getString("type"))
    }

    @Test fun withoutMultiTouchASecondFingerOnlyCancels() {
        val m = PeerGestureMapper()
        m.map("down", p(0 to (40f to 50f)), null, 100, 100, 0, false)
        val r = m.map("pointer-down", p(0 to (40f to 50f), 1 to (60f to 50f)), null, 100, 100, 5, false)
        assertEquals("cancel", r.single().getString("action"))
        assertTrue(m.map("move", p(0 to (10f to 10f), 1 to (20f to 20f)), null, 100, 100, 50, false).isEmpty())
    }
}

class MultiTouchPlannerTest {
    private fun pts(vararg xs: Pair<Int, Pair<Float, Float>>) = linkedMapOf(*xs)

    @Test fun twoFingerPinchChainsContinuedStrokes() {
        val pl = MultiTouchPlanner()
        val s1 = pl.frame(pts(0 to (100f to 500f), 1 to (300f to 500f)), 0, ended = false)!!
        assertEquals(2, s1.strokes.size)
        assertTrue(s1.strokes.all { !it.continues && it.willContinue })
        // While in flight nothing new is planned; points pile up.
        assertNull(pl.frame(pts(0 to (90f to 500f), 1 to (310f to 500f)), 10, false))
        assertNull(pl.frame(pts(0 to (80f to 500f), 1 to (320f to 500f)), 20, false))
        val s2 = pl.completed()!!
        val f0 = s2.strokes.first { it.id == 0 }
        assertTrue(f0.continues && f0.willContinue)
        assertEquals(listOf(100f to 500f, 90f to 500f, 80f to 500f), f0.points)   // starts where the last segment ended
        assertTrue(f0.durationMs in 8..100)
        // Lift both: final segment ends both strokes.
        assertNull(pl.frame(pts(0 to (70f to 500f), 1 to (330f to 500f)), 30, ended = true))
        val s3 = pl.completed()!!
        assertTrue(s3.strokes.all { it.continues && !it.willContinue })
        assertNull(pl.completed())
        assertTrue(pl.finished())
    }

    @Test fun aLiftedFingerEndsWhileTheOtherContinuesAndANewFingerStartsFresh() {
        val pl = MultiTouchPlanner()
        pl.frame(pts(0 to (1f to 1f), 1 to (2f to 2f)), 0, false)
        pl.frame(pts(1 to (3f to 3f)), 10, false)                     // finger 0 lifted
        val s = pl.completed()!!
        assertFalse(s.strokes.first { it.id == 0 }.willContinue)
        assertTrue(s.strokes.first { it.id == 1 }.let { it.continues && it.willContinue })
        pl.frame(pts(1 to (4f to 4f), 2 to (9f to 9f)), 20, false)    // finger 2 lands
        val s2 = pl.completed()!!
        assertEquals(setOf(1, 2), s2.strokes.map { it.id }.toSet())
        assertTrue(s2.strokes.first { it.id == 2 }.let { !it.continues && it.willContinue })
        assertTrue(s2.strokes.first { it.id == 1 }.continues)
    }

    @Test fun replayCoversTheWholeGestureAfterACancel() {
        val pl = MultiTouchPlanner()
        pl.frame(pts(0 to (100f to 100f), 1 to (200f to 100f)), 1000, false)
        pl.cancelled()
        pl.frame(pts(0 to (110f to 100f), 1 to (190f to 100f)), 1050, false)
        assertNull(pl.completed())   // cancelled chains stay stopped
        pl.frame(pts(0 to (120f to 100f), 1 to (180f to 100f)), 1100, ended = true)
        val r = pl.takeReplay()
        assertEquals(setOf(0, 1), r.map { it.id }.toSet())
        val f1 = r.first { it.id == 1 }
        assertEquals(listOf(200f to 100f, 190f to 100f, 180f to 100f), f1.points)
        assertEquals(0L, f1.startMs); assertEquals(100L, f1.durationMs)
        assertFalse(pl.active)
    }

    @Test fun neverMoreThanTheStrokeLimit() {
        val pl = MultiTouchPlanner(maxStrokes = 3)
        val s = pl.frame((0 until 6).associateWith { (it * 10f) to 0f }, 0, false)!!
        assertEquals(3, s.strokes.size)
    }
}

class TypingTranslatorTest {
    private fun summary(m: List<JSONObject>) = m.joinToString(",") { if (it.getString("type") == "text") "t:" + it.getString("text") else "k:" + it.getString("key") }

    @Test fun plainCommitsAndKeys() {
        val t = TypingTranslator()
        assertEquals("t:hi", summary(t.commit("hi")))
        assertEquals("k:backspace,k:backspace", summary(t.deleteBefore(2)))
        assertEquals("k:enter", summary(t.enter()))
        assertEquals("", summary(t.deleteBefore(0)))
    }

    @Test fun composingKeyboardsSendOnlyTheDifference() {
        val t = TypingTranslator()
        assertEquals("t:h", summary(t.setComposing("h")))
        assertEquals("t:e", summary(t.setComposing("he")))
        assertEquals("t:llo", summary(t.setComposing("hello")))
        // Autocorrect replaces the word: back up to the common prefix and type the rest.
        assertEquals("k:backspace,k:backspace,t:p", summary(t.setComposing("help")))
        assertEquals("t: ", summary(t.commit("help ")))
        assertEquals("t:x", summary(t.setComposing("x")))   // new word starts fresh
        t.finishComposing()
        assertEquals("t:y", summary(t.setComposing("y")))
    }

    @Test fun deletingInsideAComposedWordStaysInStep() {
        val t = TypingTranslator()
        t.setComposing("cat")
        assertEquals("k:backspace", summary(t.deleteBefore(1)))
        assertEquals("t:r", summary(t.setComposing("car")))
    }

    @Test fun parsesOnTheSenderAsTheExistingTextAndKeyEvents() {
        val t = TypingTranslator()
        assertEquals(InputEvent.Text("ok"), ShareControl.parseInput(t.commit("ok").single()))
        assertEquals(InputEvent.Key("enter"), ShareControl.parseInput(t.enter().single()))
        assertEquals(InputEvent.Key("backspace"), ShareControl.parseInput(t.deleteBefore(1).single()))
    }
}

class ReceiverPolicyTest {
    @Test fun runsWhenAnyReasonHolds() {
        assertFalse(ReceiverPolicy.shouldRun(alwaysReady = false, screenOpen = false, sessionActive = false))
        assertTrue(ReceiverPolicy.shouldRun(true, false, false))
        assertTrue(ReceiverPolicy.shouldRun(false, true, false))
        assertTrue(ReceiverPolicy.shouldRun(false, false, true))   // leaving the viewer keeps the session
    }
}

/** The receiver's real connection sends multi-touch and typing; the sender's real share server delivers them. */
class PeerInputEndToEndTest {
    private val loop = InetAddress.getLoopbackAddress()

    @Test fun touchFramesAndTypingReachTheSender() {
        val inputs = LinkedBlockingQueue<InputEvent>()
        val srv = ShareServer(PairingGate("246802"), object : ShareServer.Listener {
            override fun onInput(e: InputEvent) { inputs += e }
            override fun onKeyframeRequested() {}
            override fun onViewerChanged(name: String?) {}
        }, controlPort = 0, udpPort = 0, bindAddress = loop, silenceTimeoutMs = 3000).apply { start() }
        try {
            val welcome = CountDownLatch(1)
            val c = HostConnection(loop.hostAddress!!, srv.boundControlPort, "246802", "SM-G996U", 4096, 4096, 120, false,
                object : HostConnection.Listener {
                    override fun onWelcome(w: Welcome) { welcome.countDown() }
                    override fun onState(both: Boolean, stream: Int) {}
                    override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {}
                    override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) {}
                    override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {}
                }, proto = Proto14.HELLO_PROTO, wake = false,
                helloExtras = JSONObject().put(PeerDefaults.HELLO_PEER, true), who = "SM-X910")
            c.start()
            assertTrue(welcome.await(5, TimeUnit.SECONDS))
            assertTrue(c.has(MultiTouch.FEATURE) && c.has(MultiTouch.TYPING))
            val g = PeerGestureMapper()
            g.map("down", linkedMapOf(0 to (40f to 50f)), null, 100, 100, 0, true).forEach(c::sendRaw)
            g.map("pointer-down", linkedMapOf(0 to (40f to 50f), 1 to (60f to 50f)), null, 100, 100, 5, true).forEach(c::sendRaw)
            assertEquals("down", (inputs.poll(3, TimeUnit.SECONDS) as InputEvent.Pointer).action)
            assertEquals("cancel", (inputs.poll(3, TimeUnit.SECONDS) as InputEvent.Pointer).action)
            val t = inputs.poll(3, TimeUnit.SECONDS) as InputEvent.Touch
            assertEquals("down", t.phase); assertEquals(2, t.pointers.size)
            TypingTranslator().let { tt -> (tt.setComposing("hel") + tt.commit("hello") + tt.enter()).forEach(c::sendRaw) }
            assertEquals(InputEvent.Text("hel"), inputs.poll(3, TimeUnit.SECONDS))
            assertEquals(InputEvent.Text("lo"), inputs.poll(3, TimeUnit.SECONDS))
            assertEquals(InputEvent.Key("enter"), inputs.poll(3, TimeUnit.SECONDS))
            c.close("done", ReconnectPolicy.Cause.USER)
        } finally { srv.stop() }
    }
}
