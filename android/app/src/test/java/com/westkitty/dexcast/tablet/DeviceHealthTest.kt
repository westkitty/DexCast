package com.westkitty.dexcast.tablet

import org.junit.Assert.*
import org.junit.Test

class DeviceHealthTest {
    @Test fun knownValuesAreSentAndUnknownOnesLeftOut() {
        val o = DeviceHealthProbe.message(80, true, 31.5, 0, -55, 866)
        assertEquals("deviceHealth", o.getString("type"))
        val b = o.getJSONObject("deviceHealth")
        assertEquals(80, b.getInt("battery")); assertTrue(b.getBoolean("charging"))
        assertEquals("none", b.getString("thermal")); assertEquals(-55, b.getInt("wifiRssi"))
        val empty = DeviceHealthProbe.message(null, null, null, null, null, null).getJSONObject("deviceHealth")
        assertEquals(0, empty.length())
    }

    @Test fun impossibleValuesAreDropped() {
        val b = DeviceHealthProbe.message(250, null, 400.0, 99, 5, 0).getJSONObject("deviceHealth")
        assertEquals(0, b.length())
    }
}

class PowerPlanTest {
    @Test fun dimsOnlyWhileStreamingAndNotRightAfterATouch() {
        assertEquals(PowerPlan.DIM_LEVEL, PowerPlan.brightness(cameraOn = true, dim = true, msSinceTouch = 20_000))
        assertEquals(PowerPlan.NO_OVERRIDE, PowerPlan.brightness(cameraOn = true, dim = true, msSinceTouch = 1_000))
        assertEquals(PowerPlan.NO_OVERRIDE, PowerPlan.brightness(cameraOn = false, dim = true, msSinceTouch = 20_000))
        assertEquals(PowerPlan.NO_OVERRIDE, PowerPlan.brightness(cameraOn = true, dim = false, msSinceTouch = 20_000))
        assertTrue(PowerPlan.keepScreenOn(true, true)); assertFalse(PowerPlan.keepScreenOn(true, false)); assertFalse(PowerPlan.keepScreenOn(false, true))
    }
}
