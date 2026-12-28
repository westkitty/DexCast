package com.westkitty.dexcast.tablet

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.PopupMenu
import android.widget.TextView

/**
 * Main launcher screen: clearly labels this Android device and the target MacBook,
 * with a tactile 4-way central cyan knob to pull/drag/push (or tap) into a role:
 * Top = mirror MacBook screen, Right = cast to MacBook,
 * Bottom = webcam for MacBook, Left = webcam mixer.
 */
class HomeActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private val homePrefs by lazy { getSharedPreferences(PREFS_HOME, MODE_PRIVATE) }
    private val macPrefs by lazy { getSharedPreferences("dexcast", MODE_PRIVATE) }

    private lateinit var deviceLabelText: TextView
    private lateinit var macTargetText: TextView
    private lateinit var activeBanner: LinearLayout
    private lateinit var screenRow: SessionRow
    private lateinit var cameraRow: SessionRow
    private lateinit var watchRow: SessionRow
    private lateinit var knobView: RadialRoleKnobView
    private lateinit var updateBanner: Button
    private var availableUpdate: ReleaseUpdate.ReleaseInfo? = null
    private var downloadingUpdate = false

    private var discovery: Discovery? = null
    private var discoveredMacs: List<Pair<String, String>> = emptyList()
    private val tick = object : Runnable { override fun run() { render(); main.postDelayed(this, 1500) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerReceiver.init(this)

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(RadialRoleKnobView.BG_COLOR)
            fitsSystemWindows = true
            setPadding(ui.dp(18), ui.dp(14), ui.dp(18), ui.dp(16))
        }

        // Top bar: clear device label + target MacBook on left, compact Tools menu on right
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }
        val identityCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }

        deviceLabelText = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
            setTextColor(Color.WHITE)
            typeface = Typeface.create("sans-serif-medium", Typeface.BOLD)
            setPadding(ui.dp(4), ui.dp(2), ui.dp(8), ui.dp(2))
            contentDescription = "This device name. Tap to rename."
            setOnClickListener { showRenameDialog() }
        }
        macTargetText = TextView(this).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(Color.rgb(160, 228, 236))
            background = pillDrawable(Color.rgb(38, 48, 56), Color.rgb(66, 98, 108))
            setPadding(ui.dp(12), ui.dp(5), ui.dp(12), ui.dp(5))
            setOnClickListener { startActivity(Intent(this@HomeActivity, MainActivity::class.java)) }
        }
        identityCol.addView(deviceLabelText)
        identityCol.addView(
            macTargetText,
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                topMargin = ui.dp(4)
            },
        )
        topBar.addView(identityCol, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))

        val moreBtn = StudioPressButton(this).apply {
            text = "Tools"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTextColor(Color.rgb(225, 235, 240))
            background = pillDrawable(Color.rgb(42, 46, 56), Color.rgb(84, 96, 112))
            useGlass()
            minHeight = ui.dp(48)
            minimumHeight = ui.dp(48)
            setPadding(ui.dp(16), ui.dp(8), ui.dp(16), ui.dp(8))
            setOnClickListener { openToolsMenu(this) }
        }
        topBar.addView(moreBtn, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            marginStart = ui.dp(10)
        })
        root.addView(topBar, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        // Unobtrusive one-line "Update to vX.Y.Z" pill (hidden unless a newer GitHub release exists)
        updateBanner = Button(this).apply {
            text = "Update available"
            isAllCaps = false
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(Color.WHITE)
            background = pillDrawable(Color.rgb(36, 57, 88), Color.rgb(135, 178, 255))
            minHeight = ui.dp(40)
            minimumHeight = ui.dp(40)
            setPadding(ui.dp(16), ui.dp(4), ui.dp(16), ui.dp(4))
            visibility = View.GONE
            setOnClickListener { startAppUpdate() }
        }
        root.addView(updateBanner, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = ui.dp(8)
            gravity = Gravity.CENTER_HORIZONTAL
        })

        // Compact active-session bar: one line and one stop button for each thing that is running.
        activeBanner = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            background = pillDrawable(Color.rgb(36, 42, 52), Color.rgb(92, 108, 128))
            setPadding(ui.dp(12), ui.dp(8), ui.dp(12), ui.dp(8))
            visibility = View.GONE
        }
        screenRow = SessionRow(StudioPresentation.stopShareLabel(camera = false), HomeMenu.Action.STOP_SHARING)
        cameraRow = SessionRow(StudioPresentation.stopShareLabel(camera = true), HomeMenu.Action.STOP_CAMERA)
        watchRow = SessionRow(StudioPresentation.STOP_VIEWING, HomeMenu.Action.STOP_WATCHING)
        root.addView(activeBanner, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
            topMargin = ui.dp(10)
        })

        // Center hero: tactile 4-way radial role knob
        knobView = RadialRoleKnobView(this) { role -> launchRole(role) }
        root.addView(knobView, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))

        // Subtle one-line guidance footer
        val hint = TextView(this).apply {
            text = "Pull the cyan knob to a role — or tap any pad"
            gravity = Gravity.CENTER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
            setTextColor(Color.rgb(160, 174, 184))
            setPadding(ui.dp(8), ui.dp(4), ui.dp(8), ui.dp(4))
        }
        root.addView(hint, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        setContentView(root)
        discovery = Discovery(this) { hosts ->
            discoveredMacs = hosts
            render()
        }
        render()
        checkForAppUpdate()
    }

    override fun onStart() {
        super.onStart()
        discovery?.start()
    }

    override fun onResume() {
        super.onResume()
        knobView.resetToIdle()
        main.post(tick)
    }

    override fun onPause() {
        main.removeCallbacks(tick)
        super.onPause()
    }

    override fun onStop() {
        discovery?.stop()
        super.onStop()
    }

    private fun pillDrawable(fill: Int, stroke: Int) = GradientDrawable().apply {
        cornerRadius = ui.dp(18).toFloat()
        setColor(fill)
        setStroke(ui.dp(1), stroke)
    }

    /** One running session in the banner: what it is, and its own stop button. */
    private inner class SessionRow(stopLabel: String, action: HomeMenu.Action) {
        private val label = TextView(this@HomeActivity).apply {
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f)
            setTextColor(Color.WHITE)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        private val row = LinearLayout(this@HomeActivity).apply {
            // Large text: the button goes under the words, so neither gets squeezed.
            val stacked = resources.configuration.fontScale > 1.25f
            orientation = if (stacked) LinearLayout.VERTICAL else LinearLayout.HORIZONTAL
            gravity = if (stacked) Gravity.START else Gravity.CENTER_VERTICAL
            setPadding(0, ui.dp(4), 0, ui.dp(4))
            visibility = View.GONE
            addView(label, if (stacked) LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                else LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(compactDangerButton(stopLabel) { act(action) },
                LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply {
                    if (stacked) topMargin = ui.dp(4) else marginStart = ui.dp(8)
                })
        }
        init { activeBanner.addView(row, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)) }

        /** Null hides the row. */
        fun show(text: String?, color: Int = Color.WHITE) {
            row.visibility = if (text == null) View.GONE else View.VISIBLE
            if (text != null && label.text.toString() != text) label.text = text
            label.setTextColor(color)
        }
    }

    private fun compactDangerButton(label: String, onClick: () -> Unit) = Button(this).apply {
        text = label
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(Color.WHITE)
        background = pillDrawable(Color.rgb(138, 38, 46), Color.rgb(255, 120, 120))
        minHeight = ui.dp(48)
        minimumHeight = ui.dp(48)
        setPadding(ui.dp(12), ui.dp(4), ui.dp(12), ui.dp(4))
        setOnClickListener { onClick() }
    }

    private fun render() {
        val customName = homePrefs.getString(KEY_DEVICE_LABEL, null)
        val deviceName = DeviceLabelFormatter.friendlyModelName(Build.MODEL, Build.MANUFACTURER, customName)
        if (deviceLabelText.text.toString() != deviceName) deviceLabelText.text = deviceName

        val savedHost = macPrefs.getString("ip", null)
        val targetLabel = "Target: " + DeviceLabelFormatter.formatMacTarget(discoveredMacs, savedHost)
        if (macTargetText.text.toString() != targetLabel) macTargetText.text = targetLabel

        val cam = ShareService.cam
        val watching = PeerReceiver.active
        screenRow.show(castingText(ShareService.screen, camera = false))
        cameraRow.show(castingText(cam, camera = true), if (cam.cameraLive) BigUi.LIVE else Color.WHITE)
        watchRow.show(if (!watching) null else {
            val watchState = when (PeerReceiver.state) {
                PeerReceiver.State.IDLE -> StudioPresentation.Watch.OFF
                PeerReceiver.State.NEED_CODE -> StudioPresentation.Watch.PAIRING
                PeerReceiver.State.CONNECTING -> StudioPresentation.Watch.CONNECTING
                PeerReceiver.State.VIEWING -> StudioPresentation.Watch.VIEWING
                PeerReceiver.State.LOST -> StudioPresentation.Watch.LOST
            }
            StudioPresentation.viewing(watchState, PeerReceiver.source?.name)
        })
        activeBanner.visibility = if (ShareService.screen.running || cam.running || watching) View.VISIBLE else View.GONE
    }

    /** The banner's words for one share, or null when it isn't running. */
    private fun castingText(share: ShareState, camera: Boolean): String? {
        if (!share.running) return null
        val destination = (share.peerViewer ?: share.viewerName).takeIf { share.activeServer?.hasViewer == true }
        return StudioPresentation.casting(true, camera, share.cameraLive, destination)
    }

    private fun launchRole(role: DeviceRole) {
        when (role) {
            DeviceRole.MIRROR_MACBOOK -> startActivity(Intent(this, MainActivity::class.java))
            // Once paired there is nothing to set up, so go straight to Android's own approval.
            DeviceRole.CAST_TO_MACBOOK -> startActivity(Intent(this, ShareActivity::class.java)
                .putExtra(ShareActivity.EXTRA_DIRECT_REQUEST, ShareService.isPaired(this)))
            DeviceRole.WEBCAM_FOR_MACBOOK -> startActivity(Intent(this, CameraActivity::class.java))
            DeviceRole.WEBCAM_MIXER -> startActivity(
                Intent(this, MainActivity::class.java).putExtra(MainActivity.EXTRA_OPEN_MIXER, true),
            )
        }
    }

    private fun openToolsMenu(anchor: View) {
        val popup = PopupMenu(this, anchor)
        popup.menu.add(0, 1, 0, "Phone ↔ Tablet")
        popup.menu.add(0, 2, 1, "Touchpad & keyboard remote")
        popup.menu.add(0, 3, 2, "Mac connection & pairing")
        popup.menu.add(0, 4, 3, "Rename this device")
        popup.menu.add(0, 5, 4, "Network & IP info")
        popup.menu.add(0, 6, 5, "Appearance · ${StudioAppearance.current(this).title}")
        popup.setOnMenuItemClickListener { item ->
            when (item.itemId) {
                1 -> act(HomeMenu.Action.PHONE_TABLET)
                2 -> act(HomeMenu.Action.REMOTE)
                3 -> act(HomeMenu.Action.MAC_VIEWER)
                4 -> showRenameDialog()
                5 -> showNetworkInfoDialog()
                6 -> {
                    val themes = StudioAppearance.entries
                    AlertDialog.Builder(this)
                        .setTitle("DexCast appearance")
                        .setSingleChoiceItems(themes.map { it.title }.toTypedArray(),
                            themes.indexOf(StudioAppearance.current(this))) { dialog, choice ->
                            StudioAppearance.save(this, themes[choice])
                            (anchor as? StudioPressButton)?.useGlass()
                            anchor.announceForAccessibility("${themes[choice].title} appearance")
                            dialog.dismiss()
                        }
                        .setNegativeButton("Cancel", null)
                        .show()
                }
            }
            true
        }
        popup.show()
    }

    private fun showRenameDialog() {
        val current = homePrefs.getString(KEY_DEVICE_LABEL, "") ?: ""
        val input = EditText(this).apply {
            hint = DeviceLabelFormatter.friendlyModelName(Build.MODEL, Build.MANUFACTURER)
            setText(current)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_CAP_WORDS
            setSingleLine(true)
        }
        AlertDialog.Builder(this)
            .setTitle("Name this device")
            .setMessage("Shown at the top of the main screen so you always know which device you're holding.")
            .setView(input)
            .setPositiveButton("Save") { _, _ ->
                val cleaned = input.text.toString().trim()
                if (cleaned.isEmpty()) {
                    homePrefs.edit().remove(KEY_DEVICE_LABEL).apply()
                } else {
                    homePrefs.edit().putString(KEY_DEVICE_LABEL, cleaned).apply()
                }
                render()
            }
            .setNeutralButton("Use default") { _, _ ->
                homePrefs.edit().remove(KEY_DEVICE_LABEL).apply()
                render()
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun showNetworkInfoDialog() {
        val ips = lanAddresses()
        val ipLine = if (ips.isEmpty()) "No local network address" else ips.joinToString("\n")
        val macsLine = if (discoveredMacs.isEmpty()) {
            "No MacBooks found on Wi-Fi yet"
        } else {
            discoveredMacs.joinToString("\n") { "${it.first} (${it.second})" }
        }
        val model = Build.MODEL ?: "Android"
        val msg = "This device ($model):\n$ipLine\n\nDiscovered MacBooks:\n$macsLine"
        AlertDialog.Builder(this)
            .setTitle("Device & network info")
            .setMessage(msg)
            .setPositiveButton("OK", null)
            .show()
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
                updateBanner.text = "Update to ${release.tagName}  ·  tap to install"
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
                updateBanner.text = "Update to ${release.tagName} (tap to retry)"
                android.widget.Toast.makeText(this, err, android.widget.Toast.LENGTH_LONG).show()
            },
        )
    }

    private fun act(a: HomeMenu.Action) {
        when (a) {
            HomeMenu.Action.STOP_SHARING -> {
                startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_STOP))
                main.postDelayed({ render() }, 400)
            }
            HomeMenu.Action.STOP_CAMERA -> {
                startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_STOP))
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

    companion object {
        private const val PREFS_HOME = "dexcast_home"
        private const val KEY_DEVICE_LABEL = "device_label"
    }
}

/** Pure: what the home screen offers (unit tested). */
object HomeMenu {
    enum class Action { STOP_SHARING, STOP_CAMERA, STOP_WATCHING, PHONE_TABLET, REMOTE, MAC_VIEWER, SHARE_TO_MAC, CAMERA }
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
