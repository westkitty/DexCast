package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class CameraPlanTest {
    private fun s(w: Int, h: Int) = CameraPlan.Size(w, h)

    @Test fun picksTheLargestSizeBothCamerasShareSoFlippingKeepsTheStream() {
        val back = setOf(s(4000, 3000), s(1920, 1080), s(1280, 720), s(640, 480))
        val front = setOf(s(1280, 720), s(640, 480))           // selfie camera without 1080p
        assertEquals(s(1920, 1080), CameraPlan.pick(listOf(back)))
        assertEquals(s(1280, 720), CameraPlan.pick(listOf(back, front)))
    }

    @Test fun fallsBackToTheFirstCameraWhenNothingIsShared() {
        assertEquals(s(1920, 1080), CameraPlan.pick(listOf(setOf(s(1920, 1080)), setOf(s(800, 600)))))
        assertNull(CameraPlan.pick(emptyList()))
        assertNull(CameraPlan.pick(listOf(emptySet())))
        assertNull(CameraPlan.pick(listOf(setOf(s(333, 222)))))
    }

    @Test fun steady30fps() {
        assertEquals(30 to 30, CameraPlan.fpsRange(listOf(15 to 30, 30 to 30, 24 to 24)))
        assertEquals(15 to 30, CameraPlan.fpsRange(listOf(7 to 30, 15 to 30, 60 to 60)))
        assertNull(CameraPlan.fpsRange(listOf(60 to 60)))
    }

    @Test fun macMixerCameraCommands() {
        fun cmd(f: String) = JSONObject().put("type", "camera").put("facing", f)
        assertEquals("front", CameraPlan.command(cmd("front")))
        assertEquals("flip", CameraPlan.command(cmd("flip")))
        assertNull(CameraPlan.command(cmd("sideways")))
        assertNull(CameraPlan.command(JSONObject().put("type", "key").put("facing", "front")))
        assertEquals("front", CameraPlan.apply("back", "flip"))
        assertEquals("back", CameraPlan.apply("front", "flip"))
        assertNull(CameraPlan.apply("back", "back"))           // already there: no reopen
        assertEquals("front", CameraPlan.apply("back", "front"))
    }

    @Test fun cameraRunsOnlyWhileAViewerIsConnected() {
        assertEquals(CameraPlan.Step.NONE, CameraPlan.onViewer(live = false, viewer = null))     // started, nobody yet: stays off
        assertEquals(CameraPlan.Step.OPEN, CameraPlan.onViewer(live = false, viewer = "Mac"))
        assertEquals(CameraPlan.Step.NONE, CameraPlan.onViewer(live = true, viewer = "Mac"))
        assertEquals(CameraPlan.Step.CLOSE, CameraPlan.onViewer(live = true, viewer = null))     // viewer left: camera released
    }

    @Test fun flipSkipsACameraTheDeviceDoesNotHave() {
        assertEquals("front", CameraPlan.next("back", "flip") { true })
        assertNull(CameraPlan.next("back", "flip") { it == "back" })       // no front camera: stay put
        assertNull(CameraPlan.next("back", "back") { true })               // already there
        assertEquals("back", CameraPlan.next("front", "back") { true })
    }

    @Test fun overlayPillSaysReadyWhenTheCameraIsOff() {
        assertEquals("○  Camera ready", OverlayLogic.handleLabel(true, live = false))
        assertEquals("⠿  DexCast", OverlayLogic.handleLabel(false, live = false))
    }

    @Test fun homeStopLabelOnlyClaimsCameraOnWhileLive() {
        assertTrue(HomeMenu.items(true, false, camera = true, cameraLive = true)[0].label.contains("CAMERA ON"))
        assertFalse(HomeMenu.items(true, false, camera = true, cameraLive = false)[0].label.contains("CAMERA ON"))
    }

    @Test fun overlayPillSaysCameraOn() {
        assertEquals("●  CAMERA ON", OverlayLogic.handleLabel(true))
        assertEquals("⠿  DexCast", OverlayLogic.handleLabel(false))
    }
}

class CameraHomeAndManifestTest {
    @Test fun homeOffersTheCameraAndStopSaysCamera() {
        val idle = HomeMenu.items(false, false)
        assertTrue(idle.any { it.action == HomeMenu.Action.CAMERA })
        assertEquals(1, idle.count { it.primary })
        val on = HomeMenu.items(true, false, camera = true)
        assertEquals(HomeMenu.Action.STOP_SHARING, on[0].action)
        assertTrue(on[0].label.contains("CAMERA ON"))
    }

    @Test fun manifestDeclaresCameraPermissionAndServiceType() {
        val f = listOf(File("src/main/AndroidManifest.xml"), File("app/src/main/AndroidManifest.xml")).first { it.exists() }
        val xml = f.readText()
        assertTrue(xml.contains("android.permission.CAMERA\""))
        assertTrue(xml.contains("android.permission.FOREGROUND_SERVICE_CAMERA"))
        assertTrue("camera must stay optional so the APK installs everywhere",
            Regex("hardware.camera.any\"\\s+android:required=\"false\"").containsMatchIn(xml))
        // The screen and the camera are separate services, each allowed only what it uses.
        fun types(service: String) = Regex("android:name=\"\\.$service\"[^>]*foregroundServiceType=\"([^\"]+)\"").find(xml)?.groupValues?.get(1)
        assertEquals("mediaProjection", types("ShareService"))
        assertEquals("camera|microphone", types("CameraShareService"))
        // Android 14 refuses a microphone service type without this permission.
        assertTrue(xml.contains("android.permission.FOREGROUND_SERVICE_MICROPHONE"))
    }
}
