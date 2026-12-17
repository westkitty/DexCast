package com.westkitty.dexcast.tablet

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.util.Base64
import android.util.Log
import android.view.DragEvent
import android.view.View
import android.widget.Toast
import org.json.JSONObject
import java.util.concurrent.Executors

/** v7: installs the B features (PeerExtras) once per process. */
class DexApp : Application() {
    override fun onCreate() { super.onCreate(); PeerExtras.install(this) }
}

/**
 * DexCast v7 B, the Android side of items 3 and 4:
 *  - shows the phone's notifications on the tablet (with Reply and swipe-to-dismiss sent back),
 *  - clipboard sync (only when DexCast is in front or the user taps "Send clipboard": Android 10+ blocks background reads),
 *  - files to and from Downloads/DexCast.
 * Rides on whatever phone<->tablet link is open (PeerBus): the share server when this device casts,
 * the viewer connection when it watches.
 */
object PeerExtras : PeerBus.Handler {
    private const val TAG = "DexExtras"
    const val CHANNEL = "phone-notifications"
    const val PREFS = "dexcast-extras"
    const val ACTION_REPLY = "com.westkitty.dexcast.tablet.NOTIF_REPLY"
    const val ACTION_DISMISSED = "com.westkitty.dexcast.tablet.NOTIF_DISMISSED"
    const val EXTRA_KEY = "key"
    const val REPLY_KEY = "dexcast_reply"

    private lateinit var app: Context
    private val main = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor()
    private val inbox = NotifInbox()
    val clip = ClipSync()
    @Volatile var lastNote = ""; private set
    private var fileInbox: FileInbox? = null

    fun install(c: Context) {
        if (::app.isInitialized) return
        app = c.applicationContext
        PeerBus.handler = this
        try {
            app.getSystemService(NotificationManager::class.java)?.createNotificationChannel(
                NotificationChannel(CHANNEL, "Phone notifications", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "Notifications from your other device, shown here while they're connected"
                })
        } catch (e: Exception) { Log.w(TAG, "channel", e) }
    }

    val connectedTo: String? get() = PeerBus.link?.peerName

    /** Network on the io thread (the share server writes synchronously). */
    fun post(o: JSONObject) { io.execute { PeerBus.send(o) } }

    private fun toast(msg: String) { lastNote = msg; main.post { Toast.makeText(app, msg, Toast.LENGTH_SHORT).show() } }

    // ------------------------------------------------------------------ PeerBus.Handler

    override fun onAttached(link: PeerLink) {
        fileInbox?.abortAll()
        fileInbox = FileInbox({ DownloadsIncoming(app) }, { r -> io.execute { link.send(r) } }, object : FileInbox.Events {
            override fun received(name: String, savedAs: String) { toast("Saved $savedAs") }
            override fun failed(name: String, reason: String) { toast("Couldn't receive $name: $reason") }
            override fun result(id: String, ok: Boolean, reason: String?) = fileResult(ok, reason)
        })
        // The phone sends what's already in its shade, so the tablet starts complete.
        NotifForwarder.instance?.let { f -> io.execute { f.sendSnapshot() } }
    }

    override fun onDetached(link: PeerLink) {
        fileInbox?.abortAll(); fileInbox = null
        val nm = app.getSystemService(NotificationManager::class.java)
        inbox.clear().forEach { nm?.cancel(it) }
    }

    override fun onMessage(o: JSONObject, link: PeerLink): Boolean {
        when (o.optString("type")) {
            "clipboard" -> { clip.incoming(o.optString("text"))?.let { writeClipboard(it, link.peerName) }; return true }
            "file-begin", "file-chunk", "file-end" -> return fileInbox?.handle(o) ?: false
            "file-result" -> { fileResult(o.optBoolean("ok"), o.optString("reason").ifEmpty { null }); return false }
        }
        when (val e = NotifControl.parse(o) ?: return o.optString("type") in ProtoB.NOTIF_TYPES) {
            is NotifControl.Event.Post -> main.post { show(e.n, link.peerName) }
            is NotifControl.Event.Remove -> main.post { inbox.remove(e.key)?.let { app.getSystemService(NotificationManager::class.java)?.cancel(it) } }
            is NotifControl.Event.Reply -> NotifForwarder.instance?.reply(e.key, e.text)
            is NotifControl.Event.Dismiss -> NotifForwarder.instance?.dismiss(e.key)
        }
        return true
    }

    private fun fileResult(ok: Boolean, reason: String?) {
        toast(if (ok) "Sent. It's in Downloads/DexCast on ${connectedTo ?: "the other device"}." else "The file didn't arrive: ${reason ?: "error"}")
    }

    // ------------------------------------------------------------------ notifications (tablet side)

    private fun show(n: PhoneNotification, from: String) {
        val nm = app.getSystemService(NotificationManager::class.java) ?: return
        val (id, dropped) = inbox.put(n)
        dropped.forEach { nm.cancel(it) }
        nm.notify(id, build(n, from, id, null))
    }

    private fun build(n: PhoneNotification, from: String, id: Int, sentReply: String?): Notification {
        val b = Notification.Builder(app, CHANNEL)
            .setSmallIcon(android.R.drawable.stat_notify_chat)
            .setContentTitle(n.title.ifEmpty { n.app })
            .setContentText(n.text)
            .setStyle(Notification.BigTextStyle().bigText(n.text))
            .setSubText("${n.app} · on $from")
            .setAutoCancel(true)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setDeleteIntent(PendingIntent.getBroadcast(app, id * 2, Intent(app, NotifActionReceiver::class.java)
                .setAction(ACTION_DISMISSED).putExtra(EXTRA_KEY, n.key), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        if (n.whenMs > 0) b.setWhen(n.whenMs).setShowWhen(true)
        n.icon?.let { s ->
            try { val bytes = Base64.decode(s, Base64.DEFAULT); BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.let(b::setLargeIcon) } catch (_: Exception) {}
        }
        if (n.canReply) {
            val ri = RemoteInput.Builder(REPLY_KEY).setLabel("Reply on $from").build()
            // Mutable: Android fills in the typed reply.
            val pi = PendingIntent.getBroadcast(app, id * 2 + 1, Intent(app, NotifActionReceiver::class.java)
                .setAction(ACTION_REPLY).putExtra(EXTRA_KEY, n.key), PendingIntent.FLAG_MUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
            b.addAction(Notification.Action.Builder(null, "Reply", pi).addRemoteInput(ri).build())
        }
        if (sentReply != null) b.setRemoteInputHistory(arrayOf(sentReply))
        return b.build()
    }

    /** From the tablet's Reply box. */
    fun replyFromHere(key: String, text: String) {
        post(NotifControl.reply(key, text))
        val n = inbox.get(key) ?: return
        val id = inbox.idOf(key) ?: return
        // Re-post so Android stops the reply spinner and shows what was sent.
        main.post { app.getSystemService(NotificationManager::class.java)?.notify(id, build(n, connectedTo ?: "phone", id, text)) }
    }

    /** The tablet's copy was swiped away: clear it on the phone too. */
    fun dismissedHere(key: String) { inbox.remove(key); post(NotifControl.dismiss(key)) }

    // ------------------------------------------------------------------ clipboard

    private fun writeClipboard(text: String, from: String) = main.post {
        InputService.pendingPaste = text
        try { app.getSystemService(ClipboardManager::class.java)?.setPrimaryClip(ClipData.newPlainText("From $from", text)) }
        catch (e: Exception) { Log.w(TAG, "clipboard write", e) }
    }

    /** Reads this device's clipboard. Only works while a DexCast window has focus (Android 10+). */
    private fun readClipboard(c: Context): String? = try {
        c.getSystemService(ClipboardManager::class.java)?.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(c)?.toString()
    } catch (_: Exception) { null }

    /** Automatic sync: call when a DexCast window gains focus. Quiet; sends only new text. */
    fun syncOnFocus(c: Context) {
        // Automatic sync is a phone<->tablet feature; the Mac only gets deliberate sends ("Send clipboard").
        if (!PeerBus.has(ProtoB.CLIP)) return
        clip.outgoing(readClipboard(c))?.let { post(Control13.clipboard(it)) }
    }

    /** The "Send clipboard" button. Returns what to tell the user. */
    fun sendClipboardNow(c: Context): String {
        val link = PeerBus.link ?: return "Connect your phone and tablet first (start casting)."
        val t = clip.outgoing(readClipboard(c), force = true) ?: return "The clipboard is empty."
        post(ClipPush.message(t))
        return "Clipboard sent to ${link.peerName}."
    }

    fun sendText(text: String): String {
        val link = PeerBus.link ?: return "Connect your phone and tablet first (start casting)."
        clip.outgoing(text, force = true)?.let { post(ClipPush.message(it)) }
        return "Text is on ${link.peerName}'s clipboard."
    }

    // ------------------------------------------------------------------ files

    /** Sends shared/picked/dropped files. Returns what to tell the user now. */
    fun sendUris(c: Context, uris: List<Uri>): String {
        val link = PeerBus.link ?: return "Connect your phone and tablet first (start casting)."
        if (uris.isEmpty()) return "Nothing to send."
        val cr = c.applicationContext.contentResolver
        io.execute {
            for (u in uris) {
                var name = u.lastPathSegment ?: "file"; var size = -1L
                try {
                    cr.query(u, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cur ->
                        if (cur.moveToFirst()) { cur.getString(0)?.let { name = it }; if (!cur.isNull(1)) size = cur.getLong(1) }
                    }
                } catch (_: Exception) {}
                if (size < 0) size = try {
                    cr.openInputStream(u)?.use { s -> var n = 0L; val b = ByteArray(65536); while (true) { val k = s.read(b); if (k < 0) break; n += k }; n } ?: -1L
                } catch (_: Exception) { -1L }
                val ok = size >= 0 && try { link.sendFile(name, size) { cr.openInputStream(u) ?: error("can't read $name") } } catch (_: Exception) { false }
                if (!ok) toast("Couldn't send $name")
            }
        }
        return "Sending ${uris.size} file${if (uris.size == 1) "" else "s"} to ${link.peerName}…"
    }

    /** Drop files or text on the picture to send them (split screen / DeX). */
    fun dropListener(activity: android.app.Activity) = View.OnDragListener { _, ev ->
        when (ev.action) {
            DragEvent.ACTION_DRAG_STARTED -> PeerBus.link != null
            DragEvent.ACTION_DROP -> {
                val clipData = ev.clipData ?: return@OnDragListener false
                val perms = try { activity.requestDragAndDropPermissions(ev) } catch (_: Exception) { null }
                val uris = (0 until clipData.itemCount).mapNotNull { clipData.getItemAt(it).uri }
                val msg = if (uris.isNotEmpty()) sendUris(activity, uris)
                          else clipData.getItemAt(0)?.coerceToText(activity)?.toString()?.let { sendText(it) } ?: "Nothing to send."
                Toast.makeText(activity, msg, Toast.LENGTH_SHORT).show()
                // Keep the grant until the copy has been read (the io thread opens the stream twice).
                if (perms != null) io.execute { perms.release() }
                true
            }
            else -> true
        }
    }

    /** A notification action that opens a tiny window to read and send the clipboard (Android 10+ needs focus). */
    fun sendClipboardAction(c: Context): Notification.Action =
        Notification.Action.Builder(null, "Send clipboard",
            PendingIntent.getActivity(c, 71, Intent(c, SendClipboardActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                PendingIntent.FLAG_IMMUTABLE)).build()
}
