package com.westkitty.dexcast.tablet

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONObject

/**
 * DexCast "Phone and tablet": cast this screen to the other Android device, or watch it.
 * Sender = the existing ShareService/ShareServer. Receiver = PeerReceiver (in PeerReceiverService), which
 * keeps running when this screen closes (v7). One big button per screen; big text.
 */
class PeerActivity : Activity() {
    private enum class Screen { HOME, CODE, VIEWING, LOST }

    private val main = Handler(Looper.getMainLooper())
    private val prefs by lazy { getSharedPreferences(PREFS, MODE_PRIVATE) }
    private lateinit var myId: String
    private val myName: String get() = Build.MODEL ?: "Android"
    private val kind: String get() = if (resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"

    // ---- views
    private lateinit var root: FrameLayout
    private lateinit var panel: ScrollView
    private lateinit var form: LinearLayout
    private lateinit var videoBox: LinearLayout
    private lateinit var surface: AspectSurfaceView
    private lateinit var toolbarNote: TextView
    private lateinit var keys: KeyCaptureView
    private var touchButton: Button? = null
    private var soundButton: Button? = null
    private var keyboardButton: Button? = null
    private val keyButtons = ArrayList<Button>()
    private var screen = Screen.HOME

    // ---- sender state
    private var nsd: PeerNsd? = null
    private var peers: List<PeerDevice> = emptyList()
    private var targetId: String? = null
    private var pendingInvite = false
    private var inviting = false
    private var lastReply: PeerReply? = null
    private var senderNote = ""
    private var lastHomeStatus: HomeStatus? = null
    private data class HomeStatus(val screen: List<Any?>, val camera: List<Any?>, val discoveryNote: String)

    private fun homeStatus(): HomeStatus {
        fun of(s: ShareState) = listOf(s.running, s.forPeer, s.peerViewer, s.viewerName, s.cameraLive, s.cameraFacing, s.pairCode)
        return HomeStatus(of(ShareService.screen), of(ShareService.cam), NsdProblems.text())
    }

    /** The share the person picked here (screen or camera). The other one may be running for the Mac. */
    private var chosen: ShareState? = null

    /** The running share this screen is about, or null. One that only serves the Mac doesn't count. */
    private fun peerShare(): ShareState? {
        chosen?.takeIf { it.running }?.let { return it }
        val on = listOf(ShareService.screen, ShareService.cam).filter { it.running }
        return on.firstOrNull { it.peerViewer != null } ?: on.firstOrNull { it.forPeer }
    }

    private fun serviceOf(share: ShareState) =
        if (share === ShareService.cam) CameraShareService::class.java else ShareService::class.java

    // ---- receiver view state (the session itself lives in PeerReceiver)
    @Volatile private var decoder: VideoDecoder? = null
    private var surfaceReady = false
    private val gestures = PeerGestureMapper()
    private var localTouch = true
    private var wifiLock: WifiManager.WifiLock? = null
    private val receiverObserver: () -> Unit = { syncFromReceiver() }

    private val tick = object : Runnable {
        override fun run() {
            if (pendingInvite && chosen?.let { it.running && it.forPeer } == true && target() != null) { pendingInvite = false; sendInvite() }
            // Once it has stopped, a later start for the Mac isn't ours.
            if (!pendingInvite && chosen?.running == false) chosen = null
            if (screen == Screen.HOME && lastHomeStatus != homeStatus()) render()
            main.postDelayed(this, 1000)
        }
    }

    private val sink = object : PeerReceiver.VideoSink {
        override fun onFrame(f: Reassembler.Frame) {
            val dec = decoder
            if (dec != null && !dec.submit(f)) main.post { releaseDecoder(); ensureDecoder() }
        }
        override fun onFormat(codec: String, width: Int, height: Int) {
            main.post {
                surface.aspect = width.toDouble() / height
                releaseDecoder(); ensureDecoder()
            }
        }
    }

    // ------------------------------------------------------------------ lifecycle

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerReceiver.init(this)
        myId = PeerReceiver.myId()
        localTouch = prefs.getBoolean("touch", true)
        Control.macAudio = prefs.getBoolean("sound", true)
        root = FrameLayout(this).apply { setBackgroundColor(BG) }
        // v7.2: stay awake while this screen is open, so this device keeps answering while you set up the other one.
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        panel = ScrollView(this).apply { fitsSystemWindows = true }   // Android 15 draws edge to edge
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(28), dp(28), dp(28), dp(28)) }
        panel.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(panel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        buildVideo()
        setContentView(root)
        handleIncoming(intent)
    }

    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); handleIncoming(intent) }

    /** Opened by the receiver service for an incoming cast: show over the lock screen and wake the display. */
    private fun handleIncoming(i: Intent?) {
        if (i?.getBooleanExtra(EXTRA_INCOMING, false) != true) return
        setShowWhenLocked(true)
        setTurnScreenOn(true)
    }

    override fun onStart() {
        super.onStart()
        visible = true
        PeerReceiverService.refresh(this)     // the service answers invites while this screen is open
        searchDevices()
        PeerReceiver.observe(receiverObserver)
        PeerReceiver.attach(sink)
        syncFromReceiver()
        main.post(tick)
    }

    private fun searchDevices() {
        nsd?.stop()
        peers = emptyList()
        nsd = PeerNsd(this, myId, myName, advertise = false, discover = true) { list ->
            if (list != peers) {
                peers = list
                if (screen == Screen.HOME) render()
            }
        }.also { it.start(PeerDefaults.INVITE_PORT) }
        if (screen == Screen.HOME) render()
    }

    override fun onResume() {
        super.onResume()
        // Coming back from Accessibility settings: tell a watching device whether touch works now.
        if (ShareService.screen.running || ShareService.cam.running) Thread { ShareService.sendPeerControlStatus() }.start()
        render()
    }

    /** v7 B: clipboard sync happens when DexCast is in front (Android 10+ blocks background clipboard reads). */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) PeerExtras.syncOnFocus(this)
    }

    /** v7 B: the extra features, as small buttons under the main one. */
    private fun addExtrasButtons() {
        val other = PeerExtras.connectedTo
        if (other != null) {
            form.addView(smallButton("📋 Send clipboard to $other") {
                android.widget.Toast.makeText(this, PeerExtras.sendClipboardNow(this), android.widget.Toast.LENGTH_SHORT).show()
            }, full())
            form.addView(smallButton("📎 Send a file to $other") { pickFileToSend() }, full())
        }
        form.addView(smallButton("🔔 Phone notifications on the other device") { startActivity(Intent(this, NotifySettingsActivity::class.java)) }, full())
        form.addView(smallButton("🖱 Remote: touchpad and keyboard") { startActivity(Intent(this, RemoteActivity::class.java)) }, full())
    }

    private fun pickFileToSend() = startActivity(Intent(this, SendToPeerActivity::class.java).setAction(SendToPeerActivity.ACTION_PICK_FILE))

    override fun onStop() {
        // Leaving the viewer does not end the session (v7): only the picture is detached. Stop is a button.
        main.removeCallbacks(tick)
        nsd?.stop(); nsd = null
        PeerReceiver.detach(sink)
        PeerReceiver.unobserve(receiverObserver)
        releaseDecoder()
        visible = false
        closedAt = android.os.SystemClock.elapsedRealtime()
        PeerReceiverService.refresh(this)
        super.onStop()
    }

    @Deprecated("Back press is handled per screen")
    override fun onBackPressed() {
        when (screen) {
            // Back from the picture leaves it running in the background (notification has Stop).
            Screen.VIEWING -> moveTaskToBack(true)
            Screen.CODE, Screen.LOST -> PeerReceiver.stop()
            Screen.HOME -> @Suppress("DEPRECATION") super.onBackPressed()
        }
    }

    /** Main thread: mirror the receiver's state into the visible screen. */
    private fun syncFromReceiver() {
        val want = when (PeerReceiver.state) {
            PeerReceiver.State.IDLE -> Screen.HOME
            PeerReceiver.State.NEED_CODE -> Screen.CODE
            PeerReceiver.State.CONNECTING, PeerReceiver.State.LOST -> Screen.LOST
            PeerReceiver.State.VIEWING -> Screen.VIEWING
        }
        if (want == Screen.VIEWING) enterViewing() else leaveViewing()
        if (want != screen || want != Screen.VIEWING) { screen = want; render() } else refreshToolbar()
    }

    private fun enterViewing() {
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(WIFI_SERVICE) as WifiManager
            val wifiMode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
            wifiLock = wm.createWifiLock(wifiMode, "dexcast-peer").apply { acquire() }
        }
        if (PeerReceiver.videoW > 0) surface.aspect = PeerReceiver.videoW.toDouble() / PeerReceiver.videoH
        ensureDecoder()
    }

    private fun leaveViewing() {
        wifiLock?.let { if (it.isHeld) it.release() }; wifiLock = null
        gestures.reset()
        hideKeyboard()
    }

    // ------------------------------------------------------------------ small UI helpers

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()
    private fun rounded(color: Int) = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(color) }
    private fun label(t: String, sp: Float, color: Int = Color.WHITE) = TextView(this).apply {
        text = t; setTextSize(TypedValue.COMPLEX_UNIT_SP, sp); setTextColor(color); setPadding(0, dp(8), 0, dp(8))
        setLineSpacing(0f, 1.2f); letterSpacing = 0.02f
    }
    private val studio by lazy { BigUi(this) }
    // Same Studio buttons as the launcher and every other screen.
    private fun bigButton(t: String, color: Int = ACCENT, onClick: () -> Unit) =
        studio.bigButton(t, if (color == DANGER) BigUi.DANGER else BigUi.ACCENT, onClick)
    private fun smallButton(t: String, onClick: () -> Unit) = studio.smallButton(t, onClick)
    private fun full() = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(14) }

    private fun target(): PeerDevice? = peers.firstOrNull { it.id == targetId } ?: manualPeer?.takeIf { it.id == targetId }
        ?: peers.firstOrNull() ?: manualPeer

    /** v7.2: typed-in address when Wi-Fi search can't see the other device (mDNS blocked on some routers). */
    private var manualPeer: PeerDevice? = null

    private fun askAddress() {
        val f = EditText(this).apply {
            hint = "e.g. 192.168.1.23"; inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            setText(prefs.getString("manualHost", "")); setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
        }
        AlertDialog.Builder(this)
            .setTitle("Other device's address")
            .setMessage("On the other device open DexCast → Phone ↔ Tablet. Its address is shown at the bottom (\"This device's address\").")
            .setView(f)
            .setPositiveButton("Use it") { _, _ ->
                val hp = HostAddress.parse(f.text.toString(), PeerDefaults.INVITE_PORT)
                if (hp == null) { senderNote = "That address doesn't look right."; render(); return@setPositiveButton }
                prefs.edit().putString("manualHost", f.text.toString().trim()).apply()
                manualPeer = PeerDevice("manual-" + hp.first.filter { it.isLetterOrDigit() }.lowercase(), hp.first, hp.first, hp.second)
                targetId = manualPeer!!.id; senderNote = ""; render()
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    private fun localAddresses(): List<String> = try {
        java.net.NetworkInterface.getNetworkInterfaces().toList().filter { it.isUp && !it.isLoopback }
            .flatMap { it.inetAddresses.toList() }
            .filter { it is java.net.Inet4Address && isLanAddress(it) }
            .mapNotNull { it.hostAddress }
    } catch (_: Exception) { emptyList() }

    // ------------------------------------------------------------------ screens

    private fun render() {
        val viewing = screen == Screen.VIEWING
        videoBox.visibility = if (viewing) View.VISIBLE else View.GONE
        panel.visibility = if (viewing) View.GONE else View.VISIBLE
        if (viewing) { refreshToolbar(); return }
        form.removeAllViews()
        when (screen) {
            Screen.HOME -> renderHome()
            Screen.CODE -> renderCode()
            Screen.LOST -> renderLost()
            Screen.VIEWING -> {}
        }
    }

    private fun renderHome() {
        val t = target()
        val share = peerShare()
        val casting = share != null
        val castingCamera = share != null && share === ShareService.cam
        lastHomeStatus = homeStatus()
        form.addView(label("Phone and tablet", 36f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        val watching = share?.peerViewer
        val status = when {
            casting && watching != null -> (if (castingCamera) "Your camera is showing on $watching." else "Your screen is showing on $watching.")
            casting && lastReply?.accepted == true -> "If ${t?.name ?: "the other device"} asks to pair again, enter this code:"
            casting -> "Sharing is on. Waiting for ${t?.name ?: "the other device"} to show it."
            t != null -> "Found ${t.name}."
            else -> "Looking nearby…\nOpen Phone ↔ Tablet on both devices. Use the same Wi-Fi."
        }
        form.addView(label(status, 24f, if (t != null || casting) GOOD else NOTE))
        if (casting && watching == null && lastReply?.accepted == true && !share?.pairCode.isNullOrEmpty())
            form.addView(label(share?.pairCode.orEmpty(), 64f, CODE_COLOR).apply { typeface = Typeface.MONOSPACE })

        // The one primary action.
        val primary = when {
            share != null -> bigButton(StudioPresentation.stopShareLabel(castingCamera), DANGER) {
                startService(Intent(this, serviceOf(share)).setAction(ShareService.ACTION_STOP))
                lastReply = null; senderNote = ""
                main.postDelayed({ render() }, 300)
            }
            else -> bigButton(if (t != null) "Cast this screen to ${t.name}" else "Cast this screen") { startCasting() }.apply {
                isEnabled = t != null && !inviting
                alpha = if (isEnabled) 1f else 0.5f
            }
        }
        form.addView(primary, full())
        if (!casting) {
            form.addView(smallButton(if (t == null) "Search again" else "Refresh devices") { searchDevices() }, full())
            form.addView(smallButton("Enter device address…") { askAddress() }, full())
        }
        // v8: send the camera instead of the screen (live camera view on the other device).
        if (!casting && t != null) form.addView(smallButton("Cast my camera to ${t.name}") { startCameraCasting() }.apply {
            isEnabled = !inviting; alpha = if (isEnabled) 1f else 0.5f
        }, full())
        if (!casting && t != null) for (busy in listOf(ShareService.screen, ShareService.cam)) if (busy.running)
            StudioPresentation.movesFrom(busy === ShareService.cam, busy.viewerName, t.name)?.let { form.addView(label(it, 18f, SOFT)) }
        if (share != null && castingCamera) {
            val which = CameraPlan.label(share.cameraFacing.ifEmpty { CameraPlan.BACK })
            form.addView(if (share.cameraLive) label("● CAMERA ON — $which", 24f, Color.rgb(255, 90, 90))
                         else label("○ Camera ready (off until ${t?.name ?: "the other device"} shows it) — $which", 22f, NOTE))
            form.addView(smallButton("Flip camera (front ↔ back)") {
                startService(Intent(this, CameraShareService::class.java).setAction(ShareService.ACTION_FLIP_CAMERA))
                main.postDelayed({ render() }, 500)
            }, full())
        }
        if (senderNote.isNotEmpty()) form.addView(label(senderNote, 20f, NOTE))
        if (PeerReceiverService.note.isNotEmpty()) form.addView(label(PeerReceiverService.note, 20f, NOTE))

        // Secondary, smaller.
        if (casting && watching == null) form.addView(smallButton("Send to ${t?.name ?: "the other device"} again") { sendInvite() }, full())
        if (peers.size > 1) {
            form.addView(label("More than one device found. Tap the one to cast to:", 20f, SOFT))
            peers.forEach { p -> form.addView(smallButton((if (p.id == t?.id) "✓ " else "") + p.name) { targetId = p.id; render() }, full()) }
        }
        val other = t?.name ?: "the other device"
        val allowed = ShareService.peerControlAllowed(this)
        val controlText = when {
            !allowed -> "Let $other control this $kind: Off"
            !InputService.enabled -> "Let $other control this $kind: one more step"
            else -> "Let $other control this $kind: On"
        }
        form.addView(smallButton(controlText) { onControlButton() }, full())
        if (allowed && !InputService.enabled)
            form.addView(label("Turn on \"DexCast input\" in Accessibility. If the switch is grey, open App info → ⋮ → Allow restricted settings first.", 18f, SOFT))

        // v7: always ready to receive.
        val ready = PeerReceiverService.alwaysReady(this)
        form.addView(smallButton(if (ready) "Always ready to receive: On" else "Always ready to receive: Off") { toggleAlwaysReady() }, full())
        if (ready) readyHints().forEach { (text, action) ->
            form.addView(label(text, 18f, NOTE))
            form.addView(smallButton("Fix this") { action() }, full())
        }
        NsdProblems.text().takeIf { it.isNotEmpty() }?.let { form.addView(label(it, 18f, NOTE)) }
        form.addView(label("This $kind's address: " + localAddresses().joinToString(", ").ifEmpty { "not on Wi-Fi?" }, 20f, CODE_COLOR))
        form.addView(label(if (ready) "This $kind shows the other device's screen by itself when it casts, even when DexCast is closed."
            else "To watch the other device here: keep this screen open (or turn on Always ready) and press Cast on the other one.", 18f, SOFT)
            .apply { setPadding(0, dp(24), 0, 0) })
        addExtrasButtons()
    }

    /** What still stops the picture from popping up by itself, each with a one-tap fix. */
    private fun readyHints(): List<Pair<String, () -> Unit>> {
        val out = ArrayList<Pair<String, () -> Unit>>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            out += "Allow notifications so DexCast can show the other screen." to { requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_PERMS) }
        val nm = getSystemService(NotificationManager::class.java)
        if (!Settings.canDrawOverlays(this) && Build.VERSION.SDK_INT >= 34 && !nm.canUseFullScreenIntent())
            out += "Allow full-screen notifications (or \"Display over other apps\") so the picture can pop up." to {
                try { startActivity(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:$packageName"))) }
                catch (_: Exception) { openOverlaySettings() }
            }
        val pm = getSystemService(PowerManager::class.java)
        if (!pm.isIgnoringBatteryOptimizations(packageName))
            out += "Let DexCast run in the background so Android doesn't put it to sleep (Battery → Unrestricted)." to {
                try {
                    @Suppress("BatteryLife")
                    startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))
                } catch (_: Exception) { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }
            }
        return out
    }

    private fun toggleAlwaysReady() {
        val on = !PeerReceiverService.alwaysReady(this)
        if (on && Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), REQ_PERMS)
        PeerReceiverService.setAlwaysReady(this, on)
        render()
    }

    private fun openOverlaySettings() {
        try { startActivity(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:$packageName"))) }
        catch (_: Exception) { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }
    }

    private fun renderCode() {
        val s = PeerReceiver.source
        val name = s?.name ?: "The other device"
        form.addView(label("$name wants to show its screen", 32f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        val note = PeerReceiver.codeNote
        form.addView(label(note.ifEmpty { "Type the 6-digit code shown on $name. You only do this once." }, 22f, if (note.isEmpty()) SOFT else NOTE))
        val f = EditText(this).apply {
            hint = "6-digit code"; inputType = InputType.TYPE_CLASS_NUMBER; setTextSize(TypedValue.COMPLEX_UNIT_SP, 40f)
            setTextColor(Color.WHITE); setHintTextColor(Color.GRAY); typeface = Typeface.MONOSPACE; gravity = Gravity.CENTER
            minHeight = dp(88); background = rounded(FIELD)
        }
        form.addView(f, full())
        val err = label("", 20f, NOTE)
        form.addView(bigButton("Connect") {
            val code = f.text.toString().trim()
            if (!HostAddress.validPairCode(code)) { err.text = "The code is 6 numbers. Try again."; return@bigButton }
            PeerReceiver.connectWithCode(code)
        }, full())
        form.addView(err)
        form.addView(smallButton("Not now") { PeerReceiver.stop() }, full())
    }

    private fun renderLost() {
        val name = PeerReceiver.source?.name ?: "the other device"
        val connecting = PeerReceiver.state == PeerReceiver.State.CONNECTING
        form.addView(label(if (connecting) "Connecting to $name…" else "Lost $name", 32f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        if (PeerReceiver.lostReason.isNotEmpty() && !connecting) form.addView(label(PeerReceiver.lostReason, 22f, NOTE))
        if (!connecting) {
            form.addView(bigButton("Reconnect") { PeerReceiver.reconnectNow() }.apply {
                isEnabled = PeerReceiver.source != null; alpha = if (isEnabled) 1f else 0.5f
            }, full())
            form.addView(label("If that doesn't work, press Cast again on $name.", 18f, SOFT))
        }
        form.addView(smallButton(if (connecting) "Cancel" else "Back") { PeerReceiver.stop() }, full())
    }

    // ------------------------------------------------------------------ sender

    private fun startCasting() {
        val t = target() ?: return
        targetId = t.id
        lastReply = null
        if (ShareService.screen.running) { chosen = ShareService.screen; sendInvite(); return }
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.POST_NOTIFICATIONS
        // Audio: Android's playback capture needs this permission. It records what this device plays, never the microphone.
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.RECORD_AUDIO
        // v7.2: one system dialog at a time (permission prompt, then the capture prompt).
        if (wanted.isNotEmpty()) { castAfterPermissions = true; requestPermissions(wanted.toTypedArray(), REQ_PERMS); return }
        askCapture()
    }

    private var castAfterPermissions = false
    private var cameraAfterPermissions = false

    /** v8: like startCasting(), but the camera; no screen-capture prompt, just the camera permission. */
    private fun startCameraCasting() {
        val t = target() ?: return
        targetId = t.id
        lastReply = null
        if (ShareService.cam.running) { chosen = ShareService.cam; sendInvite(); return }
        val wanted = mutableListOf<String>()
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) wanted += Manifest.permission.CAMERA
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.POST_NOTIFICATIONS
        if (wanted.isNotEmpty()) { cameraAfterPermissions = true; requestPermissions(wanted.toTypedArray(), REQ_PERMS); return }
        launchCamera()
    }

    private fun launchCamera() {
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            senderNote = "DexCast needs the camera permission. Allow it in Settings → Apps → DexCast → Permissions."; render(); return
        }
        chosen = ShareService.cam
        CameraActivity.launch(this, CameraPlan.BACK, forPeer = true)
        senderNote = "Starting the camera…"
        pendingInvite = true
        render()
    }

    private fun askCapture() {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        @Suppress("DEPRECATION")
        startActivityForResult(mpm.wholeScreenCaptureIntent(), REQ_CAPTURE)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_PERMS && castAfterPermissions) { castAfterPermissions = false; if (!ShareService.screen.running) askCapture() }
        if (requestCode == REQ_PERMS && cameraAfterPermissions) { cameraAfterPermissions = false; if (!ShareService.cam.running) launchCamera() }
        render()
    }

    @Deprecated("Activity result API is not used in this dependency-free app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAPTURE) return
        if (resultCode != RESULT_OK || data == null) { senderNote = "Screen capture wasn't allowed. Press Cast and choose Start."; render(); return }
        startForegroundService(Intent(this, ShareService::class.java)
            .putExtra(ShareService.EXTRA_RESULT_CODE, resultCode)
            .putExtra(ShareService.EXTRA_DATA, data)
            .putExtra(ShareService.EXTRA_FOR_PEER, true))
        chosen = ShareService.screen
        senderNote = "Starting…"
        pendingInvite = true
        render()
    }

    /** Asks the other device to show this screen. Network on a worker thread. */
    private fun sendInvite() {
        val t = target()
        if (t == null) { senderNote = "Can't see your other device. Open DexCast Phone ↔ Tablet on it."; render(); return }
        if (inviting) return
        // Each share has its own port; guessing one could open the other share.
        val port = peerShare()?.activeServer?.boundControlPort?.takeIf { it > 0 }
        if (port == null) { senderNote = "Sharing stopped. Press Cast to start again."; render(); return }
        inviting = true
        senderNote = "Asking ${t.name}…"
        render()
        val invite = PeerInvite(myId, cleanPeerName(myName) ?: "Android", port)
        Thread {
            var err: String? = null
            val r = try { PeerLinkClient.invite(t.host, t.port, invite) } catch (e: Exception) { err = e.message ?: e.javaClass.simpleName; null }
            main.post {
                inviting = false
                lastReply = r
                senderNote = when {
                    r == null -> "${t.name} (${t.host}) didn't answer: $err.\nOn it, open DexCast → Phone ↔ Tablet and keep that screen on, then press \"Send again\"."
                    !r.accepted -> "${t.name} said: ${r.reason ?: "not now"}"
                    else -> ""
                }
                render()
            }
        }.start()
    }

    private fun onControlButton() {
        val other = target()?.name ?: "the other device"
        if (ShareService.peerControlAllowed(this)) {
            if (!InputService.enabled) { openAccessibility(); return }
            ShareService.setPeerControlAllowed(this, false); render(); return
        }
        AlertDialog.Builder(this)
            .setTitle("Let $other control this $kind?")
            .setMessage("While you cast, taps, swipes, pinches and typing on $other will work here too.\n\n" +
                "Android calls this an Accessibility permission. DexCast only uses it to do the taps and typing the other screen sends, " +
                "and only while you are casting.\n\nYou can turn it off here any time. This is optional: casting works without it.")
            .setPositiveButton("Allow") { _, _ ->
                ShareService.setPeerControlAllowed(this, true)
                if (!InputService.enabled) openAccessibility()
                render()
            }
            .setNegativeButton("Not now", null)
            .show()
    }

    private fun openAccessibility() {
        try { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
        catch (_: Exception) { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }
    }

    // ------------------------------------------------------------------ video, touch, keyboard

    private fun buildVideo() {
        videoBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK); visibility = View.GONE }
        val bar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(6), dp(6), dp(6), dp(6)) }
        fun tool(t: String, onClick: () -> Unit) = Button(this).apply {
            text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            background = rounded(BUTTON); minHeight = dp(52); setPadding(dp(14), 0, dp(14), 0)
            setOnClickListener { onClick() }
        }.also { bar.addView(it, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { marginEnd = dp(8) }) }
        tool("✕ Stop") { PeerReceiver.stop() }
        tool("⤓ Hide") { moveTaskToBack(true) }
        keyButtons += tool("◀ Back") { sendKey("back") }
        keyButtons += tool("● Home") { sendKey("home") }
        keyButtons += tool("▤ Apps") { sendKey("recents") }
        keyboardButton = tool("⌨ Keyboard") { toggleKeyboard() }.also { keyButtons += it }
        touchButton = tool("Touch") { localTouch = !localTouch; prefs.edit().putBoolean("touch", localTouch).apply(); refreshToolbar() }
        soundButton = tool("Sound") {
            PeerReceiver.setSound(!Control.macAudio)
            prefs.edit().putBoolean("sound", Control.macAudio).apply()
            refreshToolbar()
        }
        // v7 B: clipboard and files to the device being watched (drop files on the picture works too).
        tool("📋 Send clipboard") { android.widget.Toast.makeText(this, PeerExtras.sendClipboardNow(this), android.widget.Toast.LENGTH_SHORT).show() }
        tool("📎 Send file") { pickFileToSend() }
        toolbarNote = TextView(this).apply { setTextColor(NOTE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f); setPadding(dp(8), 0, dp(8), 0) }
        bar.addView(toolbarNote)
        videoBox.addView(HorizontalScrollView(this).apply { addView(bar) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        val frame = FrameLayout(this)
        surface = AspectSurfaceView(this)
        surface.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(h: SurfaceHolder) { surfaceReady = true; ensureDecoder() }
            override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}
            override fun surfaceDestroyed(h: SurfaceHolder) { surfaceReady = false; releaseDecoder() }
        })
        surface.setOnTouchListener { v, ev -> onVideoTouch(v, ev); true }
        surface.setOnDragListener(PeerExtras.dropListener(this))   // v7 B
        frame.addView(surface, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        keys = KeyCaptureView(this) { msgs -> msgs.forEach { PeerReceiver.send(it) } }
        frame.addView(keys, FrameLayout.LayoutParams(1, 1))
        videoBox.addView(frame, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        root.addView(videoBox, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    private fun canControl() = PeerReceiver.remoteControlOn && localTouch

    private fun refreshToolbar() {
        val name = PeerReceiver.source?.name ?: "the other device"
        touchButton?.text = if (localTouch) "Touch: On" else "Touch: Off"
        soundButton?.text = if (Control.macAudio) "Sound: On" else "Sound: Off"
        keyButtons.forEach { it.visibility = if (canControl()) View.VISIBLE else View.GONE }
        keyboardButton?.visibility = if (canControl() && PeerReceiver.has(MultiTouch.TYPING)) View.VISIBLE else View.GONE
        if (!canControl()) hideKeyboard()
        toolbarNote.text = when {
            PeerReceiver.lostReason.endsWith("Trying again…") -> PeerReceiver.lostReason
            localTouch && !PeerReceiver.remoteControlOn -> "Watching only. To control $name, turn it on there."
            else -> ""
        }
    }

    private fun sendKey(k: String) { if (PeerReceiver.remoteControlOn) PeerReceiver.send(ShareControl.key(k)) }

    private fun toggleKeyboard() {
        val imm = getSystemService(InputMethodManager::class.java)
        if (keys.showing) hideKeyboard()
        else { keys.requestFocus(); imm.showSoftInput(keys, 0); keys.showing = true }
        keyboardButton?.text = if (keys.showing) "⌨ Hide keyboard" else "⌨ Keyboard"
    }

    private fun hideKeyboard() {
        if (!::keys.isInitialized || !keys.showing) return
        getSystemService(InputMethodManager::class.java).hideSoftInputFromWindow(keys.windowToken, 0)
        keys.showing = false; keys.reset()
        keyboardButton?.text = "⌨ Keyboard"
    }

    private fun onVideoTouch(v: View, ev: MotionEvent) {
        if (!canControl()) return
        val action = when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> "down"
            MotionEvent.ACTION_MOVE -> "move"
            MotionEvent.ACTION_UP -> "up"
            MotionEvent.ACTION_CANCEL -> "cancel"
            MotionEvent.ACTION_POINTER_DOWN -> "pointer-down"
            MotionEvent.ACTION_POINTER_UP -> "pointer-up"
            else -> return
        }
        val pts = LinkedHashMap<Int, Pair<Float, Float>>()
        for (i in 0 until ev.pointerCount) pts[ev.getPointerId(i)] = ev.getX(i) to ev.getY(i)
        val lift = if (ev.actionMasked == MotionEvent.ACTION_POINTER_UP || ev.actionMasked == MotionEvent.ACTION_UP) ev.getPointerId(ev.actionIndex) else null
        gestures.map(action, pts, lift, v.width, v.height, ev.eventTime, PeerReceiver.has(MultiTouch.FEATURE)).forEach { PeerReceiver.send(it) }
    }

    private fun ensureDecoder() {
        if (!surfaceReady || decoder != null || PeerReceiver.state != PeerReceiver.State.VIEWING || PeerReceiver.videoW <= 0) return
        val dec = VideoDecoder(surface.holder.surface, PeerReceiver.codec, PeerReceiver.videoW.coerceAtLeast(64), PeerReceiver.videoH.coerceAtLeast(64)) { _, _, _, _ -> }
        try {
            dec.start()
            decoder = dec
            PeerReceiver.wantKeyframe()
        } catch (e: Exception) {
            toolbarNote.text = "Video decoder failed: ${e.message}"
        }
    }

    private fun releaseDecoder() { decoder?.release(); decoder = null }

    companion object {
        const val PREFS = "dexcast-peer"
        const val EXTRA_INCOMING = "incoming"
        /** True while this screen is on screen (the receiver service uses it). */
        @Volatile var visible = false
        /** v7.2: elapsedRealtime when this screen last closed (0 = never), for the receiver's grace period. */
        @Volatile var closedAt = 0L
        private const val REQ_CAPTURE = 61
        private const val REQ_PERMS = 62
        private val BG = Color.rgb(16, 18, 24)
        private val ACCENT = Color.rgb(37, 99, 235)
        private val DANGER = Color.rgb(200, 50, 50)
        private val BUTTON = Color.rgb(48, 54, 68)
        private val FIELD = Color.rgb(36, 40, 52)
        private val GOOD = Color.rgb(120, 230, 140)
        private val NOTE = Color.rgb(255, 200, 110)
        private val SOFT = Color.rgb(190, 190, 190)
        private val CODE_COLOR = Color.rgb(0, 220, 255)
    }
}

/**
 * v7: an invisible view that owns the soft keyboard while watching. Whatever the keyboard types is
 * turned into `text` / `key` messages (TypingTranslator) and sent to the other device, where the
 * accessibility service writes it into the focused field.
 */
class KeyCaptureView(context: Context, private val out: (List<JSONObject>) -> Unit) : View(context) {
    private val t = TypingTranslator()
    var showing = false

    init { isFocusable = true; isFocusableInTouchMode = true }

    fun reset() = t.reset()
    override fun onCheckIsTextEditor() = true

    override fun onCreateInputConnection(info: EditorInfo): InputConnection {
        info.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS or InputType.TYPE_TEXT_FLAG_MULTI_LINE
        info.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_ACTION_NONE
        return object : BaseInputConnection(this, false) {
            override fun commitText(text: CharSequence, newCursorPosition: Int): Boolean {
                val s = text.toString()
                out(if (s == "\n") t.enter() else t.commit(s)); return true
            }
            override fun setComposingText(text: CharSequence, newCursorPosition: Int): Boolean { out(t.setComposing(text.toString())); return true }
            override fun finishComposingText(): Boolean { t.finishComposing(); return true }
            override fun deleteSurroundingText(beforeLength: Int, afterLength: Int): Boolean { out(t.deleteBefore(beforeLength)); return true }
            override fun performEditorAction(actionCode: Int): Boolean { out(t.enter()); return true }
            override fun sendKeyEvent(event: KeyEvent): Boolean {
                if (event.action != KeyEvent.ACTION_DOWN) return true
                when (event.keyCode) {
                    KeyEvent.KEYCODE_DEL -> out(t.deleteBefore(1))
                    KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> out(t.enter())
                    KeyEvent.KEYCODE_FORWARD_DEL -> out(listOf(ShareControl.key("delete")))
                    KeyEvent.KEYCODE_TAB -> out(listOf(ShareControl.key("tab")))
                    else -> {
                        val c = event.unicodeChar
                        if (c != 0) out(t.commit(String(Character.toChars(c))))
                    }
                }
                return true
            }
        }
    }
}
