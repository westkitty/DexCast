package com.westkitty.dexcast.tablet

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.TypedValue
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.net.Inet4Address
import java.net.NetworkInterface

/** "Tablet -> Mac": share this screen to DexCast on the Mac and let the Mac control it. */
class ShareActivity : Activity() {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var codeText: TextView
    private lateinit var statusText: TextView
    private lateinit var inputText: TextView
    private lateinit var addrText: TextView
    private lateinit var promptText: TextView
    private lateinit var codeHint: TextView
    private lateinit var controlSetup: LinearLayout
    private lateinit var startButton: Button
    private lateinit var recordButton: Button
    private lateinit var extraText: TextView
    private var lastSentClip: String? = null
    private lateinit var forgetButton: Button
    private lateinit var overlayButton: Button
    private lateinit var readySwitch: android.widget.CheckBox
    private var capturePending = false

    private val tick = object : Runnable {
        override fun run() { refresh(); main.postDelayed(this, 1000) }
    }

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()
    private fun label(t: String, size: Float, color: Int = Color.WHITE) = TextView(this).apply {
        text = t; textSize = size; setTextColor(color); setPadding(0, dp(6), 0, dp(6))
    }
    private fun button(t: String, onClick: () -> Unit) = Button(this).apply { text = t; textSize = 18f; isAllCaps = false; setOnClickListener { onClick() } }

    private fun heading(t: String, size: Float) = label(t, size).apply {
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        if (Build.VERSION.SDK_INT >= 28) isAccessibilityHeading = true
    }
    private fun full() = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(8) }
    private fun show(v: android.view.View, on: Boolean) { v.visibility = if (on) android.view.View.VISIBLE else android.view.View.GONE }
    /** Only touch the view on a real change, so TalkBack doesn't repeat the status every second. */
    private fun set(v: TextView, s: String) { if (v.text.toString() != s) v.text = s }

    private fun confirmForget() {
        android.app.AlertDialog.Builder(this)
            .setTitle("Forget this Mac?")
            .setMessage("You will need a new code to share with it again.")
            .setPositiveButton("Forget") { _, _ -> ShareService.forget(this); refresh() }
            .setNegativeButton("Keep", null)
            .show()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val device = DeviceWord.of(this)
        val side = if (device == "tablet") 48 else 20
        val soft = Color.rgb(190, 198, 206)
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(side), dp(32), dp(side), dp(40)) }

        // The job first: what is happening, one button, and the code only when it is needed.
        form.addView(heading("Share this $device with your Mac", if (device == "tablet") 34f else 28f))
        statusText = label("", 20f).apply { accessibilityLiveRegion = android.view.View.ACCESSIBILITY_LIVE_REGION_POLITE }
        form.addView(statusText)
        startButton = button("Start sharing") { toggle() }.apply {
            textSize = 22f; minHeight = dp(72); setTextColor(Color.rgb(8, 20, 24))
        }
        form.addView(startButton, full())
        promptText = label(if (Build.VERSION.SDK_INT >= 34) "Android will ask you to approve sharing your whole screen."
            else "When Android asks, approve sharing your screen.", 16f, soft)
        form.addView(promptText)
        codeHint = label("On your Mac: DexCast → this $device → type this code → View.", 18f)
        form.addView(codeHint)
        codeText = label("", 56f, Color.rgb(0, 220, 255)).apply { typeface = Typeface.MONOSPACE }
        form.addView(codeText)
        recordButton = button("● Record this screen") {
            startService(android.content.Intent(this, ShareService::class.java).setAction(ShareService.ACTION_RECORD))
            main.postDelayed({ refresh() }, 300)
        }
        form.addView(recordButton, full())
        extraText = label("", 16f, soft)
        form.addView(extraText)

        form.addView(heading("Control from the Mac (optional)", 22f).apply { setPadding(0, dp(28), 0, dp(4)) })
        inputText = label("", 18f)
        form.addView(inputText)
        controlSetup = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            addView(button("Turn on control in Android settings") { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }, full())
            addView(label("Choose DexCast input, then turn it on. If the switch is grey, open App info, tap ⋮, then Allow restricted settings.", 16f, soft))
            addView(button("Open App info") {
                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
            }, full())
        }
        form.addView(controlSetup)

        form.addView(heading("Options", 22f).apply { setPadding(0, dp(28), 0, dp(4)) })
        readySwitch = android.widget.CheckBox(this).apply {
            text = "Let my paired Mac ask to view this $device. You still approve each time."
            textSize = 18f; minHeight = dp(48)
            isChecked = DirectReadyService.enabled(this@ShareActivity)
            setTextColor(Color.WHITE)
            setOnCheckedChangeListener { _, checked ->
                try {
                    DirectReadyService.setEnabled(this@ShareActivity, checked)
                    if (checked && Build.VERSION.SDK_INT >= 33 &&
                        checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_READY_NOTIFY)
                } catch (_: Exception) {
                    DirectReadyService.setEnabled(this@ShareActivity, false)
                    isChecked = false
                }
            }
        }
        form.addView(readySwitch)
        form.addView(android.widget.CheckBox(this).apply {
            text = "Live dragging (turn off if an app misbehaves while dragging)"; textSize = 18f; minHeight = dp(48); setTextColor(Color.WHITE)
            isChecked = InputService.liveEnabled
            setOnCheckedChangeListener { _, c -> InputService.liveEnabled = c }
        })
        val prefs = getSharedPreferences(ShareService.PREFS, MODE_PRIVATE)
        form.addView(android.widget.CheckBox(this).apply {
            text = "Show the floating toolbar while sharing (mute, quality, record, stop)"; textSize = 18f; minHeight = dp(48); setTextColor(Color.WHITE)
            isChecked = prefs.getBoolean("overlay", true)
            setOnCheckedChangeListener { _, c ->
                prefs.edit().putBoolean("overlay", c).apply()
                if (ShareService.screen.running) startService(Intent(this@ShareActivity, ShareService::class.java).setAction(ShareService.ACTION_OVERLAY))
            }
        })
        overlayButton = button("Allow the floating toolbar") {
            try {
                startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
            }
        }
        form.addView(overlayButton, full())
        forgetButton = button("Forget this Mac") { confirmForget() }
        form.addView(forgetButton, full())
        addrText = label("", 16f, soft)
        form.addView(addrText)
        setContentView(ScrollView(this).apply {
            setBackgroundColor(Color.rgb(16, 18, 24))
            addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        })
    }

    override fun onResume() {
        super.onResume()
        main.post(tick)
        if (DirectReadyService.enabled(this)) {
            try { startForegroundService(Intent(this, DirectReadyService::class.java)) } catch (_: Exception) {}
        }
        if (intent.getBooleanExtra(EXTRA_DIRECT_REQUEST, false)) {
            intent.removeExtra(EXTRA_DIRECT_REQUEST)
            if (!ShareService.screen.running && !capturePending) toggle()
        }
        // Coming back from the "Display over other apps" screen: show the toolbar now if it was just allowed.
        if (ShareService.screen.running) startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_OVERLAY))
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra(EXTRA_DIRECT_REQUEST, false)) {
            intent.removeExtra(EXTRA_DIRECT_REQUEST)
            if (!ShareService.screen.running && !capturePending) toggle()
        }
    }

    override fun onPause() { main.removeCallbacks(tick); super.onPause() }

    private fun toggle() {
        if (ShareService.screen.running) {
            startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_STOP))
            return
        }
        if (capturePending) return
        capturePending = true
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.POST_NOTIFICATIONS
        // v4 audio: AudioPlaybackCapture needs RECORD_AUDIO (it captures what the tablet plays, not the microphone).
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.RECORD_AUDIO
        // v7.2: one system dialog at a time. Launching the capture prompt while the permission prompt is
        // opening made one of them get dropped/cancelled on a fresh install.
        if (wanted.isNotEmpty()) { requestPermissions(wanted.toTypedArray(), REQ_NOTIFY); return }
        askCapture()
    }

    private fun askCapture() {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        @Suppress("DEPRECATION")
        startActivityForResult(mpm.wholeScreenCaptureIntent(), REQ_CAPTURE)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_NOTIFY && !ShareService.screen.running) askCapture()
        else if (requestCode == REQ_NOTIFY) capturePending = false   // capture works either way
    }

    @Deprecated("Activity result API is not used in this dependency-free app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAPTURE) return
        capturePending = false
        if (resultCode != RESULT_OK || data == null) { ShareService.screen.status = "Not approved, so nothing is being shared."; refresh(); return }
        getSystemService(android.app.NotificationManager::class.java)?.cancel(DirectReadyService.REQUEST_ID)
        startForegroundService(Intent(this, ShareService::class.java)
            .putExtra(ShareService.EXTRA_RESULT_CODE, resultCode)
            .putExtra(ShareService.EXTRA_DATA, data))
        ShareService.screen.status = "Starting…"
        refresh()
    }

    /** v4: Android 10+ only lets the focused app read the clipboard, so send it to the Mac when this screen is in front. */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus) return
        val clip = try { getSystemService(android.content.ClipboardManager::class.java)?.primaryClip } catch (_: Exception) { null }
        val t = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString() ?: return
        if (t.isNotEmpty() && t != lastSentClip) {
            lastSentClip = t
            Thread { ShareService.screen.activeServer?.sendControl(Control13.clipboard(t.take(Control13.MAX_CLIPBOARD))) }.start()
        }
    }

    private fun refresh() {
        val on = InputService.enabled
        val running = ShareService.screen.running
        val paired = ShareService.isPaired(this)
        set(inputText, if (on) "On: the Mac can tap and type here" else "Off: the Mac can watch but not control")
        inputText.setTextColor(if (on) Color.rgb(120, 230, 140) else Color.rgb(255, 190, 90))
        show(controlSetup, !on)
        // Keep the sharing setup screen awake while visible; Android still controls other apps' timeout.
        if (running) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        set(statusText, ShareScreen.status(running, ShareService.screen.status))
        set(startButton, ShareScreen.button(running, ShareService.screen.endedByAndroid))
        startButton.backgroundTintList = android.content.res.ColorStateList.valueOf(
            if (running) Color.rgb(255, 150, 140) else Color.rgb(0, 220, 255))
        show(promptText, !running)
        val code = ShareScreen.showCode(running, paired)
        show(codeHint, code); show(codeText, code)
        if (code) {
            set(codeText, ShareService.screen.pairCode)
            codeText.contentDescription = "Pairing code " + ShareService.screen.pairCode.toList().joinToString(" ")
        }
        show(forgetButton, paired)
        show(recordButton, running)
        set(recordButton, if (ShareService.screen.recording) "■ Stop recording" else "● Record this screen")
        show(overlayButton, !Settings.canDrawOverlays(this))
        set(extraText, listOf(ShareService.screen.detail, ShareService.screen.viewerStats, ShareService.screen.autoNote, ShareService.screen.audioNote,
            if (ShareService.screen.muted) "Sound to the Mac: muted" else "", ShareService.screen.overlayNote, ShareService.screen.recordNote, ShareService.screen.lastFile)
            .filter { it.isNotEmpty() && running }.joinToString("\n"))
        show(extraText, extraText.text.isNotEmpty())
        val address = localAddresses().joinToString(", ")
        set(addrText, if (address.isEmpty()) "Not on Wi-Fi. Connect to the same Wi-Fi as your Mac." else "Address, if the Mac can't find this device: $address")
    }

    private fun localAddresses(): List<String> = try {
        NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filter { it is Inet4Address && isLanAddress(it) }
            .mapNotNull { it.hostAddress }
    } catch (_: Exception) { emptyList() }

    companion object {
        const val EXTRA_DIRECT_REQUEST = "dexcast.direct.request"
        private const val REQ_READY_NOTIFY = 419
        private const val REQ_CAPTURE = 41
        private const val REQ_NOTIFY = 42
    }
}
