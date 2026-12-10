package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.ScrollView

/**
 * v7.2: the one DexCast icon. Pick what to do here (it used to be three separate launcher icons).
 * When something is running, the first button stops it.
 */
class HomeActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var form: LinearLayout
    private val tick = object : Runnable { override fun run() { render(); main.postDelayed(this, 1500) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerReceiver.init(this)
        // First run: allow the notification that keeps casting alive and lets you stop it (Android 13+).
        if (android.os.Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) != android.content.pm.PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(android.Manifest.permission.POST_NOTIFICATIONS), 71)
        }
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(28), ui.dp(28), ui.dp(28), ui.dp(28)) }
        val scroll = ScrollView(this).apply { setBackgroundColor(BigUi.BG); fitsSystemWindows = true }
        scroll.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        setContentView(scroll)
    }

    override fun onResume() { super.onResume(); main.post(tick) }
    override fun onPause() { main.removeCallbacks(tick); super.onPause() }

    private fun render() {
        form.removeAllViews()
        form.addView(ui.title("DexCast"))
        val ips = lanAddresses()
        if (ips.isNotEmpty()) form.addView(ui.label("This device: ${ips.joinToString("  ·  ")}", 18f, BigUi.SOFT))
        for (item in HomeMenu.items(ShareService.running, PeerReceiver.active, ShareService.cameraOn, ShareService.cameraLive)) {
            val b = if (item.danger) ui.bigButton(item.label, BigUi.DANGER) { act(item.action) }
                    else if (item.primary) ui.bigButton(item.label) { act(item.action) }
                    else ui.smallButton(item.label) { act(item.action) }
            form.addView(b, ui.full())
            if (item.hint.isNotEmpty()) form.addView(ui.label(item.hint, 18f, BigUi.SOFT))
        }
    }

    private fun lanAddresses(): List<String> = try {
        java.net.NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filter { it is java.net.Inet4Address && isLanAddress(it) }
            .mapNotNull { it.hostAddress }
    } catch (_: Exception) { emptyList() }

    private fun act(a: HomeMenu.Action) {
        when (a) {
            HomeMenu.Action.STOP_SHARING -> {
                startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_STOP))
                main.postDelayed({ render() }, 400)
            }
            HomeMenu.Action.STOP_WATCHING -> { PeerReceiver.stop(); main.postDelayed({ render() }, 400) }
            HomeMenu.Action.PHONE_TABLET -> startActivity(Intent(this, PeerActivity::class.java))
            HomeMenu.Action.REMOTE -> startActivity(Intent(this, RemoteActivity::class.java))
            HomeMenu.Action.MAC_VIEWER -> startActivity(Intent(this, MainActivity::class.java))
            HomeMenu.Action.SHARE_TO_MAC -> startActivity(Intent(this, ShareActivity::class.java))
            HomeMenu.Action.CAMERA -> startActivity(Intent(this, CameraActivity::class.java))
        }
    }
}

/** Pure: what the home screen offers (unit tested). */
object HomeMenu {
    enum class Action { STOP_SHARING, STOP_WATCHING, PHONE_TABLET, REMOTE, MAC_VIEWER, SHARE_TO_MAC, CAMERA }
    data class Item(val label: String, val action: Action, val hint: String = "", val primary: Boolean = false, val danger: Boolean = false)

    fun items(sharing: Boolean, watching: Boolean, camera: Boolean = false, cameraLive: Boolean = true): List<Item> {
        val out = ArrayList<Item>()
        if (sharing) out += Item(if (camera && cameraLive) "■ Stop camera (● CAMERA ON)" else if (camera) "■ Stop camera (ready, off)" else "■ Stop casting this screen", Action.STOP_SHARING, danger = true)
        if (watching) out += Item("■ Stop watching the other device", Action.STOP_WATCHING, danger = true)
        out += Item("Phone ↔ Tablet", Action.PHONE_TABLET,
            "Cast this screen to your other phone/tablet, or watch it here. Open this on BOTH devices.", primary = true)
        out += Item("Camera: use as a webcam", Action.CAMERA,
            "Front or back camera for the Mac's Webcam Mixer (Zoom, Brave, Jitsi), or to watch on your other phone/tablet.")
        out += Item("Remote: use this as a touchpad", Action.REMOTE)
        out += Item("Show my Mac's screen here", Action.MAC_VIEWER,
            "On the Mac: DexCast → Mac → Tablet → Start casting. Then tap this and enter the 6-digit code the Mac shows (first time only).")
        out += Item("Share this screen to my Mac", Action.SHARE_TO_MAC,
            "On the Mac: DexCast → Tablet → Mac → View Tablet (leave Tablet IP blank).")
        return out
    }
}
