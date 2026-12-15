package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraControlTest {
    @Test fun settingsAndStateRoundTrip() {
        val settings = CameraSettings("front", false, true, CameraPreset.HD30)
        for (type in listOf(CameraControl.COMMAND, CameraControl.STATE)) {
            assertEquals(settings, CameraControl.parse(CameraControl.settings(type, settings), type))
        }
    }

    @Test fun omittedAndUnknownSettingsAreIgnored() {
        val body = JSONObject("""{"type":"cameraControl","cameraControl":{"lens":"wide","torch":false,"preset":"4K"}}""")
        assertEquals(CameraSettings(torch = false), CameraControl.parse(body))
    }
}
