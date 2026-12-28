package com.westkitty.dexcast.tablet

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.net.Uri
import android.provider.Settings
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.ScrollView

/**
 * v8: "Use this camera as a webcam". Starts ShareService in camera mode; the Mac's Webcam Mixer (or the
 * other phone/tablet) watches it exactly like a shared screen. Big red indicator while the camera streams.
 */
class CameraActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var form: LinearLayout
    private var pendingFacing: String? = null
    private var note = ""
    private var lastKey: String? = null
    private val tick = object : Runnable { override fun run() { render(); main.postDelayed(this, 1000) } }
    private val prefs by lazy { getSharedPreferences("camera-power", MODE_PRIVATE) }
    private var lastTouch = android.os.SystemClock.uptimeMillis()

    override fun onUserInteraction() {
        super.onUserInteraction()
        lastTouch = android.os.SystemClock.uptimeMillis()
        applyPower(ShareService.cam.running && ShareService.cam.cameraOn)
    }

    /** Q41: only this window's brightness and keep-on flag; restored when the window goes away. */
    private fun applyPower(camOn: Boolean) {
        if (PowerPlan.keepScreenOn(camOn, prefs.getBoolean("keepAwake", true))) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val want = PowerPlan.brightness(camOn, prefs.getBoolean("dim", false), android.os.SystemClock.uptimeMillis() - lastTouch)
        if (window.attributes.screenBrightness != want) window.attributes = window.attributes.apply { screenBrightness = want }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(28), ui.dp(28), ui.dp(28), ui.dp(28)) }
        val scroll = ScrollView(this).apply { setBackgroundColor(BigUi.BG); fitsSystemWindows = true }
        scroll.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        setContentView(scroll)
    }

    override fun onResume() { super.onResume(); lastKey = null; main.post(tick) }
    override fun onPause() {
        main.removeCallbacks(tick)
        window.attributes = window.attributes.apply { screenBrightness = PowerPlan.NO_OVERRIDE }
        super.onPause()
    }

    private fun render() {
        val camOn = ShareService.cam.running && ShareService.cam.cameraOn
        // Keep the screen on while the camera streams from this screen (some phones pause the camera when asleep).
        applyPower(camOn)
        // v8.9: rebuild only when something shown changes. Rebuilding every second reset TalkBack focus and could
        // swallow a tap that landed between two rebuilds.
        val key = listOf(camOn, ShareService.cam.running, ShareService.screen.running, ShareService.cam.cameraLive, ShareService.cam.cameraFacing,
            ShareService.cam.peerViewer, ShareService.cam.viewerName, ShareService.cam.status, ShareService.cam.detail,
            ShareService.cam.pairCode, note, prefs.getBoolean("keepAwake", true), prefs.getBoolean("dim", false),
            prefs.getBoolean(MicPlan.PREF, false), ShareService.cam.micLive, ShareService.cam.muted, ShareService.cam.micNote,
            cameraAllowed(), checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED).joinToString("\u0001")
        if (key == lastKey) return
        lastKey = key
        form.removeAllViews()
        form.addView(ui.title("Use as a webcam").apply { isAccessibilityHeading = true })
        when {
            camOn -> renderOn()
            else -> renderOff()
        }
        if (ShareService.screen.running) form.addView(ui.label(StudioPresentation.SCREEN_SHARED_TOO, 20f, BigUi.SOFT))
        if (note.isNotEmpty()) form.addView(ui.label(note, 20f, BigUi.NOTE))
    }

    private fun renderOff() {
        form.addView(ui.label("Use this device's camera as a webcam.\n" +
            "• Mac: open DexCast → Webcam → Open Webcam Mixer, then Add Android camera.\n" +
            "• Other phone/tablet: use Phone ↔ Tablet → \"Cast my camera\" instead.", 20f, BigUi.SOFT))
        val st = ShareService.cam.status
        if (st.startsWith("Couldn't") || st.contains("camera", ignoreCase = true) && st != "Stopped")
            form.addView(ui.label(st, 20f, BigUi.NOTE))
        if (!cameraAllowed()) {
            form.addView(ui.label("Camera access is off. Allow access first; it won’t start the camera.", 20f, BigUi.NOTE))
            form.addView(ui.bigButton("Allow camera access") { requestCameraOnly() }, ui.full())
            form.addView(ui.smallButton("Open DexCast permissions") { openPermissions() }, ui.full())
            return
        }
        form.addView(ui.bigButton("Start front camera (selfie)") { start(CameraPlan.FRONT) }, ui.full())
        form.addView(ui.smallButton("Start back camera") { start(CameraPlan.BACK) }, ui.full())
    }

    private fun renderOn() {
        // The indicator: big, red, impossible to miss.
        val which = CameraPlan.label(ShareService.cam.cameraFacing.ifEmpty { CameraPlan.BACK })
        if (ShareService.cam.cameraLive)
            form.addView(ui.label("● CAMERA ON — $which", 30f, BigUi.LIVE).apply { typeface = Typeface.DEFAULT_BOLD })
        else
            form.addView(ui.label("○ Camera ready (off) — $which", 30f, BigUi.SOFT).apply { typeface = Typeface.DEFAULT_BOLD })
        val who = ShareService.cam.peerViewer ?: ShareService.cam.viewerName
        form.addView(ui.label(if (who != null) "Streaming to $who" else ShareService.cam.status, 22f, if (who != null) BigUi.GOOD else BigUi.SOFT))
        if (ShareService.cam.detail.isNotEmpty()) form.addView(ui.label(ShareService.cam.detail, 18f, BigUi.SOFT))
        if (who == null && ShareService.cam.pairCode.isNotEmpty()) {
            form.addView(ui.label("First time on the Mac? Type this code in the Webcam Mixer:", 20f, BigUi.SOFT))
            form.addView(ui.label(ShareService.cam.pairCode, 64f, BigUi.CODE_COLOR).apply { typeface = Typeface.MONOSPACE })
        }
        form.addView(ui.bigButton(StudioPresentation.STOP_CAMERA, BigUi.DANGER) { stopShare() }, ui.full())
        form.addView(ui.smallButton("Flip camera (front ↔ back)") {
            startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_FLIP_CAMERA))
            main.postDelayed({ render() }, 500)
        }, ui.full())
        val micOn = prefs.getBoolean(MicPlan.PREF, false)
        val micPerm = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        form.addView(ui.label(MicPlan.label(micOn, micPerm, ShareService.cam.micLive, ShareService.cam.muted, who), 22f,
            if (ShareService.cam.micLive && !ShareService.cam.muted) Color.rgb(255, 90, 90) else BigUi.SOFT))
        if (ShareService.cam.micNote.isNotEmpty()) form.addView(ui.label(ShareService.cam.micNote, 18f, BigUi.SOFT))
        form.addView(ui.smallButton(if (micOn) "Send microphone to the Mac: On" else "Send microphone to the Mac: Off") { toggleMic(!micOn) }, ui.full())
        if (ShareService.cam.micLive) form.addView(ui.smallButton(if (ShareService.cam.muted) "Unmute microphone" else "Mute microphone") {
            startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_MUTE)); main.postDelayed({ render() }, 300)
        }, ui.full())
        val keep = prefs.getBoolean("keepAwake", true)
        val dim = prefs.getBoolean("dim", false)
        form.addView(ui.smallButton(if (keep) "Keep screen awake: On" else "Keep screen awake: Off") {
            prefs.edit().putBoolean("keepAwake", !keep).apply(); render()
        }, ui.full())
        form.addView(ui.smallButton(if (dim) "Dim this screen while streaming: On" else "Dim this screen while streaming: Off") {
            prefs.edit().putBoolean("dim", !dim).apply(); lastTouch = android.os.SystemClock.uptimeMillis(); render()
        }, ui.full())
        form.addView(ui.label("Dim only darkens DexCast's own screen (system brightness is unchanged); touch to brighten it for 10 seconds. " +
            "Turning the screen fully off isn't available: Android would need device-admin rights, and some phones stop the camera then." +
            (if (!keep) " With Keep awake off, some phones pause the camera when the screen sleeps." else ""), 18f, BigUi.SOFT))
        form.addView(ui.label("Keep this screen open for the steadiest picture. The camera only turns on while a viewer is connected; then the red \"CAMERA ON\" pill and notification show.", 18f, BigUi.SOFT))
    }

    /** Off by default; turning it on asks Android for the microphone the first time. */
    private fun toggleMic(on: Boolean) {
        prefs.edit().putBoolean(MicPlan.PREF, on).apply()
        if (on && checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_MIC); return
        }
        micChanged()
    }
    private fun micChanged() {
        if (ShareService.cam.running) startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_MIC))
        main.postDelayed({ render() }, 400)
    }

    private fun stopShare() {
        startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_STOP))
        main.postDelayed({ render() }, 400)
    }

    private fun cameraAllowed() = checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    private fun openPermissions() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
    }

    private fun requestCameraOnly() {
        if (cameraAllowed()) { lastKey = null; render(); return }
        val asked = prefs.getBoolean("cameraConsentAsked", false)
        if (asked && !shouldShowRequestPermissionRationale(Manifest.permission.CAMERA)) {
            openPermissions()
            return
        }
        prefs.edit().putBoolean("cameraConsentAsked", true).apply()
        requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA_ONLY)
    }

    private fun start(facing: String) {
        note = ""
        if (!cameraAllowed()) { requestCameraOnly(); return }
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.POST_NOTIFICATIONS
        if (wanted.isNotEmpty()) { pendingFacing = facing; requestPermissions(wanted.toTypedArray(), REQ_PERMS); return }
        launch(this, facing, forPeer = false)
        main.postDelayed({ render() }, 600)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_MIC) {
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
                prefs.edit().putBoolean(MicPlan.PREF, false).apply()
                note = "The microphone stays off: allow it in Settings → Apps → DexCast → Permissions to send it."
            }
            micChanged(); return
        }
        if (requestCode == REQ_CAMERA_ONLY) {
            note = if (cameraAllowed()) "Camera access is ready. Choose front or back to start."
                else "Camera stays off. Use Open DexCast permissions if Android doesn’t show a prompt."
            lastKey = null
            main.post { render() }
            return
        }
        if (requestCode != REQ_PERMS) return
        val f = pendingFacing ?: return
        pendingFacing = null
        if (checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) launch(this, f, forPeer = false)
        else note = "DexCast needs the camera permission to use the camera. Allow it in Settings → Apps → DexCast → Permissions."
        main.postDelayed({ render() }, 600)
    }

    companion object {
        private const val REQ_PERMS = 81
        private const val REQ_MIC = 82
        private const val REQ_CAMERA_ONLY = 83
        /** Starts the camera share (from an activity in the foreground, as Android requires for camera services). */
        fun launch(a: Activity, facing: String, forPeer: Boolean) {
            a.startForegroundService(Intent(a, CameraShareService::class.java)
                .putExtra(ShareService.EXTRA_SOURCE, ShareService.SOURCE_CAMERA)
                .putExtra(ShareService.EXTRA_FACING, facing)
                .putExtra(ShareService.EXTRA_FOR_PEER, forPeer))
        }
    }
}
