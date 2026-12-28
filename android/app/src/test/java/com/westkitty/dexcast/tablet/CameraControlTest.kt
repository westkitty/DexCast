package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraControlTest {
    @Test fun settingsAndStateRoundTrip() {
        val settings = CameraSettings("front", false, true, CameraPreset.HD30, 90)
        for (type in listOf(CameraControl.COMMAND, CameraControl.STATE)) {
            assertEquals(settings, CameraControl.parse(CameraControl.settings(type, settings), type))
        }
    }

    @Test fun pictureIsUprightHoweverThePhoneIsHeld() {
        // A typical phone: back sensor 90, front sensor 270.
        assertEquals(90, CameraPlan.upright(90, 0, CameraPlan.BACK))
        assertEquals(0, CameraPlan.upright(90, 270, CameraPlan.BACK))
        assertEquals(180, CameraPlan.upright(90, 90, CameraPlan.BACK))
        assertEquals(270, CameraPlan.upright(270, 0, CameraPlan.FRONT))
        assertEquals(0, CameraPlan.upright(270, 270, CameraPlan.FRONT))
    }

    @Test fun tiltSnapsWithoutFlicker() {
        assertEquals(0, CameraPlan.quarterTurn(0, 55))
        assertEquals(90, CameraPlan.quarterTurn(0, 65))
        assertEquals(90, CameraPlan.quarterTurn(90, 40))
        assertEquals(0, CameraPlan.quarterTurn(270, 350))
        assertEquals(270, CameraPlan.quarterTurn(270, -1))
    }

    @Test fun omittedAndUnknownSettingsAreIgnored() {
        val body = JSONObject("""{"type":"cameraControl","cameraControl":{"lens":"wide","torch":false,"preset":"4K"}}""")
        assertEquals(CameraSettings(torch = false), CameraControl.parse(body))
    }
}
