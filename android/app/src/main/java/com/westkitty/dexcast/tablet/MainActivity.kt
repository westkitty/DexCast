package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Context
import android.graphics.Color
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.widget.Button
import android.widget.CheckBox
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs

/** A SurfaceView that keeps the video's aspect ratio inside whatever space it gets. */
class AspectSurfaceView(context: Context) : SurfaceView(context) {
    var aspect = 16.0 / 10.0
        set(v) { if (v > 0 && abs(v - field) > 0.001) { field = v; requestLayout() } }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        val h = MeasureSpec.getSize(heightMeasureSpec)
        if (w == 0 || h == 0) { super.onMeasure(widthMeasureSpec, heightMeasureSpec); return }
        val (mw, mh) = if (w.toDouble() / h > aspect) ((h * aspect).toInt() to h) else (w to (w / aspect).toInt())
        setMeasuredDimension(mw, mh)
    }
}

class MainActivity : Activity(), HostConnection.Listener {
    private val main = Handler(Looper.getMainLooper())
    private lateinit var root: FrameLayout
    private lateinit var connectPanel: ScrollView
    private lateinit var videoRow: LinearLayout
    private val slots = arrayOfNulls<FrameLayout>(2)
    private val surfaces = arrayOfNulls<AspectSurfaceView>(2)
    private val surfaceReady = BooleanArray(2)
    private lateinit var overlay: TextView
    private lateinit var controls: LinearLayout
    private lateinit var statusText: TextView
    private lateinit var hostsBox: LinearLayout
    private lateinit var ipField: EditText
    private lateinit var codeField: EditText
    private lateinit var usbBox: CheckBox
    private val screenButtons = ArrayList<Button>()

    private var discovery: Discovery? = null
    private var conn: HostConnection? = null
    private var welcome: Welcome? = null
    private val reassemblers = arrayOf(Reassembler(0), Reassembler(1))
    /** decoders[slot]; slot 0 shows the primary screen (or screen 0 in both mode), slot 1 screen 1 in both mode. */
    private val decoders = arrayOfNulls<VideoDecoder>(2)
    private val stats = LatencyStats()
    @Volatile private var both = false
    @Volatile private var primary = 0
    private var switchStartNs = 0L
    @Volatile private var awaitingSwitchStream = -1
    private val lastKeyframeAsk = LongArray(2)
    private var wifiLock: WifiManager.WifiLock? = null
    private var showStats = true

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        buildUi()
        setContentView(root)
        discovery = Discovery(this) { hosts -> showHosts(hosts) }
    }

    override fun onResume() {
        super.onResume()
        discovery?.start()
        goImmersive()
    }

    override fun onPause() {
        super.onPause()
        discovery?.stop()
        disconnect("Paused")
    }

    // ---------------------------------------------------------------- UI

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

    private fun button(text: String, onClick: () -> Unit) = Button(this).apply {
        this.text = text
        isAllCaps = false
        setOnClickListener { onClick() }
    }

    private fun buildUi() {
        root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }

        videoRow = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; visibility = View.GONE }
        for (i in 0..1) {
            val slot = FrameLayout(this)
            val sv = AspectSurfaceView(this)
            sv.holder.addCallback(object : SurfaceHolder.Callback {
                override fun surfaceCreated(h: SurfaceHolder) { surfaceReady[i] = true; ensureDecoder(i) }
                override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}
                override fun surfaceDestroyed(h: SurfaceHolder) { surfaceReady[i] = false; releaseDecoder(i) }
            })
            slot.addView(sv, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
            slots[i] = slot
            surfaces[i] = sv
            videoRow.addView(slot, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f))
        }
        slots[1]!!.visibility = View.GONE
        root.addView(videoRow, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))

        val gestures = GestureDetector(this, object : GestureDetector.SimpleOnGestureListener() {
            override fun onSingleTapUp(e: MotionEvent): Boolean { toggleControls(); return true }
            override fun onDoubleTap(e: MotionEvent): Boolean { setBoth(!both); return true }
            override fun onFling(e1: MotionEvent?, e2: MotionEvent, vx: Float, vy: Float): Boolean {
                if (abs(vx) > abs(vy) && abs(vx) > 800) {
                    // Swipe left/right flips between the two screens.
                    if (both) setBoth(false)
                    selectScreen(if (primary == 0) 1 else 0)
                    return true
                }
                return false
            }
        })
        videoRow.setOnTouchListener { _, ev -> gestures.onTouchEvent(ev); true }

        overlay = TextView(this).apply {
            setTextColor(Color.rgb(140, 255, 170))
            setBackgroundColor(Color.argb(150, 0, 0, 0))
            typeface = android.graphics.Typeface.MONOSPACE
            textSize = 12f
            setPadding(dp(8), dp(6), dp(8), dp(6))
            visibility = View.GONE
        }
        root.addView(overlay, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.START).apply { setMargins(dp(12), dp(12), 0, 0) })

        controls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setBackgroundColor(Color.argb(170, 20, 20, 24))
            setPadding(dp(8), dp(4), dp(8), dp(4))
            visibility = View.GONE
        }
        val b0 = button("MacBook screen") { setBoth(false); selectScreen(0) }
        val b1 = button("External monitor") { setBoth(false); selectScreen(1) }
        val bb = button("Both") { setBoth(true) }
        screenButtons += listOf(b0, b1, bb)
        controls.addView(b0); controls.addView(b1); controls.addView(bb)
        controls.addView(button("Stats") { showStats = !showStats; overlay.visibility = if (showStats) View.VISIBLE else View.GONE })
        controls.addView(button("Disconnect") { disconnect("Disconnected") })
        root.addView(controls, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(20) })

        connectPanel = ScrollView(this)
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(32), dp(32), dp(32), dp(32)) }
        form.addView(TextView(this).apply { text = "DexCast Tablet"; textSize = 30f; setTextColor(Color.WHITE) })
        form.addView(TextView(this).apply {
            text = "Mirror your MacBook's screens here. Start \"Cast to Tablet\" in DexCast on the Mac, then pick it below."
            setTextColor(Color.LTGRAY); textSize = 15f; setPadding(0, dp(6), 0, dp(18))
        })
        form.addView(TextView(this).apply { text = "Macs found on this Wi-Fi"; setTextColor(Color.WHITE); textSize = 16f })
        hostsBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        hostsBox.addView(TextView(this).apply { text = "Searching…"; setTextColor(Color.GRAY) })
        form.addView(hostsBox)
        val prefs = getSharedPreferences("dexcast", MODE_PRIVATE)
        ipField = EditText(this).apply {
            hint = "Mac IP address, e.g. 10.0.0.42"
            setText(prefs.getString("ip", ""))
            setTextColor(Color.WHITE); setHintTextColor(Color.GRAY)
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        }
        codeField = EditText(this).apply {
            hint = "6-digit pairing code shown in DexCast"
            setText(prefs.getString("code", ""))
            setTextColor(Color.WHITE); setHintTextColor(Color.GRAY)
            inputType = InputType.TYPE_CLASS_NUMBER
        }
        usbBox = CheckBox(this).apply {
            text = "USB cable (after \"Use USB cable\" on the Mac)"
            setTextColor(Color.WHITE)
            isChecked = prefs.getBoolean("usb", false)
        }
        form.addView(ipField); form.addView(codeField); form.addView(usbBox)
        form.addView(button("Connect") { connect(ipField.text.toString().trim()) })
        statusText = TextView(this).apply { setTextColor(Color.rgb(255, 190, 90)); textSize = 15f; setPadding(0, dp(12), 0, 0) }
        form.addView(statusText)
        form.addView(TextView(this).apply {
            text = "Gestures while mirroring: swipe left/right = other screen · double-tap = both screens · tap = buttons. Latency is not yet measured on real devices."
            setTextColor(Color.GRAY); textSize = 13f; setPadding(0, dp(18), 0, 0)
        })
        connectPanel.addView(form)
        root.addView(connectPanel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    private fun showHosts(hosts: List<Pair<String, String>>) {
        hostsBox.removeAllViews()
        if (hosts.isEmpty()) {
            hostsBox.addView(TextView(this).apply { text = "None yet — type the Mac's IP below."; setTextColor(Color.GRAY) })
        }
        for ((name, addr) in hosts) hostsBox.addView(button("$name  ($addr)") { ipField.setText(addr) })
    }

    private fun toggleControls() {
        controls.visibility = if (controls.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        main.removeCallbacks(hideControls)
        if (controls.visibility == View.VISIBLE) main.postDelayed(hideControls, 4000)
    }
    private val hideControls = Runnable { controls.visibility = View.GONE }

    @Suppress("DEPRECATION")
    private fun goImmersive() {
        if (Build.VERSION.SDK_INT >= 30) {
            window.insetsController?.let {
                it.hide(WindowInsets.Type.systemBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        }
    }

    // ---------------------------------------------------------------- Connection

    private fun connect(input: String) {
        val usb = usbBox.isChecked
        val code = codeField.text.toString().trim()
        if (code.length != 6) { statusText.text = "Enter the 6-digit code from DexCast on the Mac."; return }
        var host = if (usb) "127.0.0.1" else input.substringBefore(":")
        val port = input.substringAfter(":", "").toIntOrNull() ?: Wire.DEFAULT_CONTROL_PORT
        if (host.isEmpty()) { statusText.text = "Pick a Mac above or type its IP address."; return }
        getSharedPreferences("dexcast", MODE_PRIVATE).edit()
            .putString("ip", input).putString("code", code).putBoolean("usb", usb).apply()
        statusText.text = "Connecting…"
        val m = resources.displayMetrics
        val (w, h) = maxOf(m.widthPixels, m.heightPixels) to minOf(m.widthPixels, m.heightPixels)
        val refresh = (if (Build.VERSION.SDK_INT >= 30) display?.refreshRate else null) ?: 60f
        reassemblers.forEach { it.reset() }
        val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
        // Keeps Wi-Fi out of power-save while mirroring: the single biggest Wi-Fi latency spike source.
        @Suppress("DEPRECATION")
        val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
        wifiLock = wm.createWifiLock(mode, "dexcast-mirror").apply { setReferenceCounted(false); acquire() }
        conn = HostConnection(host, port, code, Build.MODEL ?: "Android tablet", w, h, refresh.toInt(), usb, this).also { it.start() }
    }

    private fun disconnect(reason: String) {
        conn?.close(reason)
        conn = null
    }

    override fun onWelcome(w: Welcome) = main.post {
        welcome = w
        connectPanel.visibility = View.GONE
        videoRow.visibility = View.VISIBLE
        overlay.visibility = if (showStats) View.VISIBLE else View.GONE
        screenButtons[1].isEnabled = w.displays.size > 1
        screenButtons[2].isEnabled = w.displays.size > 1
        w.displays.forEach { d ->
            val label = if (d.builtin) "MacBook screen" else d.name
            if (d.stream < 2) screenButtons[d.stream].text = label
        }
        both = false; primary = 0
        applyLayout()
        ensureDecoder(0)
        main.post(statsTick)
        goImmersive()
    }.let {}

    override fun onState(both: Boolean, stream: Int) {}

    override fun onClosed(reason: String) = main.post {
        main.removeCallbacks(statsTick)
        releaseDecoder(0); releaseDecoder(1)
        wifiLock?.let { if (it.isHeld) it.release() }
        wifiLock = null
        welcome = null
        videoRow.visibility = View.GONE
        overlay.visibility = View.GONE
        controls.visibility = View.GONE
        connectPanel.visibility = View.VISIBLE
        statusText.text = reason
    }.let {}

    // ---------------------------------------------------------------- Switching

    private fun selectScreen(stream: Int) {
        val w = welcome ?: return
        if (w.displays.none { it.stream == stream }) return
        if (!both && stream == primary) return
        primary = stream
        markSwitch(stream)
        reassemblers[stream].reset()
        conn?.select(false, stream)
        applyLayout()
    }

    private fun setBoth(on: Boolean) {
        val w = welcome ?: return
        if (on && w.displays.size < 2) return
        if (on == both) return
        both = on
        reassemblers.forEach { it.reset() }
        markSwitch(if (on) 1 else primary)
        conn?.select(on, primary)
        applyLayout()
    }

    private fun markSwitch(stream: Int) {
        switchStartNs = System.nanoTime()
        awaitingSwitchStream = stream
    }

    private fun applyLayout() {
        slots[1]!!.visibility = if (both) View.VISIBLE else View.GONE
        val w = welcome ?: return
        for (slot in 0..1) {
            val d = w.displays.firstOrNull { it.stream == streamForSlot(slot) } ?: continue
            surfaces[slot]!!.aspect = d.width.toDouble() / d.height
        }
        screenButtons.forEachIndexed { i, b -> b.alpha = if ((i == 2 && both) || (!both && i == primary)) 1f else 0.6f }
    }

    private fun streamForSlot(slot: Int) = if (both) slot else if (slot == 0) primary else -1

    // ---------------------------------------------------------------- Video path

    private fun ensureDecoder(slot: Int) {
        val w = welcome ?: return
        if (!surfaceReady[slot] || decoders[slot] != null) return
        val maxW = w.displays.maxOf { it.width }.coerceAtLeast(64)
        val maxH = w.displays.maxOf { it.height }.coerceAtLeast(64)
        val surface = surfaces[slot]!!.holder.surface
        val dec = VideoDecoder(surface, w.codec, maxW, maxH) { decUs, _, _, _ -> onDecoded(decUs) }
        try {
            dec.start()
            decoders[slot] = dec
            // A fresh decoder needs a keyframe before it can show anything.
            val s = streamForSlot(slot)
            if (s >= 0) { reassemblers[s].reset(); conn?.requestKeyframe(s) }
        } catch (e: Exception) {
            statusText.text = "Video decoder failed: ${e.message}"
        }
    }

    private fun releaseDecoder(slot: Int) {
        decoders[slot]?.release()
        decoders[slot] = null
    }

    private fun onDecoded(decodeUs: Long) {
        stats.onDecoded(decodeUs)
        if (awaitingSwitchStream >= 0) {
            stats.lastSwitchMs = (System.nanoTime() - switchStartNs) / 1e6
            awaitingSwitchStream = -1
        }
    }

    /** Network thread. */
    override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {
        if (len < Wire.HEADER_SIZE) return
        val stream = data[4].toInt() and 0xFF
        if (stream > 1) return
        val slot = if (both) stream else if (stream == primary) 0 else return
        for (ev in reassemblers[stream].push(data, len)) {
            when (ev) {
                is Reassembler.Event.Delivered -> {
                    val f = ev.frame
                    val offset = conn?.clock?.offsetUs
                    val net = offset?.let { (arrivalUs + it) - (f.captureUs + f.encodeUs) }
                    stats.onFrame(f.encodeUs, net)
                    val dec = decoders[slot]
                    if (dec != null && !dec.submit(f)) {
                        main.post { releaseDecoder(slot); ensureDecoder(slot) }
                    }
                }
                is Reassembler.Event.NeedKeyframe -> askKeyframe(ev.stream)
            }
        }
    }

    private fun askKeyframe(stream: Int) {
        val now = System.nanoTime()
        if (now - lastKeyframeAsk[stream] < 150_000_000L) return
        lastKeyframeAsk[stream] = now
        conn?.requestKeyframe(stream)
    }

    private val statsTick = object : Runnable {
        override fun run() {
            val c = conn ?: return
            val lost = reassemblers.sumOf { it.framesLost }
            val fixed = reassemblers.sumOf { it.fragmentsRecovered }
            val w = welcome
            val mode = when {
                both -> "BOTH"
                else -> w?.displays?.firstOrNull { it.stream == primary }?.let { if (it.builtin) "MacBook" else it.name } ?: "screen $primary"
            } + if (usbBox.isChecked) " · USB" else " · Wi-Fi"
            val bytes = c.bytesReceived
            c.bytesReceived = 0
            overlay.text = stats.snapshot(c.clock.lastRttUs, lost, fixed, bytes, mode)
            main.postDelayed(this, 500)
        }
    }
}
