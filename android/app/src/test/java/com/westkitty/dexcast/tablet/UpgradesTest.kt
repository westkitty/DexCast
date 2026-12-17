package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket

/** v0.9 upgrades: home/notification wording, Mac notification negotiation, clipboard push, USB-to-Wi-Fi fallback. */
class UpgradesTest {
    @Test fun homeStopButtonMatchesTheCameraScreen() {
        assertEquals(StudioPresentation.STOP_CAMERA, StudioPresentation.stopShareLabel(camera = true))
        assertEquals("Stop camera", StudioPresentation.stopShareLabel(camera = true))
        assertEquals(StudioPresentation.STOP_CASTING, StudioPresentation.stopShareLabel(camera = false))
    }

    @Test fun sendClipboardShowsForAnyViewerIncludingTheMac() {
        assertEquals(StudioPresentation.SEND_CLIPBOARD, StudioPresentation.shareThirdAction("MacBook Air"))
        assertEquals(StudioPresentation.SEND_CLIPBOARD, StudioPresentation.shareThirdAction("SM-X910"))
        assertEquals(StudioPresentation.RECORD, StudioPresentation.shareThirdAction(null))
        assertEquals(StudioPresentation.RECORD, StudioPresentation.shareThirdAction("  "))
    }

    @Test fun macLinkCarriesNotificationsOnlyWhenAsked() {
        assertEquals(setOf(ProtoB.NOTIFY), ProtoB.macLinkFeatures(setOf("audio", "files", ProtoB.NOTIFY)))
        assertTrue(ProtoB.macLinkFeatures(setOf("audio", "files", ProtoB.CLIP)).isEmpty())
        assertTrue(ProtoB.macMayAnswer(setOf(ProtoB.NOTIFY), "notif-reply"))
        assertTrue(ProtoB.macMayAnswer(setOf(ProtoB.NOTIFY), "notif-dismiss"))
        assertFalse(ProtoB.macMayAnswer(setOf(ProtoB.NOTIFY), "notif-post"))
        assertFalse(ProtoB.macMayAnswer(emptySet(), "notif-reply"))
        assertEquals("notify", ProtoB.NOTIFY)   // the Mac's PhoneNotify.feature
    }

    @Test fun clipboardPushIsAPlainClipboardMessagePlusAFlag() {
        val m = ClipPush.message("hello")
        assertEquals("clipboard", m.getString("type"))
        assertEquals("hello", m.getString("text"))
        assertTrue(ClipPush.isPush(m))
        assertFalse(ClipPush.isPush(Control13.clipboard("hello")))
        assertFalse(ClipPush.isPush(JSONObject().put("type", "text").put("push", true)))
        // Phones and tablets read it like any clipboard message.
        assertEquals("hello", ClipSync().incoming(m.optString("text")))
    }

    @Test fun usbWinsWhenItAnswers() {
        val p = ConnectRoute.plan(true, 47110, "10.0.0.42" to 47110, listOf("10.0.0.9" to 47110))!!
        assertEquals(ConnectRoute.USB_HOST, p.host); assertTrue(p.usb); assertEquals(47110, p.port)
    }

    @Test fun noUsbFallsBackToTheTypedAddressThenTheOnlyMacFound() {
        val typed = ConnectRoute.plan(false, 47110, "10.0.0.42" to 47115, listOf("10.0.0.9" to 47110))!!
        assertEquals("10.0.0.42", typed.host); assertEquals(47115, typed.port); assertFalse(typed.usb)
        assertTrue(typed.status.startsWith("USB not found, trying Wi-Fi"))
        val found = ConnectRoute.plan(false, 47110, null, listOf("10.0.0.9" to 47110, "10.0.0.9" to 47110))!!
        assertEquals("10.0.0.9", found.host); assertFalse(found.usb)
        // A loopback "typed" address is the USB route itself, not Wi-Fi.
        assertEquals("10.0.0.9", ConnectRoute.plan(false, 47110, "127.0.0.1" to 47110, listOf("10.0.0.9" to 47110))!!.host)
    }

    @Test fun noUsbAndNoClearWifiTargetMeansAsk() {
        assertNull(ConnectRoute.plan(false, 47110, null, emptyList()))
        assertNull("two Macs: don't guess", ConnectRoute.plan(false, 47110, null, listOf("10.0.0.9" to 47110, "10.0.0.10" to 47110)))
    }

    @Test fun reachableProbesWithATimeout() {
        val loop = InetAddress.getLoopbackAddress().hostAddress!!
        ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { s ->
            assertTrue(ConnectRoute.reachable(loop, s.localPort, 1500))
        }
        val closedPort = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { it.localPort }
        val t0 = System.nanoTime()
        assertFalse(ConnectRoute.reachable(loop, closedPort, 1500))
        assertTrue("a refused port answers quickly", (System.nanoTime() - t0) / 1_000_000 < 3000)
    }
}
