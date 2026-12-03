package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.TypedValue
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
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

class MainActivity : Activity() {
    private data class Target(val host: String, val port: Int, val code: String, val usb: Boolean)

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
    private lateinit var connectButton: Button
    private lateinit var cancelButton: Button
    private val screenButtons = ArrayList<Button>()

    private var discovery: Discovery? = null
    private var conn: HostConnection? = null
    /** Bumped for every connection so callbacks from an old, closing connection are ignored. */
    @Volatile private var connGen = 0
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

    private val reconnect = ReconnectPolicy()
    private var lastTarget: Target? = null
    private var reconnectPending = false
    /** Set in onPause when we were mirroring (or retrying), so onResume picks the session back up. */
    private var resumeTarget: Target? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        preferHighestRefreshRate()
        buildUi()
        setContentView(root)
        discovery = Discovery(this) { hosts -> showHosts(hosts) }
    }

    override fun onResume() {
        super.onResume()
        discovery?.start()
        goImmersive()
        resumeTarget?.let { t ->
            resumeTarget = null
            reconnect.onConnected()   // we had a session: keep retrying until it comes back
            statusText.text = "Reconnecting to ${t.host}…"
            startConnection(t)
        }
    }

    override fun onPause() {
        super.onPause()
        discovery?.stop()
        if (conn != null || reconnectPending) resumeTarget = lastTarget
        stopConnection("Paused")
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) goImmersive()
    }

    // ---------------------------------------------------------------- UI

    private fun dp(v: Int) = (v * resources.displayMetrics.density).toInt()

    private fun rounded(color: Int) = GradientDrawable().apply { cornerRadius = dp(16).toFloat(); setColor(color) }

    /** Big, high-contrast, finger-sized buttons (min 72 dp tall); text in sp so it follows the system font size. */
    private fun button(text: String, onClick: () -> Unit) = Button(this).apply {
        this.text = text
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        setTextColor(Color.WHITE)
        background = rounded(BUTTON)
        minHeight = dp(72); minimumHeight = dp(72)
        minWidth = dp(150); minimumWidth = dp(150)
        setPadding(dp(24), dp(12), dp(24), dp(12))
        stateListAnimator = null
        setOnClickListener { onClick() }
    }

    private fun spaced(v: View, end: Int = 12, bottom: Int = 0) = LinearLayout.LayoutParams(
        ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(0, 0, dp(end), dp(bottom)) }

    private fun label(text: String, sp: Float, color: Int = Color.WHITE) = TextView(this).apply {
        this.text = text
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sp)
        setTextColor(color)
        setLineSpacing(0f, 1.2f)
    }

    private fun field(hintText: String, value: String?, type: Int) = EditText(this).apply {
        hint = hintText
        setText(value)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f)
        setTextColor(Color.WHITE); setHintTextColor(Color.rgb(170, 170, 170))
        inputType = type
        background = rounded(Color.rgb(36, 38, 46))
        setPadding(dp(20), dp(16), dp(20), dp(16))
        minHeight = dp(72)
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
            override fun onSingleTapConfirmed(e: MotionEvent): Boolean { toggleControls(); return true }
            override fun onDoubleTap(e: MotionEvent): Boolean { setBoth(!both); return true }
            override fun onFling(e1: MotionEvent?, e2: MotionEvent, vx: Float, vy: Float): Boolean {
                if (abs(vx) > abs(vy) && abs(vx) > 800) { flipScreen(); return true }
                return false
            }
        })
        videoRow.setOnTouchListener { _, ev -> onVideoTouch(ev, gestures); true }

        overlay = TextView(this).apply {
            setTextColor(Color.rgb(150, 255, 180))
            setBackgroundColor(Color.argb(170, 0, 0, 0))
            typeface = Typeface.MONOSPACE
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            visibility = View.GONE
        }
        root.addView(overlay, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.START).apply { setMargins(dp(16), dp(16), 0, 0) })

        controls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = rounded(Color.argb(200, 16, 16, 20))
            setPadding(dp(14), dp(12), dp(2), dp(12))
            visibility = View.GONE
        }
        val b0 = button("MacBook screen") { setBoth(false); selectScreen(0) }
        val b1 = button("External monitor") { setBoth(false); selectScreen(1) }
        val bb = button("Both side by side") { setBoth(true) }
        screenButtons += listOf(b0, b1, bb)
        for (b in screenButtons) controls.addView(b, spaced(b))
        val bs = button("Stats") { showStats = !showStats; overlay.visibility = if (showStats) View.VISIBLE else View.GONE; pokeControls() }
        val bd = button("Disconnect") { userDisconnect() }.apply { background = rounded(DANGER) }
        controls.addView(bs, spaced(bs)); controls.addView(bd, spaced(bd))
        root.addView(controls, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(28) })

        connectPanel = ScrollView(this)
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(48), dp(40), dp(48), dp(40)) }
        form.addView(label("DexCast Tablet", 40f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        form.addView(label("Mirror your MacBook's screens here. On the Mac, start \"Cast to Tablet\" in DexCast, then pick your Mac below.", 20f, Color.rgb(215, 215, 215)).apply { setPadding(0, dp(8), 0, dp(24)) })
        form.addView(button("Tablet → Mac: share this tablet's screen to the Mac") {
            startActivity(android.content.Intent(this, ShareActivity::class.java))
        }.also { it.setPadding(dp(16), dp(8), dp(16), dp(8)) }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(24) })
        form.addView(label("Macs found on this Wi-Fi", 22f))
        hostsBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(0, dp(8), 0, dp(20)) }
        hostsBox.addView(label("Searching…", 20f, Color.rgb(170, 170, 170)))
        form.addView(hostsBox)
        val prefs = getSharedPreferences("dexcast", MODE_PRIVATE)
        form.addView(label("Or type the Mac's address", 22f).apply { setPadding(0, 0, 0, dp(8)) })
        ipField = field("Mac IP address, e.g. 10.0.0.42", prefs.getString("ip", ""), InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
        codeField = field("6-digit pairing code shown in DexCast", prefs.getString("code", ""), InputType.TYPE_CLASS_NUMBER)
        usbBox = CheckBox(this).apply {
            text = "USB cable (after \"Use USB cable\" on the Mac)"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setTextColor(Color.WHITE)
            minHeight = dp(64)
            isChecked = prefs.getBoolean("usb", false)
        }
        val fieldLp = { LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) } }
        form.addView(ipField, fieldLp()); form.addView(codeField, fieldLp()); form.addView(usbBox, fieldLp())
        val actions = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
        connectButton = button("Connect") { connect(ipField.text.toString()) }.apply { background = rounded(ACCENT); minWidth = dp(220) }
        cancelButton = button("Stop trying") { userDisconnect() }.apply { background = rounded(DANGER); visibility = View.GONE }
        actions.addView(connectButton, spaced(connectButton, 16)); actions.addView(cancelButton, spaced(cancelButton))
        form.addView(actions)
        statusText = label("", 20f, Color.rgb(255, 200, 110)).apply { setPadding(0, dp(16), 0, 0) }
        form.addView(statusText)
        form.addView(label("While mirroring: two-finger swipe left or right = other screen · double-tap = both screens · tap = big buttons. " +
            "Reconnects by itself if Wi-Fi drops. Latency is not yet measured on real devices.", 17f, Color.rgb(170, 170, 170)).apply { setPadding(0, dp(24), 0, 0) })
        connectPanel.addView(form)
        root.addView(connectPanel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    // Two-finger horizontal swipe switches screens; one finger keeps tap / double-tap / fling.
    private var twoFinger = false
    private var twoHandled = false
    private var twoStartX = 0f
    private var twoStartY = 0f

    private fun onVideoTouch(ev: MotionEvent, gestures: GestureDetector) {
        when (ev.actionMasked) {
            MotionEvent.ACTION_POINTER_DOWN -> if (ev.pointerCount == 2) {
                twoFinger = true; twoHandled = false
                twoStartX = (ev.getX(0) + ev.getX(1)) / 2; twoStartY = (ev.getY(0) + ev.getY(1)) / 2
                // Cancel any single-finger gesture in progress so it can't also fire.
                val cancel = MotionEvent.obtain(ev).apply { action = MotionEvent.ACTION_CANCEL }
                gestures.onTouchEvent(cancel); cancel.recycle()
                return
            }
            MotionEvent.ACTION_MOVE -> if (twoFinger && ev.pointerCount >= 2 && !twoHandled) {
                val dx = (ev.getX(0) + ev.getX(1)) / 2 - twoStartX
                val dy = (ev.getY(0) + ev.getY(1)) / 2 - twoStartY
                if (SwipeClassifier.classify(dx, dy, dp(90).toFloat()) != SwipeClassifier.Result.NONE) {
                    twoHandled = true
                    flipScreen()
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (twoFinger) { twoFinger = false; return }
        }
        if (!twoFinger) gestures.onTouchEvent(ev)
    }

    private fun showHosts(hosts: List<Pair<String, String>>) {
        hostsBox.removeAllViews()
        if (hosts.isEmpty()) {
            hostsBox.addView(label("None yet. Type the Mac's IP address below.", 20f, Color.rgb(170, 170, 170)))
        }
        for ((name, addr) in hosts) {
            val b = button("$name  ($addr)") {
                ipField.setText(addr)
                // One tap connects when a pairing code is already filled in.
                if (HostAddress.validPairCode(codeField.text.toString().trim())) connect(addr) else codeField.requestFocus()
            }
            hostsBox.addView(b, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(10) })
        }
    }

    private fun toggleControls() {
        controls.visibility = if (controls.visibility == View.VISIBLE) View.GONE else View.VISIBLE
        pokeControls()
    }
    private fun pokeControls() {
        main.removeCallbacks(hideControls)
        if (controls.visibility == View.VISIBLE) main.postDelayed(hideControls, 5000)
    }
    private val hideControls = Runnable { controls.visibility = View.GONE }

    @Suppress("DEPRECATION")
    private fun goImmersive() {
        if (Build.VERSION.SDK_INT >= 30) {
            window.insetsController?.let {
                it.hide(WindowInsets.Type.systemBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            window.decorView.systemUiVisibility = (View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY or View.SYSTEM_UI_FLAG_FULLSCREEN or
                View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_LAYOUT_STABLE)
        }
    }

    /** Ask for the panel's fastest mode (120 Hz on the Tab S9 Ultra) so a decoded frame reaches the glass sooner. */
    private fun preferHighestRefreshRate() {
        if (Build.VERSION.SDK_INT < 30) return
        val d = display ?: return
        val cur = d.mode
        val best = d.supportedModes
            .filter { it.physicalWidth == cur.physicalWidth && it.physicalHeight == cur.physicalHeight }
            .maxByOrNull { it.refreshRate } ?: return
        window.attributes = window.attributes.apply { preferredDisplayModeId = best.modeId }
    }

    // ---------------------------------------------------------------- Connection

    private fun connect(input: String) {
        val usb = usbBox.isChecked
        val code = codeField.text.toString().trim()
        if (!HostAddress.validPairCode(code)) { statusText.text = "Enter the 6-digit code from DexCast on the Mac."; return }
        val parsed = if (usb) "127.0.0.1" to (HostAddress.parse(input)?.second ?: Wire.DEFAULT_CONTROL_PORT) else HostAddress.parse(input)
        if (parsed == null) { statusText.text = "Pick a Mac above or type its IP address (like 10.0.0.42)."; return }
        getSharedPreferences("dexcast", MODE_PRIVATE).edit()
            .putString("ip", input.trim()).putString("code", code).putBoolean("usb", usb).apply()
        cancelReconnect()
        reconnect.reset()
        both = false; primary = 0       // a fresh connect starts on the MacBook screen
        statusText.text = "Connecting…"
        startConnection(Target(parsed.first, parsed.second, code, usb))
    }

    private fun startConnection(t: Target) {
        conn?.close("Replaced", ReconnectPolicy.Cause.USER)
        lastTarget = t
        val m = resources.displayMetrics
        val (w, h) = maxOf(m.widthPixels, m.heightPixels) to minOf(m.widthPixels, m.heightPixels)
        val refresh = (if (Build.VERSION.SDK_INT >= 30) display?.mode?.refreshRate else null) ?: 60f
        reassemblers.forEach { it.reset() }
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
            // Keeps Wi-Fi out of power-save while mirroring: the single biggest Wi-Fi latency spike source.
            @Suppress("DEPRECATION")
            val mode = if (Build.VERSION.SDK_INT >= 29) WifiManager.WIFI_MODE_FULL_LOW_LATENCY else WifiManager.WIFI_MODE_FULL_HIGH_PERF
            wifiLock = wm.createWifiLock(mode, "dexcast-mirror").apply { setReferenceCounted(false); acquire() }
        }
        connectButton.isEnabled = false
        val gen = ++connGen
        conn = HostConnection(t.host, t.port, t.code, Build.MODEL ?: "Android tablet", w, h,
            Math.round(refresh), t.usb, ConnListener(gen)).also { it.start() }
    }

    /** Closes the current connection without triggering a reconnect. */
    private fun stopConnection(reason: String) {
        cancelReconnect()
        val c = conn
        conn = null
        connGen++                      // ignore whatever the old connection still reports
        c?.close(reason, ReconnectPolicy.Cause.USER)
        tearDownVideo()
        showConnectPanel(reason)
    }

    private fun userDisconnect() {
        resumeTarget = null
        reconnect.reset()
        stopConnection("Disconnected")
    }

    private val reconnectRunnable = Runnable {
        reconnectPending = false
        lastTarget?.let { startConnection(it) }
    }

    private fun cancelReconnect() {
        main.removeCallbacks(reconnectRunnable)
        reconnectPending = false
        cancelButton.visibility = View.GONE
    }

    /** Routes callbacks to the activity only while this is still the current connection. */
    private inner class ConnListener(private val gen: Int) : HostConnection.Listener {
        private fun current() = gen == connGen
        override fun onWelcome(w: Welcome) { if (current()) main.post { if (current()) handleWelcome(w) } }
        override fun onState(both: Boolean, stream: Int) { if (current()) main.post { if (current()) handleState(both, stream) } }
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) { if (current()) handlePacket(data, len, arrivalUs) }
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) {
            if (current()) main.post { if (current()) handleClosed(reason, cause) }
        }
    }

    private fun handleWelcome(w: Welcome) {
        welcome = w
        reconnect.onConnected()
        cancelButton.visibility = View.GONE
        connectButton.isEnabled = true
        connectPanel.visibility = View.GONE
        videoRow.visibility = View.VISIBLE
        overlay.visibility = if (showStats) View.VISIBLE else View.GONE
        screenButtons[1].isEnabled = w.displays.size > 1
        screenButtons[2].isEnabled = w.displays.size > 1
        screenButtons[1].visibility = if (w.displays.size > 1) View.VISIBLE else View.GONE
        screenButtons[2].visibility = if (w.displays.size > 1) View.VISIBLE else View.GONE
        w.displays.forEach { d ->
            val label = if (d.builtin) "MacBook screen" else d.name.ifBlank { "External monitor" }
            if (d.stream < 2) screenButtons[d.stream].text = label
        }
        // A reconnect lands on the screen that was showing before, if it still exists.
        val keep = primary.takeIf { p -> w.displays.any { it.stream == p } } ?: w.displays.firstOrNull()?.stream ?: 0
        val keepBoth = both && w.displays.size > 1
        both = keepBoth; primary = keep
        if (keepBoth || keep != 0) conn?.select(keepBoth, keep)
        applyLayout()
        ensureDecoder(0)
        if (keepBoth) ensureDecoder(1)
        main.removeCallbacks(statsTick)
        main.post(statsTick)
        goImmersive()
    }

    /** The host's view of the mode wins (e.g. it fell back to single because a monitor went away). */
    private fun handleState(hostBoth: Boolean, stream: Int) {
        val w = welcome ?: return
        if (w.displays.none { it.stream == stream }) return
        if (hostBoth == both && (hostBoth || stream == primary)) return
        both = hostBoth && w.displays.size > 1
        primary = stream
        reassemblers.forEach { it.reset() }
        applyLayout()
    }

    private fun handleClosed(reason: String, cause: ReconnectPolicy.Cause) {
        conn = null
        tearDownVideo()
        val delay = reconnect.nextDelayMs(cause)
        if (delay == null) {
            reconnect.reset()
            showConnectPanel(if (cause == ReconnectPolicy.Cause.REJECTED) "The Mac said: $reason" else reason)
            return
        }
        showConnectPanel("$reason. Reconnecting in ${"%.1f".format(delay / 1000.0)} s (try ${reconnect.attempt})…")
        cancelButton.visibility = View.VISIBLE
        connectButton.isEnabled = false
        reconnectPending = true
        main.postDelayed(reconnectRunnable, delay)
    }

    private fun tearDownVideo() {
        main.removeCallbacks(statsTick)
        releaseDecoder(0); releaseDecoder(1)
        welcome = null
    }

    private fun showConnectPanel(reason: String) {
        if (!reconnectPending && conn == null) wifiLock?.let { if (it.isHeld) it.release() }.also { wifiLock = null }
        videoRow.visibility = View.GONE
        overlay.visibility = View.GONE
        controls.visibility = View.GONE
        connectPanel.visibility = View.VISIBLE
        connectButton.isEnabled = true
        statusText.text = reason
    }

    // ---------------------------------------------------------------- Switching

    private fun flipScreen() {
        val w = welcome ?: return
        if (w.displays.size < 2) return
        if (both) setBoth(false)
        selectScreen(if (primary == 0) 1 else 0)
    }

    private fun selectScreen(stream: Int) {
        val w = welcome ?: return
        if (w.displays.none { it.stream == stream }) return
        if (!both && stream == primary) return
        primary = stream
        markSwitch(stream)
        reassemblers[stream].reset()
        conn?.select(false, stream)
        applyLayout()
        pokeControls()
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
        pokeControls()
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
        screenButtons.forEachIndexed { i, b ->
            val selected = (i == 2 && both) || (!both && i == primary)
            b.background = rounded(if (selected) ACCENT else BUTTON)
            b.isSelected = selected
        }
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
    private fun handlePacket(data: ByteArray, len: Int, arrivalUs: Long) {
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
            } + if (lastTarget?.usb == true) " · USB" else " · Wi-Fi"
            val bytes = c.bytesReceived
            c.bytesReceived = 0
            val codec = decoders[0]?.codecName?.takeIf { it.isNotEmpty() }?.let { "\n$it · ${w?.codec ?: ""} ${w?.fps ?: ""} fps max" } ?: ""
            overlay.text = stats.snapshot(c.clock.lastRttUs, lost, fixed, bytes, mode) + codec
            main.postDelayed(this, 500)
        }
    }

    companion object {
        private val BUTTON = Color.rgb(48, 52, 64)
        private val ACCENT = Color.rgb(37, 99, 235)
        private val DANGER = Color.rgb(170, 40, 50)
    }
}
