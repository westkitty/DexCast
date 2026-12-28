package com.westkitty.dexcast.tablet

import android.media.MediaFormat
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import android.view.WindowManager

/**
 * Foreground service that owns one share: its capture, encoder and server. This class shares the screen;
 * CameraShareService shares the camera. The two run at the same time, each with its own [state].
 */
open class ShareService : Service() {
    protected open val state: ShareState get() = screen
    private val isCameraShare: Boolean get() = state === ShareService.cam
    private val notificationId: Int get() = if (isCameraShare) CAMERA_NOTIFICATION_ID else NOTIFICATION_ID

    // This share's own values, under the short names used throughout this file.
    private var running: Boolean get() = state.running; set(v) { state.running = v }
    private var forPeer: Boolean get() = state.forPeer; set(v) { state.forPeer = v }
    private var cameraOn: Boolean get() = state.cameraOn; set(v) { state.cameraOn = v }
    private var cameraFacing: String get() = state.cameraFacing; set(v) { state.cameraFacing = v }
    private var cameraLive: Boolean get() = state.cameraLive; set(v) { state.cameraLive = v }
    private var endedByAndroid: Boolean get() = state.endedByAndroid; set(v) { state.endedByAndroid = v }
    private var pairCode: String get() = state.pairCode; set(v) { state.pairCode = v }
    private var status: String get() = state.status; set(v) { state.status = v }
    private var detail: String get() = state.detail; set(v) { state.detail = v }
    private var viewerName: String? get() = state.viewerName; set(v) { state.viewerName = v }
    private var peerViewer: String? get() = state.peerViewer; set(v) { state.peerViewer = v }
    private var activeServer: ShareServer? get() = state.activeServer; set(v) { state.activeServer = v }
    private var viewerStats: String get() = state.viewerStats; set(v) { state.viewerStats = v }
    private var lastFile: String get() = state.lastFile; set(v) { state.lastFile = v }
    private var audioNote: String get() = state.audioNote; set(v) { state.audioNote = v }
    private var micLive: Boolean get() = state.micLive; set(v) { state.micLive = v }
    private var micNote: String get() = state.micNote; set(v) { state.micNote = v }
    private var autoNote: String get() = state.autoNote; set(v) { state.autoNote = v }
    private var recording: Boolean get() = state.recording; set(v) { state.recording = v }
    private var recordNote: String get() = state.recordNote; set(v) { state.recordNote = v }
    private var muted: Boolean get() = state.muted; set(v) { state.muted = v }
    private var overlayNote: String get() = state.overlayNote; set(v) { state.overlayNote = v }
    private var projection: MediaProjection? = null
    /** v8: set when this share is a camera (webcam) instead of the screen. */
    private var camera: CameraSource? = null
    private var cameraSurface: android.view.Surface? = null
    @Volatile private var cameraRetry = 0
    @Volatile private var cameraFrameReady = false
    private val retryCamera = Runnable {
        if (server?.viewerConnected == true && !cameraLive) cameraForViewer(viewerName)
    }
    /** How the device is held, in quarter turns from its natural position (camera sharing only). */
    private var held = 0
    private val tilt by lazy {
        object : android.view.OrientationEventListener(this) {
            override fun onOrientationChanged(degrees: Int) {
                val now = CameraPlan.quarterTurn(held, degrees)
                if (now != held) { held = now; publishCameraStatus() }
            }
        }
    }
    private var wakeLock: android.os.PowerManager.WakeLock? = null
    private var encoder: ScreenEncoder? = null
    private var server: ShareServer? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var nsd: NsdManager? = null
    private var nsdListener: NsdManager.RegistrationListener? = null
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null
    private var discoveryRetries = 0
    private var ending = false
    private val retryDiscovery = Runnable { if (!ending && server != null) advertise() }
    private val refreshDiscovery = Runnable {
        if (!ending && server != null) {
            discoveryRetries = 0
            clearAdvertisement()
            main.removeCallbacks(retryDiscovery)
            main.postDelayed(retryDiscovery, 800)
        }
    }
    private val main = Handler(Looper.getMainLooper())
    private var audio: AudioCapture? = null
    private var mic: MicCapture? = null
    /** The connected viewer asked for sound (kept so turning the mic switch on later can start it). */
    private var viewerWantsAudio = false
    private var displayListener: DisplayManager.DisplayListener? = null
    private val worker = java.util.concurrent.Executors.newSingleThreadExecutor()
    /** Q17: every 15 s, battery/temperature/Wi-Fi to a viewer that asked for it. Reading is cheap; sending is off the main thread. */
    private val healthTick = object : Runnable {
        override fun run() {
            if (!running) return
            val msg = try { DeviceHealthProbe.read(this@ShareService) } catch (_: Exception) { null }
            val srv = server
            if (msg != null && srv != null) try { worker.execute { srv.sendHealth(msg) } } catch (_: Exception) {}
            main.postDelayed(this, 15_000)
        }
    }
    @Volatile private var tuner: AutoTuner? = null
    @Volatile private var recorder: ClipRecorder? = null
    private var overlay: QuickOverlay? = null
    private val overlayTick = object : Runnable {
        override fun run() { overlay?.refresh(); if (overlay != null) main.postDelayed(this, 1000) }
    }

    /** v7.2: ends a phone/tablet cast that nobody is watching any more (see CastLifecycle). */
    private val autoStop = Runnable { end("Stopped: nobody was watching.") }

    /** Why this share is ending, kept so onDestroy can't replace it with a bare "Stopped". */
    private var endReason: String? = null
    private fun end(why: String) { endReason = why; status = why; stopSelf() }

    private fun applyCast(a: CastLifecycle.Action) = main.post {
        when (a) {
            CastLifecycle.Action.None -> {}
            CastLifecycle.Action.CancelPendingStop -> main.removeCallbacks(autoStop)
            is CastLifecycle.Action.StopAfter -> { main.removeCallbacks(autoStop); main.postDelayed(autoStop, a.ms) }
            CastLifecycle.Action.StopNow -> { main.removeCallbacks(autoStop); end("Stopped by the other device.") }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_RECORD) { if (recorder == null) startRecording() else stopRecording(); return START_NOT_STICKY }
        if (intent?.action == ACTION_STOP) { stopSelf(); return START_NOT_STICKY }
        if (intent?.action == ACTION_MUTE) { muted = !muted; overlay?.refresh(); updateNotification(); return START_NOT_STICKY }
        if (intent?.action == ACTION_OVERLAY) { syncOverlay(); return START_NOT_STICKY }
        if (intent?.action == ACTION_MIC) { if (cameraOn) { refreshForegroundType(); updateMic() }; return START_NOT_STICKY }
        if (intent?.action == ACTION_FLIP_CAMERA) { setCamera(CameraPlan.FLIP); return START_NOT_STICKY }
        if (intent?.action == ACTION_CAMERA) { intent.getStringExtra(EXTRA_FACING)?.let(::setCamera); return START_NOT_STICKY }
        if (projection != null || camera != null) return START_NOT_STICKY
        // Notification replies/dismissals and "Send clipboard" from the viewer (Mac or phone/tablet) need the handler.
        PeerExtras.install(this)
        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, 0) ?: 0
        forPeer = intent?.getBooleanExtra(EXTRA_FOR_PEER, false) == true
        val facing = if (isCameraShare) CameraPlan.parseFacing(intent?.getStringExtra(EXTRA_FACING)) ?: CameraPlan.BACK else null
        cameraOn = facing != null
        cameraFacing = facing ?: ""
        @Suppress("DEPRECATION")
        val data: Intent? = intent?.getParcelableExtra(EXTRA_DATA)
        if (facing != null && Build.VERSION.SDK_INT >= 30)
            startForeground(notificationId, notification(), cameraServiceType())
        else if (facing == null && Build.VERSION.SDK_INT >= 29)
            startForeground(notificationId, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        else startForeground(notificationId, notification())
        if (facing != null && checkSelfPermission(android.Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            fail("Couldn't start the camera: allow DexCast to use the camera"); return START_NOT_STICKY
        }
        if (facing == null && data == null) { fail("No screen-capture permission"); return START_NOT_STICKY }
        try {
            begin(resultCode, data, facing)
            applyCast(CastLifecycle.onStarted(forPeer))
        } catch (e: Exception) {
            Log.e(TAG, "share failed", e)
            fail("Couldn't start sharing: ${e.message}")
        }
        return START_NOT_STICKY
    }

    private fun begin(resultCode: Int, data: Intent?, facing: String?) {
        var p: MediaProjection? = null
        if (facing == null) {
            val mpm = getSystemService(MediaProjectionManager::class.java)
            p = mpm.getMediaProjection(resultCode, data!!) ?: error("screen capture was not allowed")
            projection = p
            p.registerCallback(object : MediaProjection.Callback() {
                override fun onStop() {
                    main.post {
                        if (ending) return@post   // our own stop() also lands here
                        endedByAndroid = true
                        end("Android ended sharing. Tap Share again to continue.")
                        if (!forPeer) notifyEnded()
                    }
                }
            }, main)
        }
        val cam = if (facing != null) CameraSource(this) else null
        val camSize = cam?.let { it.planSize() ?: run { it.release(); error("this device's camera offers no usable video size") } }
        camera = cam
        // v8.1: a camera that stopped (another app took it, hardware error) ends the camera share, so no
        // indicator ever claims CAMERA ON for a camera that isn't running.
        cam?.onError = { msg -> main.post { if (camera === cam) fail(msg) } }
        cam?.onFrame = { cameraFrameReady = true; cameraRetry = 0 }
        cam?.onInterrupted = { main.post {
            if (camera === cam && cameraLive) {
                cam.close()
                cameraFrameReady = false
                cameraLive = false
                status = "Camera interrupted. Reconnecting…"
                overlay?.refresh()
                updateNotification()
                val delay = (1_000L shl cameraRetry).coerceAtMost(10_000L)
                cameraRetry = (cameraRetry + 1).coerceAtMost(4)
                main.removeCallbacks(retryCamera)
                main.postDelayed(retryCamera, delay)
            }
        } }

        val screen = getSystemService(WindowManager::class.java).screenBounds()
        val bounds = if (camSize != null) android.graphics.Rect(0, 0, camSize.w, camSize.h) else screen
        val gate = PairingGate()
        pairCode = gate.code
        val store = TrustStore()
        // One live list of paired viewers for both shares, so neither saves over a pairing the other just made.
        val trust = store.live(this)
        val peerStore = TrustStore(TrustStore.PEER_PREFS)
        val peerTrust = peerStore.live(this)
        paired = trust.token != null
        lateinit var srv: ShareServer
        val enc = ScreenEncoder(bounds.width(), bounds.height(), resources.displayMetrics.densityDpi,
            fps = if (cam != null) CameraPlan.FPS else 60) { d, k, ps, cap, encUs ->
            if (cam == null || cameraFrameReady) srv.sendFrame(d, k, ps, cap, encUs)
            recorder?.video(d, k, cap)
        }
        enc.exactSize = cam != null
        enc.reconfigure(bounds.width(), bounds.height(), savedPreset(this))   // no display yet: just records the preset
        enc.prepare()
        if (getSharedPreferences(PREFS, MODE_PRIVATE).getBoolean("autoQuality", true)) tuner = AutoTuner()
        val incoming = DownloadsIncoming(this)
        srv = ShareServer(gate, object : ShareServer.Listener {
            override fun onInput(e: InputEvent) {
                if (isCameraShare) return   // someone watching the camera can't see the screen, so never tap on it
                // v6: a phone/tablet viewer may only control this device after the owner turned that on here.
                if (srv.viewerIsPeer && !peerControlAllowed(this@ShareService)) return
                InputService.instance?.handle(e)
            }
            override fun onKeyframeRequested() {
                encoder?.requestKeyframe()
                redrawStillScreen()
            }
            override fun onViewerChanged(name: String?) {
                viewerName = name
                // Stay sharing after a drop so the Mac can press View Tablet again without a new capture prompt.
                status = if (camera != null) (if (name == null) "Camera ready — it turns on when a viewer connects" else "Camera on — streaming to $name")
                         else if (name == null) "Waiting for the Mac (still sharing)" else "Sharing to $name"
                if (camera != null) main.post { cameraForViewer(if (srv.viewerConnected) viewerName else null) }
                if (name == null) main.post { viewerWantsAudio = false; updateMic() }
                peerViewer = if (name != null && srv.viewerIsPeer) name else null
                if (peerViewer != null) sendPeerControlStatus()
                applyCast(CastLifecycle.onViewerChanged(forPeer, name, srv.viewerIsPeer))
                updateNotification()
                encoder?.requestKeyframe()
                if (name != null) redrawStillScreen()
            }
            override fun onPairingRejected() { status = "Someone tried a wrong pairing code" }
            override fun onTrusted(token: String, issuedNew: Boolean) {
                store.saveLive(this@ShareService)   // v8.3: every paired viewer, not just the newest
                paired = true
            }
            override fun onForgotten() {
                store.saveLive(this@ShareService)
                if (trust.stored != null) return   // v8.3: other paired viewers (e.g. the Webcam Mixer) keep working
                paired = false
                status = "This Mac was forgotten. Pair again with the code."
            }
            // ---- v4 (protocol 1.3)
            override fun onQuality(p: QualityPreset) { setPreset(p) }
            override fun onClipboard(text: String) {
                val svc = InputService.instance
                if (svc != null) svc.setClipboard(text) else InputService.pendingPaste = text
            }
            override fun onViewerStats(s: Control13.Stats) {
                viewerStats = StatusLight.summary(s.fps, s.latencyMs, s.lossPct)
                val t = tuner ?: return
                val level = t.update(s.lossPct, s.latencyMs) ?: return
                encoder?.let { current -> worker.execute { applyLevel(current, srv, level) } }
            }
            // ---- v5 (protocol 1.4)
            override fun onAutoQuality(on: Boolean) { setAutoQuality(on) }
            override fun onAudioWanted(on: Boolean) { main.post { setAudio(on) } }
            override fun incomingFiles(): ShareServer.IncomingFiles = incoming
            override fun onFileReceived(name: String, savedAs: String) { lastFile = "Received $savedAs" }
            override fun onFileFailed(name: String, reason: String) { lastFile = "Couldn't receive $name: $reason" }
            override fun onPeerTrusted(token: String, issuedNew: Boolean) { peerStore.saveLive(this@ShareService) }
            override fun onPeerForgotten() { peerStore.saveLive(this@ShareService) }
            override fun onCastStop() { applyCast(CastLifecycle.onCastStop(true)) }
            override fun onCameraCommand(cmd: String) { main.post { setCamera(cmd) } }
            override fun onCameraSettings(settings: CameraSettings, stillCurrent: () -> Boolean) {
                main.post { if (stillCurrent()) applyCameraSettings(settings) }
            }
            override fun onFileSent(name: String, ok: Boolean, reason: String?) {
                val to = peerViewer ?: "the Mac"   // v7: files also go to a phone/tablet viewer
                lastFile = if (ok) "Sent to $to's Downloads/DexCast" else "$to refused the file: ${reason ?: "error"}"
            }
        }, trust, peerTrust = peerTrust)
        if (cam == null) InputService.onClipboard = { t -> srv.sendControl(Control13.clipboard(t)) }
        srv.codec = enc.codecName; srv.fps = enc.fps
        srv.width = enc.width; srv.height = enc.height
        srv.screenName = if (cam != null) "${Build.MODEL ?: "Android"} camera" else Build.MODEL ?: "Galaxy Tab"
        srv.cameraControls = cam != null
        srv.stillRefresh = cam == null
        if (cam != null) {
            // v8.1: the encoder is ready, but the camera itself only opens once a paired viewer connects.
            cameraSurface = enc.startForSurface()
            cam.choose(facing!!)
            cameraFacing = cam.facing
            cameraLive = false
            val pm = getSystemService(android.os.PowerManager::class.java)
            wakeLock = pm.newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "dexcast:camera").apply { acquire(4 * 60 * 60 * 1000L) }
        } else {
            enc.start(p!!)
            // The foreground capture stays available while the viewer reconnects. A partial wake
            // lock keeps the encoder/network alive, never forces the physical display on or off.
            val pm = getSystemService(android.os.PowerManager::class.java)
            wakeLock = pm.newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "dexcast:screen").apply { acquire() }
        }
        encoder = enc; server = srv
        // 0.9.5: release a share server left over from an earlier session so it can't hold the ports.
        activeServer?.stop(); activeServer = null
        srv.start()
        activeServer = srv
        running = true
        endedByAndroid = false
        if (cam == null) {
            getSystemService(NotificationManager::class.java).cancel(ENDED_ID)
            watchRotation(enc, srv)
        }
        main.removeCallbacks(healthTick); main.postDelayed(healthTick, 3_000)
        status = if (cam != null) "Camera ready — it turns on when a viewer connects" else "Waiting for the Mac"
        detail = (if (cam != null) CameraPlan.label(cam.facing) + " · " else "") +
            "${enc.codecName.uppercase()} ${enc.width}×${enc.height} @ ${enc.fps} fps"

        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val wifiMode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wifiLock = wm.createWifiLock(wifiMode, "dexcast-share").apply { acquire() }
        advertise()
        watchSharingNetwork()
        if (isCameraShare) cameraService = this else screenService = this
        other()?.syncOverlay()   // the camera's toolbar makes way for the screen's before that one appears
        syncOverlay()
    }

    /** v8.1: camera runs only while a paired viewer watches (privacy, battery). Main thread. */
    private fun cameraForViewer(viewer: String?) {
        val cam = camera ?: return
        val s = cameraSurface ?: return
        if (viewer == null) {
            main.removeCallbacks(retryCamera)
            cameraRetry = 0
        }
        when (CameraPlan.onViewer(cameraLive, viewer)) {
            CameraPlan.Step.OPEN -> {
                main.removeCallbacks(retryCamera)
                cameraFrameReady = false
                cameraLive = true
                watchTilt()
                status = "Camera on — streaming to $viewer"
                cam.open(cam.facing, s, encoder?.fps ?: CameraPlan.FPS)
                cameraFacing = cam.facing
                main.postDelayed({ encoder?.requestKeyframe() }, 400)
                main.postDelayed({ encoder?.requestKeyframe() }, 1200)
            }
            CameraPlan.Step.CLOSE -> { cam.close(); cameraFrameReady = false; cameraLive = false; tilt.disable() }
            CameraPlan.Step.NONE -> Unit
        }
        publishCameraStatus()
        overlay?.refresh()
        updateNotification()
    }

    /** v8: front/back/flip. Same size on both cameras (CameraPlan.pick), so the stream just continues. */
    private fun setCamera(cmd: String) {
        val cam = camera ?: return
        val next = CameraPlan.next(cam.facing, cmd) { cam.cameraId(it) != null } ?: return
        applyCameraSettings(CameraSettings(lens = next))
    }

    private fun watchTilt() {
        // Until the sensor reports, go by how the screen is turned.
        @Suppress("DEPRECATION")
        val screen = getSystemService(WindowManager::class.java).defaultDisplay.rotation
        held = (360 - screen * 90) % 360
        if (tilt.canDetectOrientation()) tilt.enable()
    }

    private fun publishCameraStatus() {
        val cam = camera ?: return
        val srv = server ?: return
        val enc = encoder ?: return
        val preset = CameraPreset.entries.firstOrNull { it.width == enc.width && it.height == enc.height && it.fps == enc.fps }
        srv.sendCameraStatus(CameraControl.capabilities(cam.available(), cam.canLock(), cam.hasTorch(),
            CameraPreset.entries.filter { cam.supports(cam.facing, it) }))
        srv.sendCameraStatus(CameraControl.settings(CameraControl.STATE,
            CameraSettings(cam.facing, cam.aeAfLock, cam.torch, preset,
                CameraPlan.upright(cam.sensorOrientation(), held, cam.facing))))
    }

    private fun applyCameraSettings(settings: CameraSettings) {
        val cam = camera ?: return
        val old = encoder ?: return
        val srv = server ?: return
        val lens = settings.lens?.takeIf { cam.cameraId(it) != null } ?: cam.facing
        val active = CameraPreset.entries.firstOrNull { it.width == old.width && it.height == old.height && it.fps == old.fps }
        val preset = settings.preset?.takeIf { cam.supports(lens, it) }
            ?: if (lens != cam.facing && active != null && !cam.supports(lens, active)) {
                CameraPreset.entries.firstOrNull { cam.supports(lens, it) }
            } else null
        val rebuild = preset != null && preset != active
        if (rebuild && recorder != null) { publishCameraStatus(); return }
        if (rebuild) {
            val replacement = ScreenEncoder(preset.width, preset.height, resources.displayMetrics.densityDpi, preset.fps) { d, k, ps, cap, us ->
                if (cameraFrameReady) srv.sendFrame(d, k, ps, cap, us)
                recorder?.video(d, k, cap)
            }
            replacement.exactSize = true
            replacement.requiredCodec = if (old.codecName == "hevc") MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
            val surface = try {
                replacement.reconfigure(preset.width, preset.height, old.preset)
                replacement.prepare()
                replacement.startForSurface()
            } catch (e: Exception) {
                replacement.stop()
                Log.w(TAG, "Couldn't change camera video size", e)
                publishCameraStatus()
                return
            }
            cam.close()
            old.stop()
            encoder = replacement
            cameraSurface = surface
            srv.width = replacement.width
            srv.height = replacement.height
            srv.fps = replacement.fps
            srv.sendControl(Control13.size(replacement.width, replacement.height))
        }
        val target = cameraSurface ?: return
        val currentEncoder = encoder ?: return
        if (cameraLive && (rebuild || lens != cam.facing)) {
            cameraFrameReady = false
            cam.open(lens, target, currentEncoder.fps)
        } else cam.choose(lens)
        cam.setControls(settings.aeAfLock, settings.torch) {
            main.post { if (camera === cam) publishCameraStatus() }
        }
        cameraFacing = cam.facing
        overlay?.refresh()
        val enc = encoder
        detail = CameraPlan.label(cam.facing) + (enc?.let { " · ${it.codecName.uppercase()} ${it.width}×${it.height} @ ${it.fps} fps" } ?: "")
        main.postDelayed({ encoder?.requestKeyframe() }, 400)
        updateNotification()
    }

    // ---- v5 quality from the Mac's slider or the tablet's toolbar
    private fun setPreset(p: QualityPreset) {
        getSharedPreferences(PREFS, MODE_PRIVATE).edit().putString("quality", p.wire).apply()
        val enc = encoder ?: return; val srv = server ?: return
        worker.execute { rebuild(enc, srv, enc.screenSizeNow(), p) }
    }

    private fun setAutoQuality(on: Boolean) {
        getSharedPreferences(PREFS, MODE_PRIVATE).edit().putBoolean("autoQuality", on).apply()
        tuner = if (on) AutoTuner() else null
        autoNote = if (on) "Quality: Auto" else ""
        val enc = encoder ?: return; val srv = server ?: return
        if (on) tuner?.let { t -> worker.execute { applyLevel(enc, srv, t.level) } }
    }

    /** Toolbar choice: null = Auto, else a fixed preset (turns Auto off, like the Mac slider). */
    private fun setLocalQuality(p: QualityPreset?) {
        if (p == null) setAutoQuality(true) else { setAutoQuality(false); setPreset(p) }
    }

    /** The other kind of share, when it is running too. Main thread. */
    private fun other(): ShareService? = if (isCameraShare) screenService else cameraService

    /**
     * Shows the floating toolbar when sharing and "Display over other apps" is allowed; hides it otherwise.
     * Only one at a time: with both shares on, it is the screen's.
     */
    private fun syncOverlay() {
        val want = running && !(isCameraShare && ShareService.screen.running) && getSharedPreferences(PREFS, MODE_PRIVATE).getBoolean("overlay", true)
        if (!want) { overlay?.hide(); overlay = null; return }
        if (overlay?.showing == true) return
        val o = QuickOverlay(this, camera = cameraOn, cameraLive = { cameraLive }, actions = object : QuickOverlay.Actions {
            override fun muted() = muted
            override fun toggleMute() { muted = !muted; updateNotification() }
            override fun quality(): QualityPreset? = if (tuner != null) null else savedPreset(this@ShareService)
            override fun setQuality(p: QualityPreset?) = setLocalQuality(p)
            override fun recording() = recorder != null
            override fun toggleRecording() { if (recorder == null) startRecording() else stopRecording() }
            override fun stop() { stopSelf() }
        })
        if (o.show()) { overlay = o; overlayNote = ""; main.removeCallbacks(overlayTick); main.post(overlayTick) }
        else overlayNote = "Floating toolbar off: allow \"Display over other apps\" for DexCast"
    }

    private fun updateNotification() {
        try { getSystemService(NotificationManager::class.java).notify(notificationId, notification()) } catch (_: Exception) {}
    }

    private fun ScreenEncoder.screenSizeNow(): Pair<Int, Int> {
        val b = getSystemService(WindowManager::class.java).screenBounds()
        return b.width() to b.height()
    }

    /** Rotation or quality change: new encoder size, tell the viewer, force a keyframe. */
    private fun rebuild(enc: ScreenEncoder, srv: ShareServer, size: Pair<Int, Int>, p: QualityPreset) {
        if (camera != null) { enc.setBitrate(p.tabletBitrate); return }   // camera: fixed size, only the bitrate changes
        try {
            enc.reconfigure(size.first, size.second, p)
            srv.width = enc.width; srv.height = enc.height
            srv.sendControl(Control13.size(enc.width, enc.height))
            enc.requestKeyframe()
            detail = "${enc.codecName.uppercase()} ${enc.width}×${enc.height} @ ${enc.fps} fps · ${p.label}"
        } catch (e: Exception) { Log.e(TAG, "encoder rebuild failed", e) }
    }

    private fun watchRotation(enc: ScreenEncoder, srv: ShareServer) {
        val dm = getSystemService(DisplayManager::class.java) ?: return
        val l = object : DisplayManager.DisplayListener {
            override fun onDisplayAdded(id: Int) {}
            override fun onDisplayRemoved(id: Int) {}
            override fun onDisplayChanged(id: Int) {
                if (id != android.view.Display.DEFAULT_DISPLAY) return
                val size = enc.screenSizeNow()
                val landscapeNow = size.first >= size.second
                if (landscapeNow != (enc.width >= enc.height)) worker.execute { rebuild(enc, srv, size, enc.preset) }
            }
        }
        dm.registerDisplayListener(l, main)
        displayListener = l
    }

    private fun micAllowed() = checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
    private fun micWanted() = getSharedPreferences("camera-power", MODE_PRIVATE).getBoolean(MicPlan.PREF, false)

    /** Camera services may add the microphone type only once the person allowed it and turned it on. */
    private fun cameraServiceType(): Int {
        var t = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
        if (Build.VERSION.SDK_INT >= 30 && micWanted() && micAllowed()) t = t or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
        return t
    }
    private fun refreshForegroundType() {
        if (Build.VERSION.SDK_INT < 30) return
        try { startForeground(notificationId, notification(), cameraServiceType()) }
        catch (e: Exception) { Log.w(TAG, "couldn't add the microphone to the camera service", e); micNote = "Couldn't open the microphone: start the camera again" }
    }

    /** Opens or closes the microphone to match MicPlan (main thread). */
    private fun updateMic() {
        val want = MicPlan.shouldCapture(cameraOn, micWanted(), micAllowed(), server?.viewerConnected == true, viewerWantsAudio)
        if (!want) {
            mic?.stop(); mic = null
            if (micLive) { micLive = false; updateNotification() }
            return
        }
        if (mic != null) return
        val m = MicCapture { buf, n, us -> if (!muted) server?.sendAudio(buf, n, MicCapture.CHANNELS, MicCapture.RATE, us) }
        if (m.start()) { mic = m; micLive = true; micNote = "" } else { micNote = "This device refused the microphone (another app may be using it)" }
        updateNotification()
    }

    private fun setAudio(on: Boolean) {
        viewerWantsAudio = on
        if (cameraOn) { updateMic(); return }
        if (!on) { audio?.stop(); audio = null; return }
        if (audio != null) return
        val p = projection ?: return
        if (checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            audioNote = "Audio off: allow DexCast to record audio (it only captures what the tablet plays)"; return
        }
        val a = AudioCapture(p) { buf, n, us ->
            if (!muted) server?.sendAudio(buf, n, AudioCapture.CHANNELS, AudioCapture.RATE, us)
            recorder?.audio(buf.copyOf(n), AudioCapture.CHANNELS, AudioCapture.RATE)
        }
        audioNote = if (a.start()) "Sending tablet audio" else "This tablet refused audio capture"
        audio = a
    }

    /** v5 auto-tune: bitrate changes live; the lowest step also shrinks the picture. */
    private fun applyLevel(enc: ScreenEncoder, srv: ShareServer, level: AutoTuner.Level) {
        val wantSmall = level.scale < 1.0
        val isSmall = enc.preset.scale < 1.0
        if (wantSmall != isSmall) rebuild(enc, srv, enc.screenSizeNow(), if (wantSmall) QualityPreset.FAST else QualityPreset.BALANCED)
        enc.setBitrate(level.bitrate)
        autoNote = "Quality: Auto (${level.bitrate / 1_000_000} Mb/s)"
    }

    private fun startRecording() {
        val enc = encoder ?: return
        if (recorder != null) return
        val r = ClipRecorder(this, enc.codecName, enc.width, enc.height, audio != null, "Tablet")
        if (!r.open()) { recordNote = "Couldn't start recording"; return }
        recorder = r
        recording = true
        recordNote = "Recording to Movies/DexCast"
        enc.requestKeyframe()
    }

    private fun stopRecording() {
        val r = recorder ?: return
        recorder = null
        recording = false
        worker.execute { recordNote = r.finish()?.let { "Saved Movies/DexCast/$it" } ?: "Nothing recorded" }
    }

    /** Re-advertise the actual bound port after Wi-Fi changes; keep the authorized capture alive. */
    private fun watchSharingNetwork() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            private val links = mutableMapOf<Network, Set<String>>()
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                val addresses = properties.linkAddresses.map { it.address.hostAddress.orEmpty() }.toSet()
                if (links.put(network, addresses) != addresses) changed()
            }
            override fun onLost(network: Network) {
                links.remove(network)
                changed()
            }
            private fun changed() { main.post {
                if (!ending) {
                    main.removeCallbacks(refreshDiscovery)
                    main.postDelayed(refreshDiscovery, 1_500)
                }
            } }
        }
        try {
            cm.registerNetworkCallback(NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), callback)
            wifiCallback = callback
        } catch (e: Exception) { Log.w(TAG, "Could not watch Wi-Fi changes", e) }
    }

    private fun clearAdvertisement() {
        val listener = nsdListener
        nsdListener = null
        try { if (listener != null) nsd?.unregisterService(listener) } catch (_: Exception) {}
    }

    private fun retryAdvertisement() {
        if (ending || server == null) return
        val seconds = listOf(1L, 2L, 4L, 8L, 15L, 30L)
        val delay = seconds[discoveryRetries.coerceAtMost(seconds.lastIndex)]
        discoveryRetries = (discoveryRetries + 1).coerceAtMost(seconds.lastIndex)
        main.removeCallbacks(retryDiscovery)
        main.postDelayed(retryDiscovery, delay * 1_000)
    }

    private fun advertise() {
        if (ending || nsdListener != null) return
        val bound = server?.boundControlPort?.takeIf { it > 0 } ?: return
        val m = getSystemService(NsdManager::class.java) ?: return
        val info = NsdServiceInfo().apply {
            // Different names, so a viewer always knows which of the two it is opening.
            serviceName = "DexCast ${Build.MODEL ?: "Tablet"}" + if (isCameraShare) " camera" else ""
            serviceType = ShareDefaults.SERVICE_TYPE
            port = bound
            setAttribute("kind", if (isCameraShare) "camera" else "screen")
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { main.post {
                if (nsdListener === this && !ending) discoveryRetries = 0
            } }
            override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) { main.post {
                if (nsdListener === this && !ending) {
                    Log.w(TAG, "mDNS registration failed $e; retrying")
                    clearAdvertisement()
                    retryAdvertisement()
                }
            } }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) { Log.w(TAG, "mDNS unregistration failed $e") }
        }
        nsd = m
        nsdListener = l
        try { m.registerService(info, NsdManager.PROTOCOL_DNS_SD, l) }
        catch (e: Exception) {
            nsdListener = null
            Log.w(TAG, "mDNS registration could not start", e)
            retryAdvertisement()
        }
    }

    private fun fail(msg: String) = end(msg)

    private fun redrawStillScreen() {
        val enc = encoder ?: return
        if (camera != null) return
        try { worker.execute { enc.refreshIfStill() } } catch (_: java.util.concurrent.RejectedExecutionException) {}
    }

    /** The person is usually in another app when Android ends a share, so say so where they can see it. */
    private fun notifyEnded() {
        val nm = getSystemService(NotificationManager::class.java)
        val open = PendingIntent.getActivity(this, 8, Intent(this, ShareActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val note = Notification.Builder(this, CHANNEL).setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle("Android ended sharing")
            .setContentText("Tap to share your screen again")
            .setContentIntent(open).setAutoCancel(true).build()
        try { nm.notify(ENDED_ID, note) } catch (_: Exception) {}
    }

    override fun onDestroy() {
        ending = true
        main.removeCallbacks(refreshDiscovery)
        main.removeCallbacks(retryDiscovery)
        wifiCallback?.let { callback ->
            try { getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback) } catch (_: Exception) {}
        }
        wifiCallback = null
        main.removeCallbacks(healthTick)
        main.removeCallbacks(retryCamera)
        running = false
        forPeer = false
        main.removeCallbacks(autoStop)
        viewerName = null
        peerViewer = null
        main.removeCallbacks(overlayTick)
        if (camera != null) tilt.disable()
        overlay?.hide(); overlay = null
        if (isCameraShare) { if (cameraService === this) cameraService = null }
        else if (screenService === this) screenService = null
        other()?.syncOverlay()   // the camera's toolbar comes back when the screen share ends
        status = endReason ?: "Stopped"
        clearAdvertisement()
        try { displayListener?.let { getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(it) } } catch (_: Exception) {}
        recorder?.let { r -> recorder = null; recording = false; recordNote = r.finish()?.let { "Saved Movies/DexCast/$it" } ?: "" }
        audio?.stop(); audio = null
        mic?.stop(); mic = null; micLive = false
        if (!isCameraShare) InputService.onClipboard = null
        activeServer = null
        worker.shutdownNow()
        server?.stop(); server = null
        camera?.release(); camera = null; cameraSurface = null
        cameraOn = false; cameraFacing = ""; cameraLive = false
        try { wakeLock?.let { if (it.isHeld) it.release() } } catch (_: Exception) {}
        wakeLock = null
        encoder?.stop(); encoder = null
        try { projection?.stop() } catch (_: Exception) {}
        projection = null
        try { wifiLock?.release() } catch (_: Exception) {}
        try { stopForeground(STOP_FOREGROUND_REMOVE) } catch (_: Exception) {}
        super.onDestroy()
    }

    private fun notification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CHANNEL, "Screen sharing", NotificationManager.IMPORTANCE_LOW))
        val stop = PendingIntent.getService(this, 1, Intent(this, this.javaClass).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE)
        val screen = if (forPeer) PeerActivity::class.java else if (cameraOn) CameraActivity::class.java else ShareActivity::class.java
        val open = PendingIntent.getActivity(this, 2, Intent(this, screen), PendingIntent.FLAG_IMMUTABLE)
        if (cameraOn) {
            // v8: the camera indicator. Android 12+ also shows its own green camera dot.
            val flip = PendingIntent.getService(this, 5, Intent(this, this.javaClass).setAction(ACTION_FLIP_CAMERA), PendingIntent.FLAG_IMMUTABLE)
            val who = peerViewer ?: viewerName
            return Notification.Builder(this, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle(if (cameraLive) "● DexCast CAMERA ON — " + CameraPlan.label(cameraFacing.ifEmpty { CameraPlan.BACK }).lowercase()
                                 else "DexCast camera ready (off) — " + CameraPlan.label(cameraFacing.ifEmpty { CameraPlan.BACK }).lowercase())
                .setContentText((if (who != null) "Streaming to $who" else "Turns on when a viewer connects · tap to see the code") +
                                (if (micLive) (if (muted) " · mic muted" else " · ● MIC ON") else ""))
                .setContentIntent(open)
                .addAction(Notification.Action.Builder(null, StudioPresentation.STOP_CAMERA, stop).build())
                .addAction(Notification.Action.Builder(null, "Flip", flip).build())
                .apply {
                    if (micLive) {
                        val mute = PendingIntent.getService(this@ShareService, 6, Intent(this@ShareService, this@ShareService.javaClass).setAction(ACTION_MUTE), PendingIntent.FLAG_IMMUTABLE)
                        addAction(Notification.Action.Builder(null, if (muted) "Unmute mic" else "Mute mic", mute).build())
                    }
                }
                .setColor(android.graphics.Color.rgb(200, 50, 50))
                .setOngoing(true)
                .build()
        }
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle(StudioPresentation.castingNotice(peerViewer ?: viewerName.takeIf { server?.viewerConnected == true }))
            .setContentText(if (forPeer) "Press Stop casting to end" else "Tap to see the pairing code")
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, StudioPresentation.STOP_CASTING, stop).build())
            .addAction(Notification.Action.Builder(null, if (muted) "Unmute" else "Mute",
                PendingIntent.getService(this, 3, Intent(this, this.javaClass).setAction(ACTION_MUTE), PendingIntent.FLAG_IMMUTABLE)).build())
            // While anyone watches (the Mac viewer or a phone/tablet) the third slot is "Send clipboard"
            // (a focused window must read it on Android 10+); otherwise it is "Record".
            .addAction(if (StudioPresentation.shareThirdAction(peerViewer ?: viewerName.takeIf { server?.viewerConnected == true }) == StudioPresentation.SEND_CLIPBOARD)
                PeerExtras.sendClipboardAction(this) else Notification.Action.Builder(null, StudioPresentation.RECORD,
                PendingIntent.getService(this, 4, Intent(this, this.javaClass).setAction(ACTION_RECORD), PendingIntent.FLAG_IMMUTABLE)).build())
            .setOngoing(true)
            .build()
    }

    companion object {
        /** What each share is doing. Both may be running at once. */
        val screen = ShareState()
        val cam = ShareState()
        private var screenService: ShareService? = null
        private var cameraService: ShareService? = null
        const val EXTRA_RESULT_CODE = "resultCode"
        const val EXTRA_DATA = "data"
        /** v7.2: started from the Phone-and-tablet screen (stops by itself when the viewer leaves). */
        const val EXTRA_FOR_PEER = "forPeer"
        const val ACTION_STOP = "com.westkitty.dexcast.tablet.STOP_SHARE"
        const val ACTION_RECORD = "com.westkitty.dexcast.tablet.TOGGLE_RECORD"
        const val ACTION_MUTE = "com.westkitty.dexcast.tablet.TOGGLE_MUTE"
        /** The camera screen's microphone switch changed: re-check whether to open it. */
        const val ACTION_MIC = "com.westkitty.dexcast.tablet.MIC_CHANGED"
        const val ACTION_OVERLAY = "com.westkitty.dexcast.tablet.SYNC_OVERLAY"
        // v8 camera-as-webcam
        const val EXTRA_SOURCE = "source"
        const val SOURCE_CAMERA = "camera"
        const val EXTRA_FACING = "facing"
        const val ACTION_FLIP_CAMERA = "com.westkitty.dexcast.tablet.FLIP_CAMERA"
        const val ACTION_CAMERA = "com.westkitty.dexcast.tablet.SET_CAMERA"
        private const val CHANNEL = "share"
        private const val NOTIFICATION_ID = 7
        private const val CAMERA_NOTIFICATION_ID = 9
        private const val ENDED_ID = 8
        private const val TAG = "DexShare"
        /** Some Mac is paired. Pairing covers both shares. */
        @Volatile private var paired = false
        fun peerControlAllowed(c: Context): Boolean =
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("peerControl", false)
        fun setPeerControlAllowed(c: Context, on: Boolean) {
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("peerControl", on).apply()
            Thread { sendPeerControlStatus() }.start()
        }
        /** Tells an Android viewer whether its touches work (allowed here and the input service is on). */
        fun sendPeerControlStatus() {
            val ctx = InputService.instance
            val allowed = ctx != null && peerControlAllowed(ctx)
            screen.activeServer?.let { if (it.viewerIsPeer) it.sendControl(PeerControl.status(allowed)) }
            // The camera's viewer can never tap here.
            cam.activeServer?.let { if (it.viewerIsPeer) it.sendControl(PeerControl.status(false)) }
        }
        const val PREFS = "dexcast-share"
        fun savedPreset(c: Context): QualityPreset =
            QualityPreset.parse(c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString("quality", null)) ?: QualityPreset.BALANCED
        fun forget(context: android.content.Context) {
            TrustStore().forget(context)
            TrustStore.installed = null
            paired = false
        }
        fun isPaired(context: android.content.Context): Boolean {
            if (paired) return true
            val t = TrustStore().load(context)
            paired = t != null
            return paired
        }
    }
}
