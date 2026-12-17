package com.westkitty.dexcast.tablet

import java.net.InetSocketAddress
import java.net.Socket

/**
 * "View my Mac" with the USB box ticked: try the cable first (adb reverse puts the Mac on 127.0.0.1), and when
 * nothing answers there within [USB_PROBE_MS], fall back to Wi-Fi by itself: the typed address, or the one Mac
 * Bonjour found. Pure except [reachable], so the choice is unit tested.
 */
object ConnectRoute {
    const val USB_HOST = "127.0.0.1"
    const val USB_PROBE_MS = 1500

    data class Plan(val host: String, val port: Int, val usb: Boolean, val status: String)

    const val CHECKING_USB = "Checking the USB cable…"
    const val NO_ROUTE = "USB not found, and no Mac on Wi-Fi yet. Check the cable and \"Use USB cable\" on the Mac, or pick a Mac above."

    private fun isLoopback(host: String) = host == "localhost" || host == "::1" || host.startsWith("127.")

    /**
     * Where to connect. USB when it answered; otherwise a Wi-Fi address: the typed one wins, then the single Mac
     * found on the network (with several, guessing could reach the wrong Mac, so the user picks). Null: nowhere.
     */
    fun plan(usbReachable: Boolean, usbPort: Int, typed: Pair<String, Int>?, discovered: List<Pair<String, Int>>): Plan? {
        if (usbReachable) return Plan(USB_HOST, usbPort, true, "Connecting over USB…")
        val wifi = typed?.takeIf { !isLoopback(it.first) }
            ?: discovered.filter { !isLoopback(it.first) }.distinct().singleOrNull()
            ?: return null
        return Plan(wifi.first, wifi.second, false, "USB not found, trying Wi-Fi (" + wifi.first + ")…")
    }

    /** Blocking TCP check. Call off the main thread. */
    fun reachable(host: String, port: Int, timeoutMs: Int = USB_PROBE_MS): Boolean = try {
        Socket().use { it.connect(InetSocketAddress(host, port), timeoutMs); true }
    } catch (_: Exception) { false }
}
