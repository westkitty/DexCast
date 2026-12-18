package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.TextView
import android.widget.LinearLayout
import android.widget.ScrollView

/**
 * v7.2: the one DexCast icon. Pick what to do here (it used to be three separate launcher icons).
 * The Current activity card on top says what is running, with its own Stop button next to it.
 */
class HomeActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var form: LinearLayout
    private lateinit var casting: TextView
    private lateinit var viewing: TextView
    private lateinit var stopShare: Button
    private lateinit var stopWatch: View
    private lateinit var deviceDetails: TextView
    private lateinit var updateBanner: Button
    private var availableUpdate: ReleaseUpdate.ReleaseInfo? = null
    private var downloadingUpdate = false
    private var lastAddresses: List<String>? = null
    private val tick = object : Runnable { override fun run() { render(); main.postDelayed(this, 1500) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerReceiver.init(this)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(18), ui.dp(16), ui.dp(18), ui.dp(22)) }
        val scroll = ScrollView(this).apply { setBackgroundColor(BigUi.BG); fitsSystemWindows = true }
        scroll.addView(ui.centeredSetup(form, 920), ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        setContentView(scroll)
        buildHome()
        render()
        checkForAppUpdate()
    }

    override fun onResume() { super.onResume(); main.post(tick) }
    override fun onPause() { main.removeCallbacks(tick); super.onPause() }

    private fun buildHome() {
        form.addView(ui.title("DexCast").apply { isAccessibilityHeading = true })
        updateBanner = ui.studioAction("Update available", "Tap to install", primary = true) { startAppUpdate() }.apply {
            visibility = View.GONE
        }
        form.addView(updateBanner, ui.full())
        val activity = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(ui.dp(14), ui.dp(8), ui.dp(14), ui.dp(12))
            background = ui.studioSurface()
        }
        form.addView(activity, ui.full())
        activity.addView(ui.label("Current activity", 20f).apply { isAccessibilityHeading = true })
        casting = ui.label("", 18f, BigUi.STUDIO_MUTED).apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
        viewing = ui.label("", 18f, BigUi.STUDIO_MUTED).apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }
        stopShare = ui.studioAction(StudioPresentation.STOP_CASTING, danger = true) { act(HomeMenu.Action.STOP_SHARING) }
        stopWatch = ui.studioAction(StudioPresentation.STOP_VIEWING, danger = true) { act(HomeMenu.Action.STOP_WATCHING) }
        activity.addView(casting)
        activity.addView(stopShare, ui.full())
        activity.addView(viewing)
        activity.addView(stopWatch, ui.full())

        form.addView(ui.label("What do you want to do?", 24f).apply { isAccessibilityHeading = true }, ui.full())
        val config = resources.configuration
        val wide = StudioPresentation.twoColumns(config.screenWidthDp, config.fontScale)
        val items = HomeMenu.items(false, false)
        for (pair in items.chunked(if (wide) 2 else 1)) {
            if (!wide) {
                val item = pair.single()
                form.addView(ui.studioAction(item.label, item.hint, item.primary) { act(item.action) }, ui.full())
                continue
            }
            val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; setBaselineAligned(false) }
            form.addView(row, ui.full())
            pair.forEachIndexed { index, item ->
                row.addView(ui.studioAction(item.label, item.hint, item.primary) { act(item.action) },
                    LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f).apply {
                        if (index > 0) marginStart = ui.dp(10)
                    })
            }
            if (pair.size == 1) row.addView(View(this), LinearLayout.LayoutParams(0, 1, 1f).apply { marginStart = ui.dp(10) })
        }
        deviceDetails = ui.label("", 18f, BigUi.STUDIO_MUTED)
        form.addView(deviceDetails, ui.full())
    }

    private fun render() {
        val sharing = ShareService.running
        val camera = ShareService.cameraOn
        val liveCamera = ShareService.cameraLive
        val source = PeerReceiver.source?.name
        val destination = (ShareService.peerViewer ?: ShareService.viewerName).takeIf {
            ShareService.activeServer?.hasViewer == true
        }
        val shareLabel = StudioPresentation.casting(sharing, camera, liveCamera, destination)
        val watchLabel = StudioPresentation.viewing(
            when (PeerReceiver.state) {
                PeerReceiver.State.IDLE -> StudioPresentation.Watch.OFF
                PeerReceiver.State.NEED_CODE -> StudioPresentation.Watch.PAIRING
                PeerReceiver.State.CONNECTING -> StudioPresentation.Watch.CONNECTING
                PeerReceiver.State.VIEWING -> StudioPresentation.Watch.VIEWING
                PeerReceiver.State.LOST -> StudioPresentation.Watch.LOST
            }, source,
        )
        if (casting.text.toString() != shareLabel) casting.text = shareLabel
        // Same privacy cue as the Camera screen: a live camera is never shown in muted grey.
        casting.setTextColor(if (sharing && camera && liveCamera) BigUi.LIVE else BigUi.STUDIO_MUTED)
        if (viewing.text.toString() != watchLabel) viewing.text = watchLabel
        val stopLabel = StudioPresentation.stopShareLabel(camera)
        if (stopShare.text.toString() != stopLabel) stopShare.text = stopLabel
        stopShare.visibility = if (sharing) View.VISIBLE else View.GONE
        stopWatch.visibility = if (PeerReceiver.active) View.VISIBLE else View.GONE
        val ips = lanAddresses()
        if (ips != lastAddresses) {
            lastAddresses = ips
            deviceDetails.text = if (ips.isEmpty()) "No local network address" else "This device · ${ips.joinToString("  ·  ")}"
        }
    }

    private fun lanAddresses(): List<String> = try {
        java.net.NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filter { it is java.net.Inet4Address && isLanAddress(it) }
            .mapNotNull { it.hostAddress }
    } catch (_: Exception) { emptyList() }

    private fun checkForAppUpdate() {
        UpdateChecker.checkForUpdate(this) { release ->
            availableUpdate = release
            if (release != null && !downloadingUpdate) {
                updateBanner.text = "Update to ${release.tagName}\nTap to download and install"
                updateBanner.isEnabled = true
                updateBanner.visibility = View.VISIBLE
            }
        }
    }

    private fun startAppUpdate() {
        val release = availableUpdate ?: return
        if (downloadingUpdate) return
        downloadingUpdate = true
        updateBanner.isEnabled = false
        updateBanner.text = "Downloading ${release.tagName}…"
        UpdateChecker.downloadAndInstall(
            activity = this,
            release = release,
            onProgress = { msg ->
                updateBanner.text = msg
                if (msg.startsWith("Installer opened")) {
                    downloadingUpdate = false
                    updateBanner.isEnabled = true
                }
            },
            onError = { err ->
                downloadingUpdate = false
                updateBanner.isEnabled = true
                updateBanner.text = "Update to ${release.tagName} (retry)\n$err"
            },
        )
    }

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
        out += Item("Phone and tablet", Action.PHONE_TABLET,
            "Cast or view another Android device. Open DexCast on both.", primary = true)
        out += Item("Use as a webcam", Action.CAMERA,
            "Send the front or back camera to the Mac’s Webcam Mixer or another Android device.")
        out += Item("Control a device", Action.REMOTE, "Use this device as a touchpad and keyboard.")
        out += Item("View my Mac", Action.MAC_VIEWER,
            "Choose the Mac and enter its code when pairing.")
        out += Item("Cast this screen to my Mac", Action.SHARE_TO_MAC,
            "On the Mac: DexCast → Tablet → Mac → View Tablet (leave Tablet IP blank).")
        return out
    }
}
