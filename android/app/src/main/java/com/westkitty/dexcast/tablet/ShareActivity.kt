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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(48), dp(40), dp(48), dp(40)) }
        form.addView(label("Share this tablet to the Mac", 36f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        form.addView(label("Shows this screen in DexCast on your Mac and lets the Mac tap, swipe, scroll and type here. " +
            "After you pair once with the code, each side is just one button: Start sharing here, View Tablet on the Mac. Same Wi-Fi only.", 18f, Color.rgb(210, 210, 210)))

        form.addView(label("1. Let the Mac control this tablet", 24f).apply { setPadding(0, dp(24), 0, dp(4)) })
        inputText = label("", 18f)
        form.addView(inputText)
        form.addView(label("Settings → Accessibility → Installed apps → DexCast input → On. If the switch is greyed out " +
            "(\"Restricted setting\"), open App info → ⋮ → Allow restricted settings, then try again.", 16f, Color.rgb(180, 180, 180)))
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        row.addView(button("Open Accessibility settings") { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) })
        row.addView(button("Open App info") {
            startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
        })
        form.addView(row)

        form.addView(label("2. Start sharing", 24f).apply { setPadding(0, dp(24), 0, dp(4)) })
        form.addView(label("When Android asks, choose \"Entire screen\" (not a single app), then Start. " +
            "Android 14 and later will ask again if this app is killed or capture ends — that's an Android rule, not something DexCast can skip. " +
            "While sharing stays on, the Mac can disconnect and come back without a new prompt.", 16f, Color.rgb(180, 180, 180)))
        startButton = button("Start sharing") { toggle() }
        form.addView(startButton)
        readySwitch = android.widget.CheckBox(this).apply {
            text = "Always ready for my paired Mac (asks before sharing)"
            textSize = 18f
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
        form.addView(button("Forget this Mac") {
            ShareService.forget(this)
            refresh()
        }.also { it.id = android.view.View.generateViewId(); forgetButton = it })
        recordButton = button("● Record this screen") {
            startService(android.content.Intent(this, ShareService::class.java).setAction(ShareService.ACTION_RECORD))
            main.postDelayed({ refresh() }, 300)
        }
        form.addView(recordButton)
        statusText = label("", 18f)
        form.addView(statusText)
        extraText = label("", 16f, Color.rgb(180, 180, 180))
        form.addView(extraText)
        val live = android.widget.CheckBox(this).apply {
            text = "Live dragging (turn off if an app misbehaves while dragging)"; textSize = 16f; setTextColor(Color.WHITE)
            isChecked = InputService.liveEnabled
            setOnCheckedChangeListener { _, c -> InputService.liveEnabled = c }
        }
        form.addView(live)
        overlayButton = button("Allow the floating toolbar (Display over other apps)") {
            try {
                startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName")))
            } catch (_: Exception) {
                startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName")))
            }
        }
        form.addView(overlayButton)
        val prefs = getSharedPreferences(ShareService.PREFS, MODE_PRIVATE)
        form.addView(android.widget.CheckBox(this).apply {
            text = "Show the floating toolbar while sharing (mute, quality, record, stop)"; textSize = 16f; setTextColor(Color.WHITE)
            isChecked = prefs.getBoolean("overlay", true)
            setOnCheckedChangeListener { _, c ->
                prefs.edit().putBoolean("overlay", c).apply()
                if (ShareService.running) startService(Intent(this@ShareActivity, ShareService::class.java).setAction(ShareService.ACTION_OVERLAY))
            }
        })

        form.addView(label("3. On the Mac", 24f).apply { setPadding(0, dp(24), 0, dp(4)) })
        form.addView(label("First time: DexCast → Tablet → Tablet → Mac → type this code → View Tablet. After that, just press View Tablet.", 16f, Color.rgb(180, 180, 180)))
        codeText = label("—", 64f, Color.rgb(0, 220, 255)).apply { typeface = Typeface.MONOSPACE }
        form.addView(codeText)
        addrText = label("", 18f)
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
            if (!ShareService.running && !capturePending) toggle()
        }
        // Coming back from the "Display over other apps" screen: show the toolbar now if it was just allowed.
        if (ShareService.running) startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_OVERLAY))
    }
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra(EXTRA_DIRECT_REQUEST, false)) {
            intent.removeExtra(EXTRA_DIRECT_REQUEST)
            if (!ShareService.running && !capturePending) toggle()
        }
    }

    override fun onPause() { main.removeCallbacks(tick); super.onPause() }

    private fun toggle() {
        if (ShareService.running) {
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
        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_CAPTURE)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_NOTIFY && !ShareService.running) askCapture()
        else if (requestCode == REQ_NOTIFY) capturePending = false   // capture works either way
    }

    @Deprecated("Activity result API is not used in this dependency-free app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAPTURE) return
        capturePending = false
        if (resultCode != RESULT_OK || data == null) { ShareService.status = "Screen capture wasn't allowed"; refresh(); return }
        getSystemService(android.app.NotificationManager::class.java)?.cancel(DirectReadyService.REQUEST_ID)
        startForegroundService(Intent(this, ShareService::class.java)
            .putExtra(ShareService.EXTRA_RESULT_CODE, resultCode)
            .putExtra(ShareService.EXTRA_DATA, data))
        ShareService.status = "Starting…"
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
            Thread { ShareService.activeServer?.sendControl(Control13.clipboard(t.take(Control13.MAX_CLIPBOARD))) }.start()
        }
    }

    private fun refresh() {
        val on = InputService.enabled
        inputText.text = if (on) "Input control: ON" else "Input control: OFF (the Mac can watch but not control)"
        inputText.setTextColor(if (on) Color.rgb(120, 230, 140) else Color.rgb(255, 170, 60))
        val paired = ShareService.isPaired(this)
        // Keep the sharing setup screen awake while visible; Android still controls other apps' timeout.
        if (ShareService.running) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        startButton.text = if (ShareService.running) "Stop sharing" else "Start sharing"
        forgetButton.visibility = if (paired) android.view.View.VISIBLE else android.view.View.GONE
        statusText.text = listOf(ShareService.status, ShareService.detail.takeIf { ShareService.running } ?: "")
            .filter { it.isNotEmpty() }.joinToString("  ·  ")
        // After a lasting pairing the code is only needed to pair a different Mac (Forget first).
        codeText.text = when {
            !ShareService.running -> if (paired) "Paired — just press Start sharing" else "—"
            paired && ShareService.viewerName != null -> "Paired with ${ShareService.viewerName}"
            paired -> ShareService.pairCode + "  (already paired; code only if you need to pair again)"
            else -> ShareService.pairCode
        }
        if (paired && !ShareService.running) codeText.textSize = 22f else if (ShareService.running && !paired) codeText.textSize = 64f
        recordButton.visibility = if (ShareService.running) android.view.View.VISIBLE else android.view.View.GONE
        recordButton.text = if (ShareService.recording) "■ Stop recording" else "● Record this screen"
        overlayButton.visibility = if (Settings.canDrawOverlays(this)) android.view.View.GONE else android.view.View.VISIBLE
        extraText.text = listOf(ShareService.viewerStats, ShareService.autoNote, ShareService.audioNote,
            if (ShareService.muted) "Sound to the Mac: muted" else "", ShareService.overlayNote, ShareService.recordNote, ShareService.lastFile)
            .filter { it.isNotEmpty() && ShareService.running }.joinToString("\n")
        addrText.text = "This tablet's address: " + (localAddresses().joinToString(", ").ifEmpty { "not on Wi-Fi?" })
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
