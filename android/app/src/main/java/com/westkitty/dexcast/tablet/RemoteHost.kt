package com.westkitty.dexcast.tablet

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.PixelFormat
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager

/** This device's stable id for discovery (shared with the Phone-and-tablet screen). */
object DeviceId {
    fun get(c: Context): String {
        val p = c.getSharedPreferences(PeerActivity.PREFS, Context.MODE_PRIVATE)
        return p.getString("myId", null)?.takeIf { PeerId.isValid(it) } ?: PeerId.generate().also { p.edit().putString("myId", it).apply() }
    }
}

/**
 * v7 item 5 (tablet side): lets a phone be a touchpad and keyboard for this device.
 * Runs inside the DexCast input accessibility service (which already does the taps and typing), only while
 * the owner turned on "Let a phone control this tablet". Shows a small pointer over everything
 * (an accessibility overlay: no extra permission) and taps where it points.
 */
object RemoteHost {
    const val PREFS = "dexcast-remote"
    private const val TAG = "DexRemote"
    private val main = Handler(Looper.getMainLooper())
    private val store = TrustStore("dexcast-remote-trust")

    @Volatile private var service: InputService? = null
    private var server: RemoteServer? = null
    private var gate: PairingGate? = null
    private var nsdListener: NsdManager.RegistrationListener? = null
    private var cursor: RemoteCursor? = null
    private var pointerView: View? = null
    private var buttonDown = false
    @Volatile var connectedName: String? = null; private set
    @Volatile var note = ""; private set
    val code: String get() = gate?.code ?: ""
    val running: Boolean get() = server != null

    fun allowed(c: Context) = c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getBoolean("allowed", false)

    /** From the Remote screen. Starts or stops the listener right away if the input service is on. */
    fun setAllowed(c: Context, on: Boolean) {
        c.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().putBoolean("allowed", on).apply()
        main.post { val s = service; if (on && s != null) start(s) else if (!on) stop() }
    }

    fun forgetPhone(c: Context) { store.forget(c); main.post { val s = service; stop(); if (s != null && allowed(c)) start(s) } }

    /** InputService.onServiceConnected. */
    fun attach(s: InputService) { main.post { service = s; if (allowed(s)) start(s) } }
    /** InputService.onDestroy. */
    fun detach(s: InputService) { main.post { if (service === s) { stop(); service = null } } }

    private fun start(s: InputService) {
        if (server != null) return
        val g = PairingGate()
        val trust = DeviceTrust(store.load(s))
        val srv = RemoteServer(g, trust, object : RemoteServer.Listener {
            override fun onEvent(e: RemoteEvent) { main.post { apply(e) } }
            override fun onConnected(name: String) { connectedName = name; main.post { showPointer() } }
            override fun onDisconnected() { connectedName = null; main.post { releaseButton(); hidePointer() } }
            override fun onTrusted(token: String, issuedNew: Boolean) { if (issuedNew) store.save(s, trust.stored ?: token) }
            override fun onForgotten() { store.forget(s) }
            override fun onPairingRejected() { note = "Someone typed a wrong remote code" }
            override fun screen(): Triple<String, Int, Int> { val (w, h) = size(s); return Triple(Build.MODEL ?: "Android", w, h) }
        })
        try { srv.start() } catch (e: Exception) { note = "Remote can't start (port ${RemoteControl.PORT} busy)"; Log.w(TAG, "start", e); return }
        server = srv; gate = g; note = ""
        advertise(s)
    }

    private fun stop() {
        server?.stop(); server = null; gate = null; connectedName = null
        releaseButton(); hidePointer()
        val s = service
        nsdListener?.let { l -> try { (s?.getSystemService(Context.NSD_SERVICE) as? NsdManager)?.unregisterService(l) } catch (_: Exception) {} }
        nsdListener = null
    }

    private fun advertise(s: Context) {
        val nsd = s.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) {}
            override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) { Log.w(TAG, "mDNS registration failed $e") }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
        }
        val info = NsdServiceInfo().apply {
            serviceName = "DexCast remote ${Build.MODEL ?: "Android"}"
            serviceType = RemoteControl.SERVICE_TYPE
            port = server?.boundPort ?: RemoteControl.PORT
            setAttribute(PeerDefaults.ATTR_ID, DeviceId.get(s))
            setAttribute(PeerDefaults.ATTR_NAME, (Build.MODEL ?: "Android").take(PeerDefaults.MAX_NAME))
        }
        try { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, l); nsdListener = l } catch (e: Exception) { Log.w(TAG, "register", e) }
    }

    private fun size(c: Context): Pair<Int, Int> {
        val b = (c.getSystemService(Context.WINDOW_SERVICE) as WindowManager).screenBounds()
        return b.width() to b.height()
    }

    // ------------------------------------------------------------------ input

    private fun apply(e: RemoteEvent) {
        val s = service ?: return
        val (w, h) = size(s)
        val c = cursor ?: RemoteCursor(w, h, s.resources.displayMetrics.density).also { cursor = it }
        if (c.width != w || c.height != h) c.resize(w, h)
        val (nx, ny) = c.normalized()
        when (e) {
            is RemoteEvent.Pad -> {
                c.move(e.dx, e.dy)
                val (mx, my) = c.normalized()
                if (buttonDown) s.handle(InputEvent.Pointer("move", mx, my))
                movePointer()
            }
            is RemoteEvent.Click -> when {
                e.button == "left" && e.phase == "down" -> { buttonDown = true; s.handle(InputEvent.Pointer("down", nx, ny)) }
                e.button == "left" && e.phase == "up" -> releaseButton()
                e.phase == "down" -> {}
                // A tap; a right-click is a long press on Android (menus, selection).
                else -> {
                    s.handle(InputEvent.Pointer("down", nx, ny))
                    main.postDelayed({ s.handle(InputEvent.Pointer("up", nx, ny)) }, if (e.button == "right") 650L else 50L)
                }
            }
            is RemoteEvent.Wheel -> s.handle(InputEvent.Scroll(nx, ny, e.dx.toFloat(), e.dy.toFloat()))
            is RemoteEvent.Text -> s.handle(InputEvent.Text(e.text))
            is RemoteEvent.Key -> s.handle(InputEvent.Key(e.key))
        }
    }

    private fun releaseButton() {
        if (!buttonDown) return
        buttonDown = false
        val (nx, ny) = cursor?.normalized() ?: return
        service?.handle(InputEvent.Pointer("up", nx, ny))
    }

    // ------------------------------------------------------------------ the on-screen pointer

    private class PointerDot(c: Context) : View(c) {
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.argb(200, 20, 20, 20) }
        private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE; style = Paint.Style.STROKE; strokeWidth = 4f }
        override fun onDraw(cv: Canvas) {
            val r = width / 2f - 4f
            cv.drawCircle(width / 2f, height / 2f, r, fill); cv.drawCircle(width / 2f, height / 2f, r, ring)
        }
    }

    private val sizePx get() = ((service?.resources?.displayMetrics?.density ?: 2f) * 22).toInt()

    private fun params(): WindowManager.LayoutParams {
        val c = cursor
        return WindowManager.LayoutParams(sizePx, sizePx, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS or WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            x = ((c?.x ?: 0f) - sizePx / 2f).toInt(); y = ((c?.y ?: 0f) - sizePx / 2f).toInt()
            layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
        }
    }

    private fun showPointer() {
        val s = service ?: return
        if (pointerView != null) return
        if (cursor == null) { val (w, h) = size(s); cursor = RemoteCursor(w, h, s.resources.displayMetrics.density) }
        val v = PointerDot(s)
        try { (s.getSystemService(Context.WINDOW_SERVICE) as WindowManager).addView(v, params()); pointerView = v } catch (e: Exception) { Log.w(TAG, "pointer", e) }
    }

    private fun movePointer() {
        val s = service ?: return
        if (pointerView == null) showPointer()
        val v = pointerView ?: return
        v.visibility = View.VISIBLE
        try { (s.getSystemService(Context.WINDOW_SERVICE) as WindowManager).updateViewLayout(v, params()) } catch (_: Exception) {}
    }

    private fun hidePointer() {
        val v = pointerView ?: return
        pointerView = null
        try { (service?.getSystemService(Context.WINDOW_SERVICE) as? WindowManager)?.removeView(v) } catch (_: Exception) {}
    }
}
