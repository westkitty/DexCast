package com.westkitty.dexcast.tablet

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
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import android.view.WindowManager

/** Foreground service that owns the screen capture, encoder and share server. */
class ShareService : Service() {
    private var projection: MediaProjection? = null
    private var encoder: ScreenEncoder? = null
    private var server: ShareServer? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var nsd: NsdManager? = null
    private var nsdListener: NsdManager.RegistrationListener? = null
    private val main = Handler(Looper.getMainLooper())
    private var audio: AudioCapture? = null
    private var displayListener: DisplayManager.DisplayListener? = null
    private val worker = java.util.concurrent.Executors.newSingleThreadExecutor()
    @Volatile private var tuner: AutoTuner? = null
    @Volatile private var recorder: ClipRecorder? = null
    private var overlay: QuickOverlay? = null
    private val overlayTick = object : Runnable {
        override fun run() { overlay?.refresh(); if (overlay != null) main.postDelayed(this, 1000) }
    }

    /** v7.2: ends a phone/tablet cast that nobody is watching any more (see CastLifecycle). */
    private val autoStop = Runnable { status = "Stopped: nobody was watching"; stopSelf() }

    private fun applyCast(a: CastLifecycle.Action) = main.post {
        when (a) {
            CastLifecycle.Action.None -> {}
            CastLifecycle.Action.CancelPendingStop -> main.removeCallbacks(autoStop)
            is CastLifecycle.Action.StopAfter -> { main.removeCallbacks(autoStop); main.postDelayed(autoStop, a.ms) }
            CastLifecycle.Action.StopNow -> { main.removeCallbacks(autoStop); status = "Stopped by the other device"; stopSelf() }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_RECORD) { if (recorder == null) startRecording() else stopRecording(); return START_NOT_STICKY }
        if (intent?.action == ACTION_STOP) { stopSelf(); return START_NOT_STICKY }
        if (intent?.action == ACTION_MUTE) { muted = !muted; overlay?.refresh(); updateNotification(); return START_NOT_STICKY }
        if (intent?.action == ACTION_OVERLAY) { syncOverlay(); return START_NOT_STICKY }
        if (projection != null) return START_NOT_STICKY
        val resultCode = intent?.getIntExtra(EXTRA_RESULT_CODE, 0) ?: 0
        forPeer = intent?.getBooleanExtra(EXTRA_FOR_PEER, false) == true
        @Suppress("DEPRECATION")
        val data: Intent? = intent?.getParcelableExtra(EXTRA_DATA)
        if (Build.VERSION.SDK_INT >= 29)
            startForeground(NOTIFICATION_ID, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)
        else startForeground(NOTIFICATION_ID, notification())
        if (data == null) { fail("No screen-capture permission"); return START_NOT_STICKY }
        try {
            begin(resultCode, data)
            applyCast(CastLifecycle.onStarted(forPeer))
        } catch (e: Exception) {
            Log.e(TAG, "share failed", e)
            fail("Couldn't start sharing: ${e.message}")
        }
        return START_NOT_STICKY
    }

    private fun begin(resultCode: Int, data: Intent) {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        val p = mpm.getMediaProjection(resultCode, data) ?: error("screen capture was not allowed")
        projection = p
        p.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                main.post {
                    status = "Screen capture ended. Android requires a new permission each time this happens — tap Start sharing again."
                    stopSelf()
                }
            }
        }, main)

        val bounds = getSystemService(WindowManager::class.java).screenBounds()
        val gate = PairingGate()
        pairCode = gate.code
        val store = TrustStore()
        val trust = DeviceTrust(store.load(this))
        val peerStore = TrustStore(TrustStore.PEER_PREFS)
        val peerTrust = DeviceTrust(peerStore.load(this))
        paired = trust.token != null
        lateinit var srv: ShareServer
        val enc = ScreenEncoder(bounds.width(), bounds.height(), resources.displayMetrics.densityDpi) { d, k, ps, cap, encUs ->
            srv.sendFrame(d, k, ps, cap, encUs)
            recorder?.video(d, k, cap)
        }
        enc.reconfigure(bounds.width(), bounds.height(), savedPreset(this))   // no display yet: just records the preset
        enc.prepare()
        if (getSharedPreferences(PREFS, MODE_PRIVATE).getBoolean("autoQuality", true)) tuner = AutoTuner()
        val incoming = DownloadsIncoming(this)
        srv = ShareServer(gate, object : ShareServer.Listener {
            override fun onInput(e: InputEvent) {
                // v6: a phone/tablet viewer may only control this device after the owner turned that on here.
                if (srv.viewerIsPeer && !peerControlAllowed(this@ShareService)) return
                InputService.instance?.handle(e)
            }
            override fun onKeyframeRequested() { enc.requestKeyframe() }
            override fun onViewerChanged(name: String?) {
                viewerName = name
                // Stay sharing after a drop so the Mac can press View Tablet again without a new capture prompt.
                status = if (name == null) "Waiting for the Mac (still sharing)" else "Sharing to $name"
                peerViewer = if (name != null && srv.viewerIsPeer) name else null
                if (peerViewer != null) sendPeerControlStatus()
                applyCast(CastLifecycle.onViewerChanged(forPeer, name, srv.viewerIsPeer))
                updateNotification()
                enc.requestKeyframe()
            }
            override fun onPairingRejected() { status = "Someone tried a wrong pairing code" }
            override fun onTrusted(token: String, issuedNew: Boolean) {
                store.save(this@ShareService, token)
                paired = true
            }
            override fun onForgotten() {
                store.forget(this@ShareService)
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
                worker.execute { applyLevel(enc, srv, level) }
            }
            // ---- v5 (protocol 1.4)
            override fun onAutoQuality(on: Boolean) { setAutoQuality(on) }
            override fun onAudioWanted(on: Boolean) { main.post { setAudio(on) } }
            override fun incomingFiles(): ShareServer.IncomingFiles = incoming
            override fun onFileReceived(name: String, savedAs: String) { lastFile = "Received $savedAs" }
            override fun onFileFailed(name: String, reason: String) { lastFile = "Couldn't receive $name: $reason" }
            override fun onPeerTrusted(token: String, issuedNew: Boolean) { peerStore.save(this@ShareService, token) }
            override fun onPeerForgotten() { peerStore.forget(this@ShareService) }
            override fun onCastStop() { applyCast(CastLifecycle.onCastStop(true)) }
            override fun onFileSent(name: String, ok: Boolean, reason: String?) {
                val to = peerViewer ?: "the Mac"   // v7: files also go to a phone/tablet viewer
                lastFile = if (ok) "Sent to $to's Downloads/DexCast" else "$to refused the file: ${reason ?: "error"}"
            }
        }, trust, peerTrust = peerTrust)
        InputService.onClipboard = { t -> srv.sendControl(Control13.clipboard(t)) }
        srv.codec = enc.codecName; srv.fps = enc.fps
        srv.width = enc.width; srv.height = enc.height
        srv.screenName = Build.MODEL ?: "Galaxy Tab"
        srv.start()
        enc.start(p)
        encoder = enc; server = srv
        activeServer = srv
        running = true
        watchRotation(enc, srv)
        status = "Waiting for the Mac"
        detail = "${enc.codecName.uppercase()} ${enc.width}×${enc.height} @ ${enc.fps} fps"

        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        val wifiMode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wifiLock = wm.createWifiLock(wifiMode, "dexcast-share").apply { acquire() }
        advertise()
        syncOverlay()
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

    /** Shows the floating toolbar when sharing and "Display over other apps" is allowed; hides it otherwise. */
    private fun syncOverlay() {
        val want = running && getSharedPreferences(PREFS, MODE_PRIVATE).getBoolean("overlay", true)
        if (!want) { overlay?.hide(); overlay = null; return }
        if (overlay?.showing == true) return
        val o = QuickOverlay(this, object : QuickOverlay.Actions {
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
        try { getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification()) } catch (_: Exception) {}
    }

    private fun ScreenEncoder.screenSizeNow(): Pair<Int, Int> {
        val b = getSystemService(WindowManager::class.java).screenBounds()
        return b.width() to b.height()
    }

    /** Rotation or quality change: new encoder size, tell the viewer, force a keyframe. */
    private fun rebuild(enc: ScreenEncoder, srv: ShareServer, size: Pair<Int, Int>, p: QualityPreset) {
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

    private fun setAudio(on: Boolean) {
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

    private fun advertise() {
        val m = getSystemService(NsdManager::class.java) ?: return
        val info = NsdServiceInfo().apply {
            serviceName = "DexCast ${Build.MODEL ?: "Tablet"}"
            serviceType = ShareDefaults.SERVICE_TYPE
            port = ShareDefaults.CONTROL_PORT
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) {}
            override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) { Log.w(TAG, "mDNS registration failed $e") }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
        }
        try { m.registerService(info, NsdManager.PROTOCOL_DNS_SD, l); nsd = m; nsdListener = l } catch (_: Exception) {}
    }

    private fun fail(msg: String) {
        status = msg
        stopSelf()
    }

    override fun onDestroy() {
        running = false
        forPeer = false
        main.removeCallbacks(autoStop)
        viewerName = null
        peerViewer = null
        main.removeCallbacks(overlayTick)
        overlay?.hide(); overlay = null
        if (!status.startsWith("Couldn't") && !status.startsWith("No screen")) status = "Stopped"
        try { nsdListener?.let { nsd?.unregisterService(it) } } catch (_: Exception) {}
        try { displayListener?.let { getSystemService(DisplayManager::class.java)?.unregisterDisplayListener(it) } } catch (_: Exception) {}
        recorder?.let { r -> recorder = null; recording = false; recordNote = r.finish()?.let { "Saved Movies/DexCast/$it" } ?: "" }
        audio?.stop(); audio = null
        InputService.onClipboard = null
        activeServer = null
        worker.shutdownNow()
        server?.stop(); server = null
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
        val stop = PendingIntent.getService(this, 1, Intent(this, ShareService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE)
        val screen = if (forPeer) PeerActivity::class.java else ShareActivity::class.java
        val open = PendingIntent.getActivity(this, 2, Intent(this, screen), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(android.R.drawable.ic_menu_share)
            .setContentTitle(if (peerViewer != null) "DexCast: showing this screen on $peerViewer" else "DexCast is sharing this screen")
            .setContentText(if (forPeer) "Press Stop to end casting" else "Tap to see the pairing code")
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
            .addAction(Notification.Action.Builder(null, if (muted) "Unmute" else "Mute",
                PendingIntent.getService(this, 3, Intent(this, ShareService::class.java).setAction(ACTION_MUTE), PendingIntent.FLAG_IMMUTABLE)).build())
            // v7: while a phone/tablet watches, the third slot is "Send clipboard" (a focused window must read it on Android 10+).
            .addAction(if (peerViewer != null) PeerExtras.sendClipboardAction(this) else Notification.Action.Builder(null, "Record",
                PendingIntent.getService(this, 4, Intent(this, ShareService::class.java).setAction(ACTION_RECORD), PendingIntent.FLAG_IMMUTABLE)).build())
            .setOngoing(true)
            .build()
    }

    companion object {
        const val EXTRA_RESULT_CODE = "resultCode"
        const val EXTRA_DATA = "data"
        /** v7.2: started from the Phone-and-tablet screen (stops by itself when the viewer leaves). */
        const val EXTRA_FOR_PEER = "forPeer"
        @Volatile var forPeer = false
        const val ACTION_STOP = "com.westkitty.dexcast.tablet.STOP_SHARE"
        const val ACTION_RECORD = "com.westkitty.dexcast.tablet.TOGGLE_RECORD"
        const val ACTION_MUTE = "com.westkitty.dexcast.tablet.TOGGLE_MUTE"
        const val ACTION_OVERLAY = "com.westkitty.dexcast.tablet.SYNC_OVERLAY"
        private const val CHANNEL = "share"
        private const val NOTIFICATION_ID = 7
        private const val TAG = "DexShare"
        @Volatile var running = false
        @Volatile var pairCode = ""
        @Volatile var status = "Stopped"
        @Volatile var detail = ""
        @Volatile var viewerName: String? = null
        @Volatile var paired = false
        // v4
        @Volatile var activeServer: ShareServer? = null
        @Volatile var viewerStats = ""
        @Volatile var lastFile = ""
        @Volatile var audioNote = ""
        // v5
        @Volatile var autoNote = ""
        @Volatile var recording = false
        @Volatile var recordNote = ""
        /** Tablet sound to the Mac paused from the toolbar/notification (capture keeps running). */
        @Volatile var muted = false
        @Volatile var overlayNote = ""
        // v6 (Phone and tablet)
        /** Name of the Android device watching right now, or null (the Mac, or nobody). */
        @Volatile var peerViewer: String? = null
        fun peerControlAllowed(c: Context): Boolean =
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("peerControl", false)
        fun setPeerControlAllowed(c: Context, on: Boolean) {
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("peerControl", on).apply()
            Thread { sendPeerControlStatus() }.start()
        }
        /** Tells an Android viewer whether its touches work (allowed here and the input service is on). */
        fun sendPeerControlStatus() {
            val srv = activeServer ?: return
            if (!srv.viewerIsPeer) return
            val ctx = InputService.instance
            val allowed = ctx != null && peerControlAllowed(ctx)
            srv.sendControl(PeerControl.status(allowed))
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
