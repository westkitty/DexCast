package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MonitorSwitchTest {
    private val builtIn = DisplayInfo(0, "Built-in Retina Display", 2560, 1664, true, 0.0, 0.0, 1470.0, 956.0)
    private val extRight = DisplayInfo(1, "LG HDR 4K", 3840, 2160, false, 1470.0, -200.0, 1920.0, 1080.0)
    private val extLeft = extRight.copy(frameX = -1920.0)
    private val extAbove = extRight.copy(frameX = 0.0, frameY = -1080.0)

    @Test fun fourFingersSwipeOnceAndOnlyWhenDeliberate() {
        val s = MonitorSwipe(minTravelPx = 200f)
        assertNull(s.onTouch(1, 100f, 100f)); assertNull(s.onTouch(2, 100f, 100f)); assertNull(s.onTouch(3, 100f, 100f))
        assertFalse("three fingers stay with the Mac (Spaces)", s.active)
        assertNull(s.onTouch(4, 100f, 100f)); assertTrue(s.active)
        assertNull(s.onTouch(4, 250f, 110f))                     // not far enough yet
        assertEquals(MonitorSwipe.Dir.RIGHT, s.onTouch(4, 320f, 120f))
        assertNull("fires once per gesture", s.onTouch(4, 600f, 120f))
        assertTrue(s.active)
        assertNull(s.onTouch(0, 0f, 0f)); assertFalse(s.active)
    }

    @Test fun diagonalAndShortSwipesDoNothing() {
        val s = MonitorSwipe(minTravelPx = 200f)
        s.onTouch(4, 0f, 0f)
        assertNull(s.onTouch(4, 220f, 200f))                     // diagonal
        s.onTouch(0, 0f, 0f)
        s.onTouch(4, 0f, 0f)
        assertNull(s.onTouch(4, -150f, 0f))                      // too short
        assertEquals(MonitorSwipe.Dir.LEFT, s.onTouch(4, -230f, 10f))
    }

    @Test fun addingAFingerDoesNotFakeTravel() {
        val s = MonitorSwipe(minTravelPx = 200f)
        s.onTouch(4, 100f, 100f)
        assertNull("a fifth finger shifts the centroid, not the hand", s.onTouch(5, 400f, 100f))
        assertEquals(MonitorSwipe.Dir.UP, s.onTouch(5, 400f, -150f))
    }

    @Test fun swipeTowardTheOtherScreen() {
        val both = listOf(builtIn, extRight)
        assertEquals(MonitorPicker.Pick.Go(1), MonitorPicker.pick(0, MonitorSwipe.Dir.RIGHT, both))
        assertEquals(MonitorPicker.Pick.Go(0), MonitorPicker.pick(1, MonitorSwipe.Dir.LEFT, both))
        assertEquals(MonitorPicker.Pick.NoneThatWay(MonitorSwipe.Dir.RIGHT), MonitorPicker.pick(0, MonitorSwipe.Dir.LEFT, both))
        assertEquals(MonitorPicker.Pick.Go(1), MonitorPicker.pick(0, MonitorSwipe.Dir.LEFT, listOf(builtIn, extLeft)))
        assertEquals(MonitorPicker.Pick.Go(1), MonitorPicker.pick(0, MonitorSwipe.Dir.UP, listOf(builtIn, extAbove)))
        assertEquals(MonitorPicker.Pick.Go(0), MonitorPicker.pick(1, MonitorSwipe.Dir.DOWN, listOf(builtIn, extAbove)))
    }

    @Test fun olderHostsWithoutArrangementJustToggle() {
        val old = listOf(builtIn.copy(frameX = null), extRight.copy(frameX = null))
        assertEquals(MonitorPicker.Pick.Go(1), MonitorPicker.pick(0, MonitorSwipe.Dir.LEFT, old))
        assertEquals(MonitorPicker.Pick.Go(0), MonitorPicker.pick(1, MonitorSwipe.Dir.UP, old))
        assertEquals(MonitorPicker.Pick.NoOther, MonitorPicker.pick(0, MonitorSwipe.Dir.RIGHT, listOf(builtIn)))
    }

    @Test fun labelsReadPlainly() {
        val both = listOf(builtIn, extRight)
        assertEquals("Display 1 · MacBook screen", MonitorPicker.label(builtIn, both))
        assertEquals("Display 2 · External (LG HDR 4K)", MonitorPicker.label(extRight, both))
    }

    @Test fun welcomeParsesWithAndWithoutFrames() {
        val json = org.json.JSONObject("""{"type":"welcome","welcome":{"session":"1","udpPort":1,"tcpVideoPort":2,"codec":"hevc","fps":60,
            "displays":[{"stream":0,"name":"A","width":1,"height":1,"builtin":true},
                        {"stream":1,"name":"B","width":1,"height":1,"builtin":false,"frameX":1470,"frameY":-200,"frameW":1920,"frameH":1080}]}}""")
        val w = Control.parseWelcome(json)
        assertNull(w.displays[0].frameX)
        assertEquals(1470.0, w.displays[1].frameX!!, 0.0)
    }
}
