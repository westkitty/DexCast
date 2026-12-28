package com.westkitty.dexcast.tablet

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.provider.Settings
import android.util.Log

/**
 * v7 "Always ready to receive": a small foreground service that answers cast-invites and keeps the
 * receiving session alive when the screen is closed. Runs while any of these is true:
 *  - the "Always ready" switch is on (also started at boot),
 *  - the Phone-and-tablet screen is open,
 *  - a receiving session is active (watching, connecting, or waiting for a code).
 * Type connectedDevice (device-to-device link on the local network); allowed to start from BOOT_COMPLETED.
 */
class PeerReceiverService : Service() {
    private var link: PeerLinkServer? = null
    private var nsd: PeerNsd? = null
    private val observer: () -> Unit = { onState() }
    private var lastState: PeerReceiver.State? = null
    private val handler = android.os.Handler(android.os.Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        PeerReceiver.init(this)
        startInForeground()
        val l = PeerLinkServer({ inv, addr -> PeerReceiver.onInvite(inv, addr.hostAddress ?: "") })
        note = try { l.start(); link = l; "" } catch (e: Exception) {
            Log.w(TAG, "invite port busy", e); "Can't receive: port ${PeerDefaults.INVITE_PORT} is busy."
        }
        nsd = PeerNsd(this, PeerReceiver.myId(), Build.MODEL ?: "Android", advertise = true, discover = false) {}.also { it.start(PeerDefaults.INVITE_PORT) }
        PeerReceiver.onIncoming = { popUp() }
        PeerReceiver.observe(observer)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP_SESSION -> PeerReceiver.stop()
            ACTION_TURN_OFF -> { setAlwaysReady(this, false) }
        }
        startInForeground()
        if (!wanted(this)) stopSelf()
        return START_STICKY
    }

    override fun onDestroy() {
        handler.removeCallbacks(graceCheck)
        PeerReceiver.unobserve(observer)
        if (PeerReceiver.onIncoming != null) PeerReceiver.onIncoming = null
        link?.stop(); link = null
        nsd?.stop(); nsd = null
        if (instance === this) instance = null
        super.onDestroy()
    }

    private fun startInForeground() {
        val n = readyNotification()
        try {
            if (Build.VERSION.SDK_INT >= 34) startForeground(NOTE_READY, n, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            else startForeground(NOTE_READY, n)
        } catch (e: Exception) {
            // Android refused a foreground start (e.g. started from the background): nothing to keep alive.
            Log.w(TAG, "startForeground refused", e); stopSelf()
        }
    }

    private val graceCheck = Runnable { onState() }

    fun onState() {
        handler.removeCallbacks(graceCheck)
        if (!PeerActivity.visible && PeerActivity.closedAt != 0L) handler.postDelayed(graceCheck, ReceiverPolicy.SCREEN_GRACE_MS + 1000)
        val s = PeerReceiver.state
        if (s != lastState) {
            lastState = s
            if (s == PeerReceiver.State.IDLE || s == PeerReceiver.State.VIEWING && PeerActivity.visible) cancelIncoming()
        }
        try { getSystemService(NotificationManager::class.java).notify(NOTE_READY, readyNotification()) } catch (_: Exception) {}
        if (!wanted(this)) stopSelf()
    }

    /** Bring the picture (or the code screen) up by itself. */
    private fun popUp() {
        if (PeerActivity.visible) return
        val intent = Intent(this, PeerActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
            .putExtra(PeerActivity.EXTRA_INCOMING, true)
        // "Display over other apps" lets an app open a screen from the background (Android 10-15 rule).
        if (Settings.canDrawOverlays(this)) {
            try { startActivity(intent); return } catch (e: Exception) { Log.w(TAG, "direct start refused", e) }
        }
        // Otherwise a full-screen notification: full screen when locked/off, a heads-up banner when in use.
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_INCOMING, "Incoming cast", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Shows the other device's screen when it casts to this one"
        })
        val pi = PendingIntent.getActivity(this, 11, intent, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        val who = PeerReceiver.source?.name ?: "Your other device"
        val b = Notification.Builder(this, CH_INCOMING)
            .setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle("$who is casting to you")
            .setContentText("Tap to watch")
            .setCategory(Notification.CATEGORY_CALL)
            .setContentIntent(pi)
            .setAutoCancel(true)
            .setTimeoutAfter(60_000)
        val canFull = Build.VERSION.SDK_INT < 34 || nm.canUseFullScreenIntent()
        if (canFull) b.setFullScreenIntent(pi, true)
        try { nm.notify(NOTE_INCOMING, b.build()) } catch (e: Exception) { Log.w(TAG, "notify", e) }
    }

    private fun cancelIncoming() { try { getSystemService(NotificationManager::class.java).cancel(NOTE_INCOMING) } catch (_: Exception) {} }

    private fun readyNotification(): Notification {
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_READY, "Ready to receive", NotificationManager.IMPORTANCE_MIN).apply {
            description = "Small reminder that DexCast can receive a cast"
            setShowBadge(false)
        })
        val open = PendingIntent.getActivity(this, 12, Intent(this, PeerActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP), PendingIntent.FLAG_IMMUTABLE)
        val s = PeerReceiver.state
        val b = Notification.Builder(this, CH_READY)
            .setSmallIcon(android.R.drawable.ic_menu_view)
            .setOngoing(true)
            .setContentIntent(open)
        val watch = when (s) {
            PeerReceiver.State.IDLE -> StudioPresentation.Watch.OFF
            PeerReceiver.State.NEED_CODE -> StudioPresentation.Watch.PAIRING
            PeerReceiver.State.CONNECTING -> StudioPresentation.Watch.CONNECTING
            PeerReceiver.State.VIEWING -> StudioPresentation.Watch.VIEWING
            PeerReceiver.State.LOST -> StudioPresentation.Watch.LOST
        }
        // Same words as the launcher's Current activity card.
        val (title, detail) = StudioPresentation.viewingNotice(watch, PeerReceiver.source?.name)
        b.setContentTitle(title).setContentText(detail)
        val stop = Notification.Action.Builder(null, StudioPresentation.STOP_VIEWING, service(ACTION_STOP_SESSION, 13)).build()
        when (s) {
            PeerReceiver.State.VIEWING -> b.addAction(stop)
                .addAction(PeerExtras.sendClipboardAction(this))   // v7 B extras over the same peer link
            PeerReceiver.State.CONNECTING, PeerReceiver.State.LOST -> b.addAction(stop)
            PeerReceiver.State.NEED_CODE -> {}
            PeerReceiver.State.IDLE ->
                if (alwaysReady(this)) b.addAction(Notification.Action.Builder(null, "Turn off", service(ACTION_TURN_OFF, 14)).build())
        }
        return b.build()
    }

    private fun service(action: String, code: Int) =
        PendingIntent.getService(this, code, Intent(this, PeerReceiverService::class.java).setAction(action), PendingIntent.FLAG_IMMUTABLE)

    companion object {
        private const val TAG = "DexPeerRx"
        const val ACTION_STOP_SESSION = "com.westkitty.dexcast.tablet.PEER_STOP"
        const val ACTION_TURN_OFF = "com.westkitty.dexcast.tablet.PEER_TURN_OFF"
        private const val CH_READY = "peer-ready"
        private const val CH_INCOMING = "peer-incoming"
        private const val NOTE_READY = 21
        private const val NOTE_INCOMING = 22
        @Volatile var instance: PeerReceiverService? = null
        @Volatile var note = ""

        fun alwaysReady(c: Context) = c.getSharedPreferences(PeerActivity.PREFS, Context.MODE_PRIVATE).getBoolean("alwaysReady", false)
        fun setAlwaysReady(c: Context, on: Boolean) {
            c.getSharedPreferences(PeerActivity.PREFS, Context.MODE_PRIVATE).edit().putBoolean("alwaysReady", on).apply()
            refresh(c)
        }
        fun wanted(c: Context) = ReceiverPolicy.shouldRun(alwaysReady(c), PeerActivity.visible, PeerReceiver.active,
            if (PeerActivity.closedAt == 0L) Long.MAX_VALUE else android.os.SystemClock.elapsedRealtime() - PeerActivity.closedAt)

        /** Start or stop the service to match [wanted]. Safe to call from the screen at any time. */
        fun refresh(c: Context) {
            val want = wanted(c)
            val svc = instance
            if (want && svc == null) {
                try { c.startForegroundService(Intent(c, PeerReceiverService::class.java)) } catch (e: Exception) { Log.w(TAG, "start refused", e) }
            } else if (!want && svc != null) svc.stopSelf()
            else svc?.onState()
        }
    }
}

/** Pure rule for when the receiver service runs (unit-tested). */
object ReceiverPolicy {
    /** v7.2: keep answering invites a while after the screen closes (screen timeout while setting up the other device). */
    const val SCREEN_GRACE_MS = 180_000L
    fun shouldRun(alwaysReady: Boolean, screenOpen: Boolean, sessionActive: Boolean, msSinceScreenClosed: Long = Long.MAX_VALUE) =
        alwaysReady || screenOpen || sessionActive || msSinceScreenClosed in 0 until SCREEN_GRACE_MS
}

/** Starts the receiver after a reboot or an app update when "Always ready" is on. */
class PeerBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val a = intent.action
        if (a != Intent.ACTION_BOOT_COMPLETED && a != Intent.ACTION_MY_PACKAGE_REPLACED) return
        if (DirectReadyService.enabled(context)) {
            try { context.startForegroundService(Intent(context, DirectReadyService::class.java)) }
            catch (e: Exception) { Log.w("DexCastDirect", "boot start refused", e) }
        }
        if (!PeerReceiverService.alwaysReady(context)) return
        try { context.startForegroundService(Intent(context, PeerReceiverService::class.java)) }
        catch (e: Exception) { Log.w("DexPeerRx", "boot start refused", e) }
    }
}
