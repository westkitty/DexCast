package com.westkitty.dexcast.tablet

import android.app.Activity
import android.app.Notification
import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Icon
import android.os.Bundle
import android.provider.Settings
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.Log
import android.widget.Toast
import java.io.ByteArrayOutputStream

/**
 * v7 item 3 (phone side): forwards notifications to the paired tablet while they're connected.
 * Opt-in twice: Android's "Notification access" switch, and DexCast's own "Send notifications" setting.
 * Nothing is stored or sent anywhere else; muted apps stay on the phone.
 */
class NotifForwarder : NotificationListenerService() {
    private val forwarded = HashSet<String>()

    override fun onListenerConnected() { instance = this }
    override fun onListenerDisconnected() { if (instance === this) instance = null }
    override fun onDestroy() { if (instance === this) instance = null; super.onDestroy() }

    override fun onNotificationPosted(sbn: StatusBarNotification) {
        val n = build(sbn) ?: return
        synchronized(forwarded) { forwarded += sbn.key }
        PeerExtras.post(n.encode())
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        val was = synchronized(forwarded) { forwarded.remove(sbn.key) }
        if (was && PeerBus.has(ProtoB.NOTIFY)) PeerExtras.post(NotifControl.remove(sbn.key))
    }

    /** The tablet just connected: send what's in the shade now (newest 20). Called on the io thread. */
    fun sendSnapshot() {
        val list = try { activeNotifications?.toList() ?: emptyList() } catch (_: Exception) { emptyList() }
        list.sortedByDescending { it.postTime }.take(20).reversed().forEach { sbn ->
            build(sbn)?.let { synchronized(forwarded) { forwarded += sbn.key }; PeerBus.send(it.encode()) }
        }
    }

    private fun build(sbn: StatusBarNotification): PhoneNotification? {
        val n = sbn.notification ?: return null
        val x = n.extras ?: Bundle()
        val title = x.getCharSequence(Notification.EXTRA_TITLE)?.toString()
        val text = (x.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: x.getCharSequence(Notification.EXTRA_TEXT))?.toString()
        val appName = appLabel(sbn.packageName)
        if (seen(this).record(sbn.packageName, appName)) saveSeen(this)
        val ongoing = (n.flags and Notification.FLAG_ONGOING_EVENT) != 0 || (n.flags and Notification.FLAG_FOREGROUND_SERVICE) != 0
        val summary = (n.flags and Notification.FLAG_GROUP_SUMMARY) != 0
        if (!NotifFilter.shouldForward(isOn(this) && PeerBus.has(ProtoB.NOTIFY), sbn.packageName, packageName, ongoing, summary, title, text, muted(this))) return null
        return PhoneNotification.of(sbn.key, sbn.packageName, appName, title, text, iconBase64(n), replyAction(n) != null, sbn.postTime)
    }

    private fun appLabel(pkg: String): String = try {
        packageManager.getApplicationLabel(packageManager.getApplicationInfo(pkg, 0)).toString()
    } catch (_: Exception) { pkg }

    /** Large icon (photo/avatar) or the app's small icon, 96 px PNG, or null if too big. */
    private fun iconBase64(n: Notification): String? = try {
        val icon: Icon? = n.getLargeIcon() ?: n.smallIcon
        val d = icon?.loadDrawable(this)
        if (d == null) null else {
            val size = 96
            val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
            d.setBounds(0, 0, size, size); d.draw(Canvas(bmp))
            val out = ByteArrayOutputStream()
            bmp.compress(Bitmap.CompressFormat.PNG, 100, out)
            Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP).takeIf { PhoneNotification.isValidIcon(it) }
        }
    } catch (_: Exception) { null }

    private fun replyAction(n: Notification): Notification.Action? =
        n.actions?.firstOrNull { a -> a.remoteInputs?.any { it.allowFreeFormInput } == true }

    /** Reply typed on the tablet: fill the app's own reply box (RemoteInput). */
    fun reply(key: String, text: String) {
        val sbn = try { activeNotifications?.firstOrNull { it.key == key } } catch (_: Exception) { null } ?: return
        val a = replyAction(sbn.notification) ?: return
        try {
            val inputs = a.remoteInputs.filter { it.allowFreeFormInput }.toTypedArray()
            val results = Bundle().apply { inputs.forEach { putCharSequence(it.resultKey, text) } }
            val fill = Intent().addFlags(Intent.FLAG_RECEIVER_FOREGROUND)
            RemoteInput.addResultsToIntent(inputs, fill, results)
            a.actionIntent.send(this, 0, fill)
        } catch (e: Exception) { Log.w("DexNotif", "reply failed", e) }
    }

    /** Swiped away on the tablet. */
    fun dismiss(key: String) { try { cancelNotification(key) } catch (_: Exception) {} }

    companion object {
        @Volatile var instance: NotifForwarder? = null
        private var seenCache: SeenApps? = null
        private var mutedCache: MuteList? = null

        private fun prefs(c: Context) = c.getSharedPreferences(PeerExtras.PREFS, Context.MODE_PRIVATE)
        fun isOn(c: Context) = prefs(c).getBoolean("notifyOn", false)
        fun setOn(c: Context, on: Boolean) = prefs(c).edit().putBoolean("notifyOn", on).apply()

        /** Android's "Notification access" switch for DexCast. */
        fun hasAccess(c: Context): Boolean {
            val flat = Settings.Secure.getString(c.contentResolver, "enabled_notification_listeners") ?: return false
            val me = ComponentName(c, NotifForwarder::class.java)
            return flat.split(':').any { ComponentName.unflattenFromString(it) == me }
        }

        fun openAccessSettings(a: Activity) {
            val detail = Intent("android.settings.NOTIFICATION_LISTENER_DETAIL_SETTINGS")
                .putExtra("android.provider.extra.NOTIFICATION_LISTENER_COMPONENT_NAME", ComponentName(a, NotifForwarder::class.java).flattenToString())
            try { a.startActivity(detail) } catch (_: Exception) {
                try { a.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) } catch (_: Exception) {}
            }
        }

        @Synchronized fun muted(c: Context): MuteList = mutedCache ?: MuteList(prefs(c).getString("muted", null)).also { mutedCache = it }
        @Synchronized fun setMuted(c: Context, pkg: String, on: Boolean) { muted(c).set(pkg, on); prefs(c).edit().putString("muted", muted(c).serialize()).apply() }
        @Synchronized fun seen(c: Context): SeenApps = seenCache ?: SeenApps(prefs(c).getString("seen", null)).also { seenCache = it }
        @Synchronized fun saveSeen(c: Context) { prefs(c).edit().putString("seen", seen(c).serialize()).apply() }
    }
}

/** The tablet's Reply box and swipe-away on a phone notification. */
class NotifActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        PeerExtras.install(context)
        val key = intent.getStringExtra(PeerExtras.EXTRA_KEY) ?: return
        when (intent.action) {
            PeerExtras.ACTION_REPLY -> {
                val text = RemoteInput.getResultsFromIntent(intent)?.getCharSequence(PeerExtras.REPLY_KEY)?.toString()?.trim()
                if (!text.isNullOrEmpty()) PeerExtras.replyFromHere(key, text)
            }
            PeerExtras.ACTION_DISMISSED -> PeerExtras.dismissedHere(key)
        }
    }
}

/** A see-through window that reads the clipboard once it has focus (Android 10+ rule), sends it, and closes. */
class SendClipboardActivity : Activity() {
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus || isFinishing) return
        Toast.makeText(this, PeerExtras.sendClipboardNow(this), Toast.LENGTH_SHORT).show()
        finish()
    }
}

/**
 * Share sheet → "DexCast: Send to phone/tablet" (files, photos or text), and the viewer's "Send file" button
 * (opened with ACTION_PICK_FILE: shows the file picker, then sends).
 */
class SendToPeerActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerExtras.install(this)
        if (intent?.action == ACTION_PICK_FILE) {
            val pick = Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                .putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            @Suppress("DEPRECATION") startActivityForResult(pick, REQ_PICK)
            return
        }
        val uris = mutableListOf<android.net.Uri>()
        @Suppress("DEPRECATION")
        when (intent?.action) {
            Intent.ACTION_SEND -> intent.getParcelableExtra<android.net.Uri>(Intent.EXTRA_STREAM)?.let { uris += it }
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<android.net.Uri>(Intent.EXTRA_STREAM)?.let { uris += it }
        }
        val text = intent?.getStringExtra(Intent.EXTRA_TEXT)
        val msg = if (uris.isEmpty() && text != null) PeerExtras.sendText(text) else PeerExtras.sendUris(this, uris)
        Toast.makeText(this, msg, Toast.LENGTH_LONG).show()
        finish()
    }

    @Deprecated("Activity result API is not used in this dependency-free app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION") super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_PICK && resultCode == RESULT_OK && data != null) {
            val uris = data.clipData?.let { c -> (0 until c.itemCount).map { c.getItemAt(it).uri } } ?: listOfNotNull(data.data)
            uris.forEach { u -> try { contentResolver.takePersistableUriPermission(u, Intent.FLAG_GRANT_READ_URI_PERMISSION) } catch (_: Exception) {} }
            Toast.makeText(this, PeerExtras.sendUris(this, uris), Toast.LENGTH_LONG).show()
        }
        finish()
    }

    companion object {
        const val ACTION_PICK_FILE = "com.westkitty.dexcast.tablet.PICK_AND_SEND"
        private const val REQ_PICK = 81
    }
}
