package com.westkitty.dexcast.tablet

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import java.io.InputStream
import java.net.ServerSocket
import java.net.Socket
import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/** The ready endpoint authenticates an existing Mac; it can only post a notification.
 * It never starts MediaProjection or grants input permission. The user must tap and approve.
 */
object DirectReadyAuth {
    const val DOMAIN = "DexCast.DirectReady.v1:"
    fun proof(token: String, nonce: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(token.toByteArray(Charsets.US_ASCII), "HmacSHA256"))
        return mac.doFinal((DOMAIN + nonce).toByteArray(Charsets.US_ASCII))
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }
    fun valid(response: String, nonce: String, tokens: List<String>): Boolean =
        DeviceToken.isWellFormed(response) && DeviceToken.isWellFormed(nonce) &&
            tokens.any { MessageDigest.isEqual(response.toByteArray(Charsets.US_ASCII), proof(it, nonce).toByteArray(Charsets.US_ASCII)) }
    fun readLine(input: InputStream): String? {
        val bytes = ByteArray(65)
        for (i in bytes.indices) {
            val b = input.read()
            if (b < 0) return null
            if (b == 10) return if (i == 64) String(bytes, 0, i, Charsets.US_ASCII) else null
            bytes[i] = b.toByte()
        }
        return null
    }
}

class DirectReadyService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private val random = SecureRandom()
    private var listener: ServerSocket? = null
    @Volatile private var active: Socket? = null
    @Volatile private var ended = false
    private var nsd: NsdManager? = null
    private var registration: NsdManager.RegistrationListener? = null
    private var retries = 0
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastPrompt = -60_000L
    private val retry = Runnable { if (!ended) advertise() }
    private val refresh = Runnable {
        if (!ended) {
            clearAdvertisement()
            main.removeCallbacks(retry)
            main.postDelayed(retry, 800)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!enabled(this) || intent?.action == STOP) {
            setEnabled(this, false)
            stopSelf()
            return START_NOT_STICKY
        }
        val nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(READY_CHANNEL, "DexCast ready for Mac", NotificationManager.IMPORTANCE_LOW))
        nm.createNotificationChannel(NotificationChannel(REQUEST_CHANNEL, "DexCast screen-sharing requests", NotificationManager.IMPORTANCE_HIGH))
        val cancel = PendingIntent.getService(this, 31, Intent(this, DirectReadyService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        val note = Notification.Builder(this, READY_CHANNEL).setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle("DexCast ready for Mac").setContentText("No screen is captured by this service")
            .setContentIntent(openShare(false)).setOngoing(true)
            .addAction(Notification.Action.Builder(null, "Turn off", cancel).build()).build()
        try {
            if (Build.VERSION.SDK_INT >= 34) startForeground(READY_ID, note, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
            else startForeground(READY_ID, note)
        } catch (e: Exception) { Log.w(TAG, "Ready service not allowed", e); stopSelf(); return START_NOT_STICKY }
        if (listener == null) {
            try {
                val server = ServerSocket(0)
                listener = server
                advertise()
                watchNetwork()
                Thread({
                    while (!ended && !server.isClosed) {
                        try {
                            val socket = server.accept()
                            active = socket
                            socket.use { request(it) }
                        } catch (e: Exception) {
                            if (!ended) Log.d(TAG, "Ready request ended: ${e.javaClass.simpleName}")
                        } finally { active = null }
                    }
                }, "dexcast-direct-ready").apply { isDaemon = true; start() }
            } catch (e: Exception) { Log.w(TAG, "Could not open ready endpoint", e); stopSelf(); return START_NOT_STICKY }
        }
        return START_STICKY
    }

    private fun watchNetwork() {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            private val addresses = mutableMapOf<Network, Set<String>>()
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                val next = properties.linkAddresses.map { it.address.hostAddress.orEmpty() }.toSet()
                if (addresses.put(network, next) != next) changed()
            }
            override fun onLost(network: Network) { addresses.remove(network); changed() }
            private fun changed() { main.post {
                if (!ended) { main.removeCallbacks(refresh); main.postDelayed(refresh, 1_500) }
            } }
        }
        try {
            cm.registerNetworkCallback(NetworkRequest.Builder().addTransportType(NetworkCapabilities.TRANSPORT_WIFI).build(), cb)
            networkCallback = cb
        } catch (e: Exception) { Log.w(TAG, "Ready network watch unavailable", e) }
    }

    private fun clearAdvertisement() {
        val reg = registration
        registration = null
        if (reg != null) try { nsd?.unregisterService(reg) } catch (_: Exception) {}
    }

    private fun advertise() {
        if (ended || registration != null) return
        val port = listener?.localPort ?: return
        val manager = getSystemService(NsdManager::class.java) ?: return
        val info = NsdServiceInfo().apply {
            serviceName = "DexCast ${Build.MODEL ?: "Tablet"}"
            serviceType = "_dexready._tcp."
            this.port = port
        }
        val reg = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { main.post { if (registration === this) retries = 0 } }
            override fun onRegistrationFailed(i: NsdServiceInfo, error: Int) { main.post {
                if (registration === this) {
                    clearAdvertisement()
                    retryLater()
                }
            } }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, error: Int) {}
        }
        nsd = manager
        registration = reg
        try { manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, reg) }
        catch (_: Exception) { registration = null; retryLater() }
    }

    private fun retryLater() {
        if (ended) return
        val delay = (1_000L shl retries.coerceAtMost(4)).coerceAtMost(15_000L)
        retries = (retries + 1).coerceAtMost(4)
        main.removeCallbacks(retry)
        main.postDelayed(retry, delay)
    }

    private fun request(socket: Socket) {
        if (!isLanAddress(socket.inetAddress) || ended || !enabled(this)) return
        socket.soTimeout = 3_000
        val nonce = ByteArray(32).also(random::nextBytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }
        val out = socket.getOutputStream()
        out.write((nonce + "\n").toByteArray(Charsets.US_ASCII)); out.flush()
        val proof = DirectReadyAuth.readLine(socket.getInputStream()) ?: return
        if (!DirectReadyAuth.valid(proof, nonce, DeviceTrust.decode(TrustStore().load(this)))) return
        if (ended || !enabled(this)) return
        // A confirmed request does not imply capture permission. Rate-limit notifications even for paired Macs.
        val nm = getSystemService(NotificationManager::class.java)
        val canNotify = nm.areNotificationsEnabled() &&
            nm.getNotificationChannel(REQUEST_CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
        if (!canNotify || ShareService.screen.running) return
        main.post { if (!ended && enabled(this) && !ShareService.screen.running) showRequest() }
        out.write("OK\n".toByteArray(Charsets.US_ASCII)); out.flush()
    }

    private fun openShare(request: Boolean): PendingIntent = PendingIntent.getActivity(this, if (request) 32 else 33,
        Intent(this, ShareActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra(ShareActivity.EXTRA_DIRECT_REQUEST, request),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)

    private fun showRequest() {
        val now = SystemClock.elapsedRealtime()
        if (now - lastPrompt < 60_000L) return
        lastPrompt = now
        val nm = getSystemService(NotificationManager::class.java)
        val note = Notification.Builder(this, REQUEST_CHANNEL).setSmallIcon(android.R.drawable.ic_menu_view)
            .setContentTitle("Your Mac wants to view this ${DeviceWord.of(this)}")
            .setContentText("Tap to approve sharing your entire screen")
            .setContentIntent(openShare(true)).setAutoCancel(true).setTimeoutAfter(120_000L).build()
        try { nm.notify(REQUEST_ID, note) } catch (_: Exception) {}
    }

    override fun onDestroy() {
        ended = true
        main.removeCallbacks(retry)
        main.removeCallbacks(refresh)
        networkCallback?.let { cb ->
            try { getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(cb) } catch (_: Exception) {}
        }
        networkCallback = null
        try { active?.close() } catch (_: Exception) {}
        try { listener?.close() } catch (_: Exception) {}
        listener = null
        clearAdvertisement()
        getSystemService(NotificationManager::class.java)?.cancel(REQUEST_ID)
        super.onDestroy()
    }

    companion object {
        private const val TAG = "DexCastDirect"
        private const val PREFS = "dexcast_direct"
        private const val READY_CHANNEL = "dexcast-direct-ready"
        private const val REQUEST_CHANNEL = "dexcast-direct-request"
        private const val READY_ID = 31
        const val REQUEST_ID = 32
        private const val STOP = "com.westkitty.dexcast.DIRECT_STOP"
        fun enabled(c: Context) = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("ready", false)
        fun setEnabled(c: Context, on: Boolean) {
            c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("ready", on).apply()
            val i = Intent(c, DirectReadyService::class.java)
            if (on) c.startForegroundService(i) else c.stopService(i)
        }
    }
}
