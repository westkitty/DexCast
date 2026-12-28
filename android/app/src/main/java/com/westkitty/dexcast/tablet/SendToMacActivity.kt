package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.OpenableColumns
import android.widget.Toast

/**
 * v4: "Share → DexCast: Send to Mac". Sends the shared file(s) to the connected Mac viewer, which
 * saves them in ~/Downloads/DexCast (chunked over the control connection with a SHA-256 check).
 */
class SendToMacActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val uris = mutableListOf<Uri>()
        @Suppress("DEPRECATION")
        when (intent?.action) {
            Intent.ACTION_SEND -> (intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM))?.let { uris += it }
            Intent.ACTION_SEND_MULTIPLE -> intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let { uris += it }
        }
        val text = intent?.getStringExtra(Intent.EXTRA_TEXT)
        val srv = ShareService.screen.activeServer
        if (srv == null || !srv.viewerConnected) {
            Toast.makeText(this, "Open View Tablet on the Mac first (and Start sharing here)", Toast.LENGTH_LONG).show()
            finish(); return
        }
        if (uris.isEmpty() && text != null) {
            Thread { srv.sendControl(Control13.clipboard(text.take(Control13.MAX_CLIPBOARD))) }.start()
            Toast.makeText(this, "Text copied to the Mac clipboard", Toast.LENGTH_SHORT).show()
            finish(); return
        }
        val cr = applicationContext.contentResolver
        val items = uris.map { u ->
            var name = u.lastPathSegment ?: "file"; var size = -1L
            try {
                cr.query(u, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                    if (c.moveToFirst()) {
                        c.getString(0)?.let { name = it }
                        if (!c.isNull(1)) size = c.getLong(1)
                    }
                }
            } catch (_: Exception) {}
            Triple(u, name, size)
        }
        Toast.makeText(this, "Sending ${items.size} file(s) to the Mac…", Toast.LENGTH_SHORT).show()
        Thread {
            for ((u, name, knownSize) in items) {
                val size = if (knownSize >= 0) knownSize else try {
                    cr.openInputStream(u)?.use { s -> var n = 0L; val b = ByteArray(65536); while (true) { val k = s.read(b); if (k < 0) break; n += k }; n } ?: -1L
                } catch (_: Exception) { -1L }
                val ok = size >= 0 && srv.sendFile(name, size) { cr.openInputStream(u) ?: error("can't read $name") }
                if (!ok) ShareService.screen.lastFile = "Couldn't send $name"
            }
        }.start()
        finish()
    }
}
