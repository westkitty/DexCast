package com.westkitty.dexcast.tablet

import com.westkitty.dexcast.tablet.MacTouchMapper.Action
import com.westkitty.dexcast.tablet.MacTouchMapper.Out
import com.westkitty.dexcast.tablet.MacTouchMapper.P
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class V5Test {
    // Same golden JSON as tablet/host/Tests/DexMirrorProtocolTests/V5Tests.swift.
    @Test fun penGolden() {
        val golden = JSONObject("""{"type":"pen","phase":"down","x":0.5,"y":0.25,"stream":0,"pressure":0.75,"tiltX":0.1,"tiltY":-0.2,"rotation":45,"barrel":false}""")
        assertTrue(golden.similar(Control14.pen("down", 0.5, 0.25, 0, 0.75, 0.1, -0.2, 45.0, false)))
    }

    @Test fun mouseGolden() {
        val golden = JSONObject("""{"type":"mouse","phase":"up","x":1,"y":0,"stream":1,"button":"left"}""")
        assertTrue(golden.similar(Control14.mouse("up", 1.0, 0.0, 1)))
    }

    @Test fun autoQualityGoldenAndFallback() {
        val golden = JSONObject("""{"type":"quality","preset":"balanced","auto":true}""")
        val m = Control14.autoQuality(QualityPreset.BALANCED)
        assertTrue(golden.similar(m))
        assertTrue(Control14.isAuto(m))
        // A 1.3 peer reads only the preset.
        assertEquals(QualityPreset.BALANCED, QualityPreset.parse(m.optString("preset")))
        assertTrue(!Control14.isAuto(JSONObject("""{"type":"quality","preset":"fast"}""")))
    }

    @Test fun otherMessages() {
        assertEquals("gesture", Control14.zoom("change", 1.5).getString("type"))
        assertEquals("zoom", Control14.zoom("change", 1.5).getString("kind"))
        assertEquals("up", Control14.swipe("up").getString("dir"))
        assertEquals("wake", Control14.wake().getString("type"))
        assertEquals(true, Control14.displayMode(true).getBoolean("extend"))
        assertEquals("display-mode", Control14.displayMode(false).getString("type"))
        assertEquals(-3.0, Control14.wheel(0.5, 0.5, 0, 0.0, -3.0).getDouble("dy"), 0.0)
    }

    @Test fun features() {
        assertTrue(Proto14.SHARE_FEATURES.containsAll(Proto13.FEATURES))
        assertTrue("autotune" in Proto14.SHARE_FEATURES && "record" in Proto14.SHARE_FEATURES)
        assertTrue(listOf("input", "pen", "gestures", "wake", "extend", "window").all { it in Proto14.VIEWER_FEATURES })
    }

    @Test fun penTilt() {
        val (x0, y0, _) = PenMath.tilt(0f, 1f)
        assertEquals(0.0, x0, 1e-9); assertEquals(0.0, y0, 1e-9)
        val (x1, y1, r1) = PenMath.tilt((Math.PI / 2).toFloat(), (Math.PI / 2).toFloat())
        assertEquals(1.0, x1, 1e-6); assertEquals(0.0, y1, 1e-6); assertEquals(90.0, r1, 1e-4)
        val (_, y2, _) = PenMath.tilt((Math.PI / 2).toFloat(), 0f)
        assertEquals(-1.0, y2, 1e-6)
        val (_, _, r3) = PenMath.tilt(0.3f, (-Math.PI / 2).toFloat())
        assertEquals(270.0, r3, 1e-4)
        assertEquals(1.0, PenMath.pressure(1.7f), 0.0)
        assertEquals(0.0, PenMath.pressure(Float.NaN), 0.0)
    }

    @Test fun autoTunerStepsDownAndUp() {
        val t = AutoTuner()
        assertEquals(16_000_000, t.level.bitrate)
        assertNull(t.update(3.0, 20.0))
        assertEquals(12_000_000, t.update(3.0, 20.0)?.bitrate)
        // Cooldown: the next bad second can't step again.
        assertNull(t.update(3.0, 20.0))
        // Severe drops two steps.
        assertEquals(5_000_000, t.update(20.0, 20.0)?.bitrate)
        assertEquals(0.67, t.level.scale, 0.0)
        var up: AutoTuner.Level? = null
        repeat(6) { up = t.update(0.0, 10.0) ?: up }
        assertEquals(8_000_000, up?.bitrate)
        repeat(100) { t.update(0.0, 10.0) }
        assertEquals(0, t.index)
        repeat(100) { t.update(50.0, 500.0) }
        assertEquals(AutoTuner.TABLET_LADDER.size - 1, t.index)
    }

    @Test fun wakeOnLan() {
        val mac = WakeOnLan.parseMac("a4:83:e7:01:02:ff")
        assertNotNull(mac)
        val p = WakeOnLan.magicPacket(mac!!)
        assertEquals(102, p.size)
        assertTrue((0 until 6).all { p[it] == 0xFF.toByte() })
        assertArrayEquals(mac, p.copyOfRange(96, 102))
        assertNull(WakeOnLan.parseMac("00:00:00:00:00:00"))
        assertNull(WakeOnLan.parseMac("zz:83:e7:01:02:ff"))
        assertNull(WakeOnLan.parseMac(null))
    }

    @Test fun annexB() {
        val sc4 = byteArrayOf(0, 0, 0, 1); val sc3 = byteArrayOf(0, 0, 1)
        val vps = byteArrayOf(0x40, 1, 2); val sps = byteArrayOf(0x42, 3); val pps = byteArrayOf(0x44, 4); val idr = byteArrayOf(0x26, 9, 9)
        val frame = sc4 + vps + sc4 + sps + sc3 + pps + sc4 + idr
        assertEquals(4, MuxConfig.split(frame).size)
        val csd = MuxConfig.codecConfig(frame, hevc = true)!!
        assertEquals(1, csd.size)
        assertArrayEquals(sc4 + vps + sc4 + sps + sc4 + pps, csd[0])
        assertNull(MuxConfig.codecConfig(sc4 + idr, hevc = true))
        val avc = sc4 + byteArrayOf(0x67, 1) + sc4 + byteArrayOf(0x68, 2) + sc4 + byteArrayOf(0x65, 3)
        assertEquals(2, MuxConfig.codecConfig(avc, hevc = false)!!.size)
        assertArrayEquals(byteArrayOf(0x11, 0x90.toByte()), MuxConfig.aacConfig(48000, 2))
        assertArrayEquals(byteArrayOf(0x12, 0x10), MuxConfig.aacConfig(44100, 2))
    }

    private fun p(x: Float, y: Float) = P(x / 1000.0, y / 1000.0, x, y)
    private val mapper get() = MacTouchMapper(slopPx = 10f, swipeMinPx = 100f)

    @Test fun tapIsAClick() {
        val m = mapper
        assertTrue(m.onEvent(Action.DOWN, listOf(p(100f, 100f)), 0).isEmpty())
        val out = m.onEvent(Action.UP, emptyList(), 80)
        assertEquals(listOf(Out.Mouse("down", 0.1, 0.1), Out.Mouse("up", 0.1, 0.1)), out)
    }

    @Test fun dragIsDownMoveUp() {
        val m = mapper
        m.onEvent(Action.DOWN, listOf(p(100f, 100f)), 0)
        assertTrue(m.onEvent(Action.MOVE, listOf(p(103f, 100f)), 10).isEmpty())
        val o = m.onEvent(Action.MOVE, listOf(p(200f, 100f)), 20)
        assertEquals(Out.Mouse("down", 0.1, 0.1), o[0])
        assertEquals(Out.Mouse("move", 0.2, 0.1), o[1])
        assertEquals(listOf(Out.Mouse("up", 0.2, 0.1)), m.onEvent(Action.UP, emptyList(), 30))
    }

    @Test fun holdIsRightClick() {
        val m = mapper
        m.onEvent(Action.DOWN, listOf(p(100f, 100f)), 0)
        assertTrue(m.onTick(300).isEmpty())
        val o = m.onTick(600)
        assertEquals("right", (o[0] as Out.Mouse).button)
        assertTrue(m.onEvent(Action.UP, emptyList(), 700).isEmpty())
    }

    @Test fun twoFingerScrollAndTap() {
        val m = mapper
        m.onEvent(Action.DOWN, listOf(p(100f, 100f)), 0)
        m.onEvent(Action.POINTER_DOWN, listOf(p(100f, 100f), p(200f, 100f)), 5)
        val o = m.onEvent(Action.MOVE, listOf(p(100f, 150f), p(200f, 150f)), 20)
        val w = o.single() as Out.Wheel
        assertEquals(0.05, w.dy, 1e-9)
        val o2 = m.onEvent(Action.MOVE, listOf(p(100f, 160f), p(200f, 160f)), 30).single() as Out.Wheel
        assertEquals(0.01, o2.dy, 1e-9)
        m.onEvent(Action.POINTER_UP, listOf(p(100f, 160f)), 40)
        assertTrue(m.onEvent(Action.UP, emptyList(), 50).isEmpty())

        val t = mapper
        t.onEvent(Action.DOWN, listOf(p(100f, 100f)), 0)
        t.onEvent(Action.POINTER_DOWN, listOf(p(100f, 100f), p(200f, 100f)), 5)
        t.onEvent(Action.POINTER_UP, listOf(p(100f, 100f)), 100)
        val tap = t.onEvent(Action.UP, emptyList(), 120)
        assertEquals(2, tap.size)
        val r = tap[0] as Out.Mouse
        assertEquals("right", r.button); assertEquals("down", r.phase); assertEquals(0.15, r.x, 1e-9)
    }

    @Test fun pinchIsZoom() {
        val m = mapper
        m.onEvent(Action.DOWN, listOf(p(400f, 400f)), 0)
        m.onEvent(Action.POINTER_DOWN, listOf(p(400f, 400f), p(600f, 400f)), 5)
        val o = m.onEvent(Action.MOVE, listOf(p(350f, 400f), p(650f, 400f)), 20)
        assertEquals(Out.Zoom("begin", 1.0), o[0])
        assertEquals(1.5, (o[1] as Out.Zoom).scale, 1e-6)
        m.onEvent(Action.MOVE, listOf(p(300f, 400f), p(700f, 400f)), 30)
        val end = m.onEvent(Action.POINTER_UP, listOf(p(300f, 400f)), 40)
        assertEquals(listOf(Out.Zoom("end", 1.0)), end)
        assertTrue(m.onEvent(Action.UP, emptyList(), 50).isEmpty())
    }

    @Test fun threeFingerSwipes() {
        for ((dx, dy, dir) in listOf(Triple(0f, -300f, "up"), Triple(0f, 300f, "down"), Triple(-300f, 0f, "left"), Triple(300f, 0f, "right"))) {
            val m = mapper
            val start = listOf(p(400f, 400f), p(500f, 400f), p(600f, 400f))
            m.onEvent(Action.DOWN, start.take(1), 0)
            m.onEvent(Action.POINTER_DOWN, start.take(2), 2)
            m.onEvent(Action.POINTER_DOWN, start, 4)
            val moved = start.map { p(it.px + dx, it.py + dy) }
            m.onEvent(Action.MOVE, moved, 50)
            val o = m.onEvent(Action.POINTER_UP, moved.take(2), 60)
            assertEquals(listOf(Out.Swipe(dir)), o)
            m.onEvent(Action.POINTER_UP, moved.take(1), 61)
            assertTrue(m.onEvent(Action.UP, emptyList(), 62).isEmpty())
        }
        // Too short: nothing.
        val m = mapper
        val s = listOf(p(400f, 400f), p(500f, 400f), p(600f, 400f))
        m.onEvent(Action.DOWN, s.take(1), 0); m.onEvent(Action.POINTER_DOWN, s.take(2), 1); m.onEvent(Action.POINTER_DOWN, s, 2)
        m.onEvent(Action.MOVE, s.map { p(it.px + 20, it.py) }, 10)
        assertTrue(m.onEvent(Action.POINTER_UP, s.take(2), 20).isEmpty())
    }
}
