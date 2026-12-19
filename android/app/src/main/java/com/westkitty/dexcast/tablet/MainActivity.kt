package com.westkitty.dexcast.tablet

import android.animation.ValueAnimator
import android.app.Activity
import android.content.res.ColorStateList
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
import android.widget.HorizontalScrollView
import android.widget.Toast
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs
import com.westkitty.dexcast.tablet.MacTouchMapper.Action as A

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
    /** v8.11: short pill at the top ("Display 2 · External (LG)") after a four-finger swipe, and the one-time tip. */
    private lateinit var switchPill: TextView
    private lateinit var videoGestures: GestureDetector
    /** v0.9.7: the mixer controls live inside the draggable blue DexCast controls panel (no separate strip). */
    private lateinit var mixerSection: LinearLayout
    private lateinit var panelBody: MaxHeightScrollView
    private lateinit var mixerOutputStatus: TextView
    private lateinit var mixerCommandStatus: TextView
    private lateinit var mixerButtons: android.widget.HorizontalScrollView
    private lateinit var mixerLayout: Button
    private lateinit var mixerMain: Button
    private lateinit var mixerHide: Button
    private lateinit var mixerOutput: Button
    private lateinit var mixerPrivacy: Button
    private lateinit var mixerScenes: Button
    private lateinit var mixerMarker: Button
    /** M06: the id of the last command sent; the strip says "Confirmed" when the Mac's state echoes it. */
    private var pendingAck: String? = null
    private var ackCounter = 0
    private var mixerReceipt = ""
    private var mixerState: MixerState? = null
    private var preferMixerOpen = false
    private var autoOpenedMixer = false
    private val monitorSwipe by lazy { MonitorSwipe(minTravelPx = dp(140).toFloat()) }
    private var swipeTipShown = false
    private val hidePill = Runnable {
        if (ValueAnimator.areAnimatorsEnabled()) {
            switchPill.animate().alpha(0f).setDuration(200)
                .withEndAction { switchPill.visibility = View.GONE }
                .start()
        } else {
            switchPill.visibility = View.GONE
        }
    }
    private lateinit var controls: LinearLayout
    private lateinit var controlsScroller: View
    /** True while the blue "DexCast controls" pill's panel (screen buttons + mixer section) is open. */
    private var panelOpen = false
    private lateinit var statusText: TextView
    private lateinit var hostsBox: LinearLayout
    private lateinit var ipField: EditText
    private lateinit var codeField: EditText
    private lateinit var usbBox: CheckBox
    private lateinit var connectButton: Button
    private lateinit var cancelButton: Button
    private val screenButtons = ArrayList<Button>()

    private var discovery: Discovery? = null
    private var discoveredHosts: List<Pair<String, String>>? = null
    private val showEmptyMacSearch = Runnable {
        if (discoveredHosts == null) showHosts(emptyList())
    }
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
    private var showStats = false
    private lateinit var statsButton: Button

    // ---- v5
    private val prefs by lazy { getSharedPreferences("dexcast", MODE_PRIVATE) }
    private lateinit var dock: LinearLayout
    private lateinit var panelColumn: LinearLayout
    private lateinit var handle: TextView
    private lateinit var autoBox: CheckBox
    private var modeButton: Button? = null
    private var soundButton: Button? = null
    private var qualityButton: Button? = null
    private var touchButton: Button? = null
    private var recButton: Button? = null
    @Volatile private var macFeatures: Set<String> = emptySet()
    private var macMode: String? = null
    /** Touch on the picture controls the Mac (v5) instead of the viewer gestures. */
    private var touchControl = true
    /** null = Auto. */
    private var quality: QualityPreset? = null
    @Volatile private var recorder: ClipRecorder? = null
    @Volatile private var recStream = 0
    /** A v4 Mac refuses hello proto 4: fall back to 3 for this connection target. */
    private var legacyProto = false
    private lateinit var mapper: MacTouchMapper
    private var touchSlot = 0
    private var lastLost = 0

    private val reconnect = ReconnectPolicy()
    private var lastTarget: Target? = null
    private var reconnectPending = false
    /** Set in onPause when we were mirroring (or retrying), so onResume picks the session back up. */
    private var resumeTarget: Target? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        preferHighestRefreshRate()
        preferMixerOpen = intent?.getBooleanExtra(EXTRA_OPEN_MIXER, false) == true
        showStats = prefs.getBoolean("operatorStatsVisible", false)
        buildUi()
        setContentView(root)
        discovery = Discovery(this, onStatus = { message ->
            if (message.isNotEmpty() && conn == null) statusText.text = message
        }) { hosts -> showHosts(hosts) }
        mapper = MacTouchMapper(slopPx = dp(12).toFloat(), swipeMinPx = dp(110).toFloat())
        touchControl = prefs.getBoolean("touchControl", true)
        quality = QualityPreset.parse(prefs.getString("quality", "auto"))
        Control.macAudio = prefs.getBoolean("sound", true)
        // v5 wake-and-connect: opening the app reconnects to the last Mac (and wakes it).
        if (savedInstanceState == null && autoBox.isChecked) autoConnect()
    }

    private fun autoConnect() {
        val ip = prefs.getString("ip", "")?.trim().orEmpty()
        val usb = prefs.getBoolean("usb", false)
        if (ip.isEmpty() && !usb) return
        val hasCredential = !prefs.getString("hostToken", null).isNullOrEmpty() || HostAddress.validPairCode(prefs.getString("code", "") ?: "")
        if (!hasCredential) return
        sendWakeOnLan()
        statusText.text = "Waking and connecting to the Mac…"
        main.postDelayed({ if (conn == null && !reconnectPending) connect(ip) }, 300)
    }

    /** Best effort: wakes a sleeping Mac with "Wake for network access" on. Needs the MAC from a past welcome. */
    private fun sendWakeOnLan() {
        val mac = WakeOnLan.parseMac(prefs.getString("hostMac", null)) ?: return
        val ip = prefs.getString("ip", "")?.trim().orEmpty()
        Thread {
            try {
                java.net.DatagramSocket().use { s ->
                    s.broadcast = true
                    val pkt = WakeOnLan.magicPacket(mac)
                    val targets = mutableListOf("255.255.255.255")
                    HostAddress.parse(ip)?.first?.let { h -> h.substringBeforeLast('.', "").takeIf { it.isNotEmpty() }?.let { targets += "$it.255" } }
                    for (t in targets) for (port in intArrayOf(9, 7)) {
                        try { s.send(java.net.DatagramPacket(pkt, pkt.size, java.net.InetAddress.getByName(t), port)) } catch (_: Exception) {}
                    }
                }
            } catch (_: Exception) {}
        }.apply { isDaemon = true }.start()
    }

    override fun onResume() {
        super.onResume()
        startMacSearch()
        goImmersive()
        resumeTarget?.let { t ->
            resumeTarget = null
            reconnect.onConnected()   // we had a session: keep retrying until it comes back
            statusText.text = "Reconnecting to ${t.host}…"
            startPreferred(t)
        }
    }

    override fun onPause() {
        super.onPause()
        main.removeCallbacks(showEmptyMacSearch)
        main.removeCallbacks(hidePill)
        switchPill.animate().cancel()
        switchPill.visibility = View.GONE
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
    private fun button(text: String, onClick: () -> Unit) = StudioPressButton(this).apply {
        this.text = text
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 22f)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        setTextColor(Color.WHITE)
        useGlass()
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

        videoGestures = GestureDetector(this, object : GestureDetector.SimpleOnGestureListener() {
            override fun onSingleTapConfirmed(e: MotionEvent): Boolean { toggleControls(); return true }
            override fun onDoubleTap(e: MotionEvent): Boolean { setBoth(!both); return true }
            override fun onFling(e1: MotionEvent?, e2: MotionEvent, vx: Float, vy: Float): Boolean {
                if (abs(vx) > abs(vy) && abs(vx) > 800) { flipScreen(); return true }
                return false
            }
        })
        videoRow.setOnTouchListener { _, ev ->
            if (controllingMac()) onControlTouch(ev) else onVideoTouch(ev, videoGestures)
            true
        }
        videoRow.setOnGenericMotionListener { _, ev -> onPenHover(ev) }

        overlay = TextView(this).apply {
            setTextColor(Color.rgb(150, 255, 180))
            setBackgroundColor(Color.argb(170, 0, 0, 0))
            typeface = Typeface.MONOSPACE
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            visibility = View.GONE
        }
        root.addView(overlay, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.START).apply { setMargins(dp(16), dp(16), 0, 0) })

        switchPill = TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            background = rounded(Color.argb(205, 16, 16, 20))
            setPadding(dp(22), dp(12), dp(22), dp(12))
            gravity = Gravity.CENTER
            visibility = View.GONE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        root.addView(switchPill, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply { setMargins(0, dp(24), 0, 0) })

        controls = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(dp(10), dp(8), dp(2), dp(8))
        }
        val b0 = tool("MacBook screen") { setBoth(false); selectScreen(0) }
        val b1 = tool("External monitor") { setBoth(false); selectScreen(1) }
        val bb = tool("Both") { setBoth(true) }
        screenButtons += listOf(b0, b1, bb)
        for (b in screenButtons) controls.addView(b, spaced(b, 8))
        modeButton = tool("Extend") { toggleExtend() }
        soundButton = tool("Sound on") { toggleSound() }
        qualityButton = tool("Quality: Auto") { cycleQuality() }
        touchButton = tool("Touch: Control") { toggleTouch() }
        recButton = tool("● Record") { toggleRecording() }
        for (b in listOf(modeButton!!, soundButton!!, qualityButton!!, touchButton!!, recButton!!)) controls.addView(b, spaced(b, 8))
        val bd = tool("Disconnect") { userDisconnect() }.apply { useGlass(danger = true) }
        controls.addView(bd, spaced(bd, 8))
        statsButton = tool("Show statistics") {
            showStats = !showStats
            prefs.edit().putBoolean("operatorStatsVisible", showStats).apply()
            overlay.visibility = if (showStats) View.VISIBLE else View.GONE
            updateStatsButton()
        }
        updateStatsButton()
        val scroller = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            background = rounded(Color.argb(215, 16, 16, 20))
            addView(controls)
            visibility = View.GONE
        }
        // v5 quick toolbar: a small pill that floats over the picture. Tap = show/hide the buttons, drag = move it.
        handle = StudioPressButton(this).apply {
            text = "DexCast controls"
            isAllCaps = false
            stateListAnimator = null
            contentDescription = "Open DexCast controls"
            isFocusable = true
            setOnClickListener { toggleControls() }
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            useGlass()
            setPadding(dp(20), dp(10), dp(20), dp(10))
            minHeight = dp(48)
            gravity = Gravity.CENTER
        }
        controlsScroller = scroller
        panelBody = MaxHeightScrollView(this).apply {
            isVerticalScrollBarEnabled = false
            visibility = View.GONE
            addView(LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.VERTICAL
                gravity = Gravity.CENTER_HORIZONTAL
                addView(statsButton, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
                addView(scroller, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            }.also { panelColumn = it })
        }
        dock = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            addView(handle, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(6) })
            addView(panelBody, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            visibility = View.GONE
            // Keep the whole panel (including the mixer section) on screen whenever its size changes.
            addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ -> keepDockOnScreen() }
        }
        attachDrag()
        root.addView(dock, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.START))

        connectPanel = ScrollView(this).apply { fitsSystemWindows = true }
        val form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(24), dp(28), dp(24), dp(28)) }
        form.addView(label(if (preferMixerOpen) "Webcam Mixer" else "View my Mac", 34f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        form.addView(label(if (preferMixerOpen) "Connect to your MacBook to switch cameras, layouts, scenes, and privacy." else "Start Cast to Tablet on the Mac. Then choose it here.", 20f, Color.rgb(215, 215, 215))
            .apply { setPadding(0, dp(8), 0, dp(16)) })
        form.addView(label("Macs on this Wi-Fi", 22f))
        hostsBox = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, dp(8), 0, dp(12))
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        form.addView(hostsBox)
        form.addView(tool("Search again") {
            discovery?.stop()
            if (conn == null) statusText.text = ""
            startMacSearch()
        }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            .apply { bottomMargin = dp(20) })
        val prefs = getSharedPreferences("dexcast", MODE_PRIVATE)
        ipField = field("Example: 10.0.0.42", prefs.getString("ip", ""), InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI)
        codeField = field("6-digit code on the Mac",
            if (prefs.contains("hostToken")) "" else prefs.getString("code", ""), InputType.TYPE_CLASS_NUMBER)
        codeField.setSingleLine(true)
        codeField.filters = arrayOf(android.text.InputFilter.LengthFilter(6))
        usbBox = CheckBox(this).apply {
            text = "USB cable (after \"Use USB cable\" on the Mac)"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setTextColor(Color.WHITE)
            minHeight = dp(64)
            isChecked = prefs.getBoolean("usb", false)
        }
        autoBox = CheckBox(this).apply {
            text = "Connect when View my Mac opens"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            setTextColor(Color.WHITE)
            minHeight = dp(64)
            isChecked = prefs.getBoolean("autoConnect", true)
            setOnCheckedChangeListener { _, on -> prefs.edit().putBoolean("autoConnect", on).apply() }
        }
        val fieldLp = { LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(14) } }
        val checkboxTint = ColorStateList(
            arrayOf(intArrayOf(android.R.attr.state_checked), intArrayOf()),
            intArrayOf(Color.rgb(119, 169, 255), Color.rgb(168, 180, 198)),
        )
        usbBox.buttonTintList = checkboxTint
        autoBox.buttonTintList = checkboxTint
        fun setupField(title: String, field: EditText) {
            field.id = View.generateViewId()
            form.addView(label(title, 18f).apply {
                labelFor = field.id
                setPadding(0, 0, 0, dp(4))
            })
            form.addView(field, fieldLp())
        }
        setupField("Mac address", ipField)
        setupField("Pairing code", codeField)
        val actions = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        connectButton = button("Connect") { connect(ipField.text.toString()) }.apply { background = rounded(ACCENT); minWidth = dp(120) }
        cancelButton = button("Stop trying") { userDisconnect() }.apply { background = rounded(DANGER); visibility = View.GONE }
        actions.addView(connectButton, spaced(connectButton, bottom = 8))
        actions.addView(cancelButton, spaced(cancelButton))
        form.addView(actions)
        statusText = label("", 20f, Color.rgb(255, 200, 110)).apply {
            setPadding(0, dp(16), 0, 0)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        form.addView(statusText)
        form.addView(usbBox, fieldLp())
        form.addView(autoBox, fieldLp())
        form.addView(label("While viewing, tap the DexCast pill to open or close controls. Swipe with four fingers toward the other monitor to switch screens.", 18f, Color.rgb(190, 190, 190))
            .apply { setPadding(0, dp(24), 0, dp(12)) })
        form.addView(tool("Share this screen to my Mac") { startActivity(android.content.Intent(this, ShareActivity::class.java)) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(8) })
        form.addView(tool("Phone ↔ Tablet") { startActivity(android.content.Intent(this, PeerActivity::class.java)) })
        connectPanel.addView(BigUi(this).centeredSetup(form))
        buildMixerStrip()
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

    private fun buildMixerStrip() {
        fun control(title: String, help: String, action: () -> Unit): Button = button(title, action).apply {
            minHeight = dp(48); minimumHeight = dp(48)
            minWidth = dp(48); minimumWidth = dp(48)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            setPadding(dp(12), dp(4), dp(12), dp(4))
            tooltipText = help
        }
        // v0.9.7: mixer controls are a section of the draggable blue DexCast controls panel.
        mixerSection = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL
            visibility = View.GONE
            setPadding(dp(8), dp(6), dp(8), dp(8))
            background = rounded(Color.argb(215, 16, 16, 20))
        }
        mixerOutputStatus = TextView(this).apply {
            textSize = 18f
            setTextColor(BigUi.STUDIO_MUTED)
            setPadding(dp(12), dp(8), dp(12), dp(8))
            maxWidth = dp(320)
            background = BigUi(this@MainActivity).studioSurface()
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        mixerCommandStatus = TextView(this).apply {
            textSize = 16f
            setTextColor(BigUi.STUDIO_MUTED)
            setPadding(dp(12), dp(2), dp(12), dp(4))
            maxWidth = dp(320)
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
        }
        mixerSection.addView(label("Webcam mixer", 16f, Color.rgb(150, 190, 255)).apply {
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            setPadding(dp(12), dp(2), dp(12), 0)
        })
        mixerSection.addView(mixerOutputStatus)
        mixerSection.addView(mixerCommandStatus)
        mixerButtons = android.widget.HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            addView(LinearLayout(this@MainActivity).apply {
                orientation = LinearLayout.HORIZONTAL
                mixerLayout = control("Layout", "Pick the webcam layout") { pickMixerLayout() }
                mixerMain = control("Main tile", "Pick the main camera") { pickMixerSlot(mixerMain, true) }
                mixerHide = control("Show or hide", "Show or hide a camera tile") { pickMixerSlot(mixerHide, false) }
                mixerOutput = control("Pause Zoom", "Pause or resume the picture sent to Zoom") {
                    mixerState?.zoomOutput?.let { sendMixer(MixerCommand("setZoomOutput", enabled = !it)) }
                }
                // C14: Privacy is reachable from the deck. The button shows the state the Mac reports, not the tap.
                mixerPrivacy = control("Privacy", "Hide all cameras from the call at once") {
                    mixerState?.privacy?.let { sendMixer(MixerCommand("setPrivacy", enabled = !it)) }
                }
                mixerScenes = control("Scenes", "Switch to a saved scene") { pickMixerScene() }
                mixerMarker = control("Marker", "Mark this moment in the Mac's recording") {
                    sendMixer(MixerCommand("addMarker"))
                }
                listOf(mixerPrivacy, mixerScenes, mixerLayout, mixerMain, mixerHide, mixerOutput, mixerMarker).forEach {
                    addView(it, spaced(it, 6))
                }
            })
        }
        mixerSection.addView(mixerButtons)
        panelColumn.addView(mixerSection, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(6) })
    }

    private fun renderMixerStrip() {
        val state = mixerState
        mixerSection.visibility = if (DockPanelLogic.showMixerSection(state != null, panelOpen)) View.VISIBLE else View.GONE
        mixerButtons.visibility = if (state != null) View.VISIBLE else View.GONE
        val status = state?.let { StudioPresentation.output(it.privacy, it.zoomOutput, it.preview, it.output, it.recording) }.orEmpty()
        if (mixerOutputStatus.text.toString() != status) mixerOutputStatus.text = status
        if (state == null) { pendingAck = null; mixerReceipt = "" }
        else if (pendingAck != null && state.ack == pendingAck) {
            pendingAck = null
            mixerReceipt = "Confirmed by the Mac"
        }
        if (mixerCommandStatus.text.toString() != mixerReceipt) mixerCommandStatus.text = mixerReceipt
        mixerCommandStatus.visibility = if (mixerReceipt.isNotEmpty()) View.VISIBLE else View.GONE
        fitPanelBody()
        mixerMain.isEnabled = state?.layout in MixerControl.mainLayouts && !state?.slots.isNullOrEmpty()
        mixerHide.isEnabled = !state?.slots.isNullOrEmpty()
        mixerOutput.isEnabled = state?.zoomOutput != null
        mixerOutput.text = if (state?.zoomOutput == false) "Resume Zoom" else "Pause Zoom"
        mixerOutput.contentDescription = mixerOutput.text
        mixerScenes.isEnabled = !state?.scenes.isNullOrEmpty()
        mixerScenes.text = state?.scenes?.firstOrNull { it.id == state.liveScene }?.let { "Scene: ${it.name}" } ?: "Scenes"
        mixerScenes.contentDescription = if (mixerScenes.isEnabled) mixerScenes.text else "Scenes: none saved on the Mac yet"
        mixerMarker.isEnabled = state?.recording == true
        mixerMarker.contentDescription = if (state?.recording == true) "Add a marker to the recording" else "Marker: the Mac isn't recording"
        mixerPrivacy.isEnabled = state?.privacy != null
        mixerPrivacy.text = if (state?.privacy == true) "Privacy on · Show cameras" else "Privacy"
        mixerPrivacy.contentDescription = if (state?.privacy == true) "Privacy is on. Tap to show cameras again." else "Privacy: hide all cameras"
        mixerPrivacy.setTextColor(if (state?.privacy == true) android.graphics.Color.rgb(255, 120, 120) else mixerLayout.currentTextColor)
    }

    private fun sendMixer(command: MixerCommand) {
        val connection = conn ?: return
        if (!connection.has(MixerControl.FEATURE)) return
        val id = "d${++ackCounter}"
        pendingAck = id
        mixerReceipt = "Waiting for the Mac"
        renderMixerStrip()
        connection.sendIf(MixerControl.FEATURE, MixerControl.command(command.copy(id = id)))
        main.postDelayed({
            if (pendingAck == id && conn === connection) {
                pendingAck = null
                mixerReceipt = "Mac didn’t confirm. Check the output before retrying."
                renderMixerStrip()
            }
        }, 3_000L)
    }

    private fun pickMixerScene() {
        val state = mixerState ?: return
        val popup = android.widget.PopupMenu(this, mixerScenes)
        for (s in state.scenes) {
            popup.menu.add(s.name).apply {
                isCheckable = true
                isChecked = s.id == state.liveScene
                setOnMenuItemClickListener { sendMixer(MixerCommand("recallScene", scene = s.id)); true }
            }
        }
        if (state.preview) popup.menu.add("Studio Mode is on: scenes go to the draft until Go Live on the Mac").isEnabled = false
        popup.show()
    }

    private fun pickMixerLayout() {
        val popup = android.widget.PopupMenu(this, mixerLayout)
        for ((id, title) in MixerControl.layouts) {
            popup.menu.add(1, android.view.Menu.NONE, android.view.Menu.NONE, title).apply {
                isCheckable = true
                isChecked = mixerState?.layout == id
                setOnMenuItemClickListener { sendMixer(MixerCommand("setLayout", layout = id)); true }
            }
        }
        popup.show()
    }

    private fun pickMixerSlot(anchor: Button, main: Boolean) {
        val state = mixerState ?: return
        val popup = android.widget.PopupMenu(this, anchor)
        for (slot in state.slots) {
            val label = ('A' + slot.index) + "  " + slot.name
            val title = if (main) label else (if (slot.hidden) "Show " else "Hide ") + label
            popup.menu.add(title).apply {
                if (main) { isCheckable = true; isChecked = slot.index == state.program }
                setOnMenuItemClickListener {
                    sendMixer(MixerCommand(if (main) "makeMain" else "toggleHide", slot = slot.index)); true
                }
            }
        }
        popup.show()
    }

    private fun startMacSearch() {
        main.removeCallbacks(showEmptyMacSearch)
        discoveredHosts = null
        hostsBox.removeAllViews()
        hostsBox.addView(label("Searching for Macs…", 20f, BigUi.SOFT))
        main.postDelayed(showEmptyMacSearch, 4_000)
        discovery?.start()
    }

    private fun showHosts(hosts: List<Pair<String, String>>) {
        main.removeCallbacks(showEmptyMacSearch)
        if (hosts == discoveredHosts) return
        discoveredHosts = hosts
        hostsBox.removeAllViews()
        if (hosts.isEmpty()) {
            hostsBox.addView(label(
                "No Mac found yet. Start Cast to Tablet on the Mac, then search again or enter its address.",
                20f, BigUi.SOFT,
            ))
        }
        for ((name, addr) in hosts) {
            val b = button("$name  ($addr)") {
                val remembered = prefs.getString("ip", "") == addr && hostToken() != null
                ipField.setText(addr)
                if (remembered || HostAddress.validPairCode(codeField.text.toString().trim())) connect(addr)
                else {
                    statusText.text = "Enter the 6-digit code shown in DexCast on the Mac."
                    codeField.requestFocus()
                }
            }
            hostsBox.addView(b, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { bottomMargin = dp(10) })
        }
    }

    private fun updateStatsButton() {
        statsButton.text = if (showStats) "Hide statistics" else "Show statistics"
        statsButton.isSelected = showStats
    }

    private fun toggleControls() = setPanelOpen(!panelOpen)

    private fun setPanelOpen(open: Boolean) {
        panelOpen = open
        panelBody.visibility = if (open) View.VISIBLE else View.GONE
        updateDockLabel()
        if (::mixerSection.isInitialized) renderMixerStrip() else fitPanelBody()
    }

    private fun updateDockLabel() {
        val recording = recorder != null
        handle.text = if (recording) "DexCast controls · Recording" else "DexCast controls"
        val action = if (panelOpen) "Close DexCast controls" else "Open DexCast controls"
        handle.contentDescription = if (recording) "$action. Recording." else action
    }

    /** Cap the open panel's height to the screen so it scrolls instead of running off the bottom. */
    private fun fitPanelBody() {
        if (!::panelBody.isInitialized || root.height <= 0) return
        val cap = DockPanelLogic.bodyMaxHeight(root.height, handle.height, dp(6), dp(8))
        if (panelBody.maxHeightPx != cap) { panelBody.maxHeightPx = cap; panelBody.requestLayout() }
        dock.post { keepDockOnScreen() }
    }

    /** Nudge the draggable panel back inside the screen (e.g. after it grows with the mixer controls). */
    private fun keepDockOnScreen() {
        if (dock.visibility != View.VISIBLE || root.width <= 0 || root.height <= 0) return
        val nx = DockPanelLogic.clamp(dock.x, root.width.toFloat(), dock.width.toFloat())
        val ny = DockPanelLogic.clamp(dock.y, root.height.toFloat(), dock.height.toFloat())
        if (nx != dock.x) dock.x = nx
        if (ny != dock.y) dock.y = ny
    }

    @Suppress("DEPRECATION")
    private fun goImmersive() {
        if (welcome == null) {
            if (Build.VERSION.SDK_INT >= 30) window.insetsController?.show(WindowInsets.Type.systemBars())
            else window.decorView.systemUiVisibility = 0
            return
        }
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
        val previous = prefs.getString("ip", "")
        val routeChanged = input.trim() != previous || usb != prefs.getBoolean("usb", false)
        val hasToken = !routeChanged && hostToken() != null
        if (!HostAddress.validPairCode(code) && !hasToken) { statusText.text = "Enter the 6-digit code from DexCast on the Mac."; return }
        val parsed = if (usb) "127.0.0.1" to (HostAddress.parse(input)?.second ?: Wire.DEFAULT_CONTROL_PORT) else HostAddress.parse(input)
        if (parsed == null) { statusText.text = "Pick a Mac above or type its IP address (like 10.0.0.42)."; return }
        if (routeChanged) prefs.edit().remove("hostToken").remove("hostMac").apply()
        prefs.edit().putString("ip", input.trim()).putString("code", code).putBoolean("usb", usb).apply()
        cancelReconnect()
        reconnect.reset()
        legacyProto = false
        both = false; primary = 0       // a fresh connect starts on the MacBook screen
        statusText.text = "Connecting…"
        startPreferred(Target(parsed.first, parsed.second, code, usb))
    }

    private var probeGen = 0

    /**
     * USB first when it is ticked; if the cable or adb reverse isn't there, Wi-Fi instead (the typed address or
     * the one Mac found), so nobody has to untick USB by hand. Wi-Fi targets connect straight away.
     */
    private fun startPreferred(t: Target) {
        if (!t.usb) { startConnection(t); return }
        val gen = ++probeGen
        statusText.text = ConnectRoute.CHECKING_USB
        connectButton.isEnabled = false
        val typed = HostAddress.parse(ipField.text.toString())
        val found = discoveredHosts.orEmpty().mapNotNull { HostAddress.parse(it.second) }
        Thread {
            val ok = ConnectRoute.reachable(ConnectRoute.USB_HOST, t.port)
            main.post {
                if (gen != probeGen || isFinishing || isDestroyed) return@post
                val plan = ConnectRoute.plan(ok, t.port, typed, found)
                if (plan == null) {
                    connectButton.isEnabled = true
                    statusText.text = ConnectRoute.NO_ROUTE
                    return@post
                }
                statusText.text = plan.status
                startConnection(t.copy(host = plan.host, port = plan.port, usb = plan.usb))
            }
        }.apply { isDaemon = true }.start()
    }

    private fun hostToken() = prefs.getString("hostToken", null)?.takeIf { it.isNotEmpty() }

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
            Math.round(refresh), t.usb, ConnListener(gen),
            token = if (t.code.isEmpty()) hostToken() else null,
            proto = if (legacyProto) 3 else Proto14.HELLO_PROTO,
            wake = true, autoQuality = quality == null,
            helloExtras = if (legacyProto) null else org.json.JSONObject()
                .put("features", org.json.JSONArray(listOf(MixerControl.FEATURE)))).also { it.start() }
    }

    /** Closes the current connection without triggering a reconnect. */
    private fun stopConnection(reason: String) {
        probeGen++                     // a USB check still running must not connect afterwards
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
        lastTarget?.let { startPreferred(it) }   // a pulled USB cable falls back to Wi-Fi here too
    }

    private fun cancelReconnect() {
        main.removeCallbacks(reconnectRunnable)
        reconnectPending = false
        cancelButton.visibility = View.GONE
        cancelButton.text = "Stop trying"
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
        override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {
            if (current()) main.post { if (current()) handleTrust(token, mac, mode, features) }
        }
        override fun onAudio(p: AudioPacket) { if (current()) recorder?.audio(p.payload, p.channels, p.sampleRate) }
        override fun onControl(o: org.json.JSONObject) {
            if (o.optString("type") == "sharePending") {
                if (current()) main.post {
                    if (current() && welcome == null) {
                        statusText.text = "Connected. Choose Start Sharing on the Mac."
                        cancelButton.text = "Disconnect"
                        cancelButton.visibility = View.VISIBLE
                    }
                }
                return
            }
            if (current() && MixerControl.isState(o)) main.post {
                if (current() && conn?.has(MixerControl.FEATURE) == true) {
                    mixerState = MixerControl.parseState(o)
                    if (mixerState != null && preferMixerOpen && !autoOpenedMixer) {
                        // "webcam mixer" on the role knob: open the unified blue panel straight to the mixer controls.
                        autoOpenedMixer = true
                        setPanelOpen(true)
                    }
                    renderMixerStrip()
                }
            }
        }
        override fun onRestart(reason: String) { if (current()) main.post { if (current()) statusText.text = reason } }
    }

    private fun handleWelcome(w: Welcome) {
        welcome = w
        reconnect.onConnected()
        cancelButton.visibility = View.GONE
        cancelButton.text = "Stop trying"
        connectButton.isEnabled = true
        connectPanel.visibility = View.GONE
        videoRow.visibility = View.VISIBLE
        overlay.visibility = if (showStats) View.VISIBLE else View.GONE
        dock.visibility = View.VISIBLE
        if (preferMixerOpen) setPanelOpen(true)
        placeDock()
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
        if (w.displays.size > 1 && !swipeTipShown) {
            swipeTipShown = true
            showPill("Tip: swipe with four fingers toward the other screen to switch", 3500)
        }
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
        if (cause == ReconnectPolicy.Cause.REJECTED && reason.startsWith("Unsupported protocol") && !legacyProto) {
            // A v4 Mac: say hello as 1.3 and carry on without the v5 extras.
            legacyProto = true
            lastTarget?.let { startConnection(it) }
            return
        }
        if (cause == ReconnectPolicy.Cause.REJECTED &&
            (reason.equals("unknown device", ignoreCase = true) || reason.startsWith("wrong pairing code", ignoreCase = true))) {
            if (reason.equals("unknown device", ignoreCase = true)) prefs.edit().remove("hostToken").apply()
            prefs.edit().remove("code").apply()
            codeField.setText("")
            reconnect.reset()
            val guidance = if (reason.equals("unknown device", ignoreCase = true)) "Pair with this Mac again." else "That code didn't match."
            showConnectPanel("$guidance Enter the current 6-digit code shown in DexCast on the Mac.")
            codeField.requestFocus()
            return
        }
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
        stopRecording()
        main.removeCallbacks(statsTick)
        releaseDecoder(0); releaseDecoder(1)
        welcome = null
        mixerState = null
        autoOpenedMixer = false
        renderMixerStrip()
        monitorSwipe.onTouch(0, 0f, 0f)
    }

    private fun showConnectPanel(reason: String) {
        if (!reconnectPending && conn == null) wifiLock?.let { if (it.isHeld) it.release() }.also { wifiLock = null }
        videoRow.visibility = View.GONE
        overlay.visibility = View.GONE
        overlay.text = ""
        setPanelOpen(false)
        dock.visibility = View.GONE
        connectPanel.visibility = View.VISIBLE
        goImmersive()
        connectButton.isEnabled = true
        statusText.text = reason
    }

    // ---------------------------------------------------------------- Switching

    // ---------------------------------------------------------------- v8.11 four-finger monitor swipe

    private fun showPill(text: String, ms: Long = 1600) {
        main.removeCallbacks(hidePill)
        switchPill.text = text
        switchPill.contentDescription = text
        switchPill.animate().cancel()
        switchPill.alpha = 1f
        switchPill.visibility = View.VISIBLE
        main.postDelayed(hidePill, ms)
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (welcome != null && ::videoGestures.isInitialized) {
            val wasActive = monitorSwipe.active
            if (onMonitorSwipe(event, videoGestures)) {
                if (!wasActive) {
                    // Cancel a button press if the four fingers first contacted the control strip.
                    val cancel = MotionEvent.obtain(event).apply { action = MotionEvent.ACTION_CANCEL }
                    super.dispatchTouchEvent(cancel)
                    cancel.recycle()
                }
                return true
            }
        }
        return super.dispatchTouchEvent(event)
    }

    /** Returns true while the touch belongs to the four-finger swipe (nothing is sent to the Mac meanwhile). */
    private fun onMonitorSwipe(ev: MotionEvent, gestures: GestureDetector): Boolean {
        val lifting = ev.actionMasked == MotionEvent.ACTION_POINTER_UP || ev.actionMasked == MotionEvent.ACTION_UP
        val down = when (ev.actionMasked) {
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> 0
            else -> if (lifting) ev.pointerCount - 1 else ev.pointerCount
        }
        var cx = 0f; var cy = 0f; var n = 0
        for (i in 0 until ev.pointerCount) {
            if (lifting && i == ev.actionIndex) continue
            cx += ev.getX(i); cy += ev.getY(i); n++
        }
        if (n > 0) { cx /= n; cy /= n }
        val wasActive = monitorSwipe.active
        val dir = monitorSwipe.onTouch(down, cx, cy)
        if (!wasActive && monitorSwipe.active) {
            // Four fingers just landed: cancel whatever 1-, 2- or 3-finger gesture had started, here and on the Mac.
            main.removeCallbacks(longPress)
            if (controllingMac()) sendOuts(mapper.onEvent(A.CANCEL, emptyList(), ev.eventTime))
            else {
                val cancel = MotionEvent.obtain(ev).apply { action = MotionEvent.ACTION_CANCEL }
                gestures.onTouchEvent(cancel); cancel.recycle()
                twoFinger = false; twoHandled = true
            }
        }
        if (dir != null) switchToward(dir)
        return wasActive || monitorSwipe.active
    }

    private fun switchToward(dir: MonitorSwipe.Dir) {
        val w = welcome ?: return
        when (val p = MonitorPicker.pick(primary, dir, w.displays)) {
            is MonitorPicker.Pick.Go -> {
                if (both) setBoth(false)
                selectScreen(p.stream)
                w.displays.firstOrNull { it.stream == p.stream }?.let { showPill("${MonitorPicker.arrow(dir)}  ${MonitorPicker.label(it, w.displays)}") }
            }
            is MonitorPicker.Pick.NoneThatWay -> {
                val cur = w.displays.firstOrNull { it.stream == primary }
                val where = p.otherWay?.let { " · the other screen is ${MonitorPicker.arrow(it)} ${MonitorPicker.word(it)}" } ?: ""
                showPill((cur?.let { MonitorPicker.label(it, w.displays) } ?: "This screen") + where)
            }
            MonitorPicker.Pick.NoOther -> showPill("Only one Mac screen is connected")
        }
    }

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
                    recorder?.let { r -> if (stream == recStream) r.video(f.data, f.keyframe, f.captureUs) }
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
            val snapshot = stats.snapshot(c.clock.lastRttUs, lost, fixed, bytes, mode)
            if (showStats) overlay.text = snapshot + codec +
                (if (quality == null && c.has("autotune")) "\nquality: auto" else "") + (if (recorder != null) "\n● recording" else "")
            // v5 auto-tune: the Mac picks bitrate/fps from what this tablet actually receives.
            val newLost = (lost - lastLost).coerceAtLeast(0); lastLost = lost
            val frames = stats.lastFrames
            val lossPct = if (frames + newLost > 0) 100.0 * newLost / (frames + newLost) else 0.0
            c.sendIf("stats", Control13.stats(stats.lastFps, stats.lastLatencyMs, lossPct))
            main.postDelayed(this, 500)
        }
    }

    // ---------------------------------------------------------------- v5: toolbar, Mac control, recording

    private fun tool(text: String, onClick: () -> Unit) = StudioPressButton(this).apply {
        this.text = text
        isAllCaps = false
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        setTextColor(Color.WHITE)
        useGlass()
        minHeight = dp(60); minimumHeight = dp(60)
        minWidth = dp(96); minimumWidth = dp(96)
        setPadding(dp(16), dp(8), dp(16), dp(8))
        stateListAnimator = null
        setOnClickListener { onClick() }
    }

    private fun attachDrag() {
        var downX = 0f; var downY = 0f; var startX = 0f; var startY = 0f; var dragging = false
        val slop = dp(8)
        handle.setOnTouchListener { _, ev ->
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> { downX = ev.rawX; downY = ev.rawY; startX = dock.x; startY = dock.y; dragging = false }
                MotionEvent.ACTION_MOVE -> {
                    val dx = ev.rawX - downX; val dy = ev.rawY - downY
                    if (!dragging && (abs(dx) > slop || abs(dy) > slop)) dragging = true
                    if (dragging) {
                        dock.x = DockPanelLogic.clamp(startX + dx, root.width.toFloat(), dock.width.toFloat())
                        dock.y = DockPanelLogic.clamp(startY + dy, root.height.toFloat(), dock.height.toFloat())
                    }
                }
                MotionEvent.ACTION_UP -> if (dragging) {
                    prefs.edit().putFloat("dockX", dock.x / root.width.coerceAtLeast(1)).putFloat("dockY", dock.y / root.height.coerceAtLeast(1)).apply()
                } else handle.performClick()
            }
            true
        }
    }

    private fun placeDock() {
        root.post {
            val fx = prefs.getFloat("dockX", -1f); val fy = prefs.getFloat("dockY", -1f)
            dock.x = if (fx >= 0) DockPanelLogic.clamp(fx * root.width, root.width.toFloat(), dock.width.toFloat()) else ((root.width - handle.width) / 2f).coerceAtLeast(0f)
            dock.y = if (fy >= 0) DockPanelLogic.clamp(fy * root.height, root.height.toFloat(), dock.height.toFloat()) else dp(12).toFloat()
            fitPanelBody()
        }
    }

    private fun handleTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {
        macFeatures = features
        macMode = mode
        prefs.edit().apply {
            if (!token.isNullOrEmpty()) {
                putString("hostToken", token)
                remove("code")
            }
            if (mac != null) putString("hostMac", mac)
        }.apply()
        if (!token.isNullOrEmpty()) {
            lastTarget = lastTarget?.copy(code = "")
            codeField.setText("")
        }
        refreshToolbar()
        // A v4 Mac (no autotune) still understands a plain preset.
        val c = conn ?: return
        val q = quality
        if (q != null) c.sendIf("quality", Control13.quality(q))
        if (!Control.macAudio) c.sendIf("audio", Control13.audio(false))
    }

    private fun refreshToolbar() {
        val f = macFeatures
        modeButton?.apply {
            visibility = if ("extend" in f) View.VISIBLE else View.GONE
            text = if (macMode == "extend") "Mode: Extend" else "Mode: Mirror"
        }
        soundButton?.apply { visibility = if ("audio" in f) View.VISIBLE else View.GONE; text = if (Control.macAudio) "Sound on" else "Sound off" }
        qualityButton?.apply {
            visibility = if ("quality" in f || "autotune" in f) View.VISIBLE else View.GONE
            text = "Quality: " + (quality?.label ?: "Auto")
        }
        touchButton?.apply {
            visibility = if ("input" in f) View.VISIBLE else View.GONE
            text = if (touchControl) "Touch: Control" else "Touch: View"
            background = rounded(if (touchControl && "input" in f) ACCENT else BUTTON)
        }
        recButton?.apply {
            text = if (recorder != null) "Stop recording" else "Record"
            (this as? StudioPressButton)?.useGlass(danger = recorder != null)
        }
        updateDockLabel()
    }

    private fun controllingMac() = touchControl && "input" in macFeatures && conn != null

    private fun toggleExtend() {
        val c = conn ?: return
        if (!c.has("extend")) return
        val extend = macMode != "extend"
        statusText.text = if (extend) "Switching to Extend…" else "Switching to Mirror…"
        c.sendIf("extend", Control14.displayMode(extend))
        Toast.makeText(this, if (extend) "Extending the Mac desktop to this tablet…" else "Back to mirroring…", Toast.LENGTH_SHORT).show()
    }

    private fun toggleSound() {
        Control.macAudio = !Control.macAudio
        prefs.edit().putBoolean("sound", Control.macAudio).apply()
        conn?.sendIf("audio", Control13.audio(Control.macAudio))
        refreshToolbar()
    }

    private fun cycleQuality() {
        quality = when (quality) { null -> QualityPreset.SHARP; QualityPreset.SHARP -> QualityPreset.BALANCED; QualityPreset.BALANCED -> QualityPreset.FAST; QualityPreset.FAST -> null }
        prefs.edit().putString("quality", quality?.wire ?: "auto").apply()
        val c = conn
        if (c != null) {
            val q = quality
            if (q != null) c.sendIf("quality", Control13.quality(q))
            else if (c.has("autotune")) c.sendRaw(Control14.autoQuality(QualityPreset.BALANCED))
            else c.sendIf("quality", Control13.quality(QualityPreset.BALANCED))
        }
        refreshToolbar()
    }

    private fun toggleTouch() {
        touchControl = !touchControl
        prefs.edit().putBoolean("touchControl", touchControl).apply()
        refreshToolbar()
    }

    private fun toggleRecording() { if (recorder != null) stopRecording() else startRecording() }

    private fun startRecording() {
        val w = welcome ?: return
        val stream = streamForSlot(0).coerceAtLeast(0)
        val d = w.displays.firstOrNull { it.stream == stream } ?: return
        val r = ClipRecorder(this, w.codec, d.width, d.height, Control.macAudio, "Mac")
        if (!r.open()) { Toast.makeText(this, "Couldn't start recording (storage unavailable)", Toast.LENGTH_LONG).show(); return }
        recStream = stream
        recorder = r
        conn?.requestKeyframe(stream)
        refreshToolbar()
        Toast.makeText(this, "Recording to Movies/DexCast", Toast.LENGTH_SHORT).show()
    }

    private fun stopRecording() {
        val r = recorder ?: return
        recorder = null
        refreshToolbar()
        Thread {
            val name = r.finish()
            main.post {
                refreshToolbar()
                Toast.makeText(this, name?.let { "Saved Movies/DexCast/$it" } ?: "Nothing recorded", Toast.LENGTH_LONG).show()
            }
        }.start()
    }

    /** Which slot (left/right picture) a screen point is over. */
    private fun slotAt(rawX: Float): Int {
        if (!both) return 0
        val loc = IntArray(2)
        slots[1]!!.getLocationOnScreen(loc)
        return if (rawX >= loc[0]) 1 else 0
    }

    private fun normalized(slot: Int, rawX: Float, rawY: Float): Pair<Double, Double> {
        val sv = surfaces[slot]!!
        val loc = IntArray(2)
        sv.getLocationOnScreen(loc)
        val x = ((rawX - loc[0]) / sv.width.coerceAtLeast(1)).toDouble().coerceIn(0.0, 1.0)
        val y = ((rawY - loc[1]) / sv.height.coerceAtLeast(1)).toDouble().coerceIn(0.0, 1.0)
        return x to y
    }

    private fun pointers(ev: MotionEvent, skip: Int): List<MacTouchMapper.P> {
        val out = ArrayList<MacTouchMapper.P>()
        for (i in 0 until ev.pointerCount) {
            if (i == skip) continue
            val rx = ev.getRawX(i); val ry = ev.getRawY(i)
            val (x, y) = normalized(touchSlot, rx, ry)
            out += MacTouchMapper.P(x, y, rx, ry)
        }
        return out
    }

    private val longPress = Runnable { sendOuts(mapper.onTick(android.os.SystemClock.uptimeMillis())) }

    private fun onControlTouch(ev: MotionEvent) {
        if (ev.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS && conn?.has("pen") == true) { onPen(ev); return }
        val (action, skip) = when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> { touchSlot = slotAt(ev.rawX); A.DOWN to -1 }
            MotionEvent.ACTION_MOVE -> A.MOVE to -1
            MotionEvent.ACTION_UP -> A.UP to ev.actionIndex
            MotionEvent.ACTION_CANCEL -> A.CANCEL to -1
            MotionEvent.ACTION_POINTER_DOWN -> A.POINTER_DOWN to -1
            MotionEvent.ACTION_POINTER_UP -> A.POINTER_UP to ev.actionIndex
            else -> return
        }
        val ps = if (action == A.UP || action == A.CANCEL) emptyList() else pointers(ev, skip)
        if (action == A.DOWN) { main.removeCallbacks(longPress); main.postDelayed(longPress, 560) }
        if (action != A.MOVE || ev.pointerCount > 1) if (action != A.DOWN) main.removeCallbacks(longPress)
        sendOuts(mapper.onEvent(action, ps, ev.eventTime))
    }

    private fun sendOuts(outs: List<MacTouchMapper.Out>) {
        val c = conn ?: return
        val stream = streamForSlot(touchSlot).coerceAtLeast(0)
        for (o in outs) when (o) {
            is MacTouchMapper.Out.Mouse -> {
                if (o.phase == "down" || o.phase == "up") main.removeCallbacks(longPress)
                c.sendIf("input", Control14.mouse(o.phase, o.x, o.y, stream, o.button))
            }
            is MacTouchMapper.Out.Wheel -> c.sendIf("input", Control14.wheel(o.x, o.y, stream, o.dx, o.dy))
            is MacTouchMapper.Out.Zoom -> c.sendIf("gestures", Control14.zoom(o.phase, o.scale))
            is MacTouchMapper.Out.Swipe -> c.sendIf("gestures", Control14.swipe(o.dir))
        }
    }

    private fun penMessage(ev: MotionEvent, phase: String, slot: Int) {
        val c = conn ?: return
        val (x, y) = normalized(slot, ev.rawX, ev.rawY)
        val (tx, ty, rot) = PenMath.tilt(ev.getAxisValue(MotionEvent.AXIS_TILT), ev.getAxisValue(MotionEvent.AXIS_ORIENTATION))
        val barrel = ev.buttonState and (MotionEvent.BUTTON_STYLUS_PRIMARY or MotionEvent.BUTTON_SECONDARY) != 0
        val pressure = if (phase == "down" || phase == "move") PenMath.pressure(ev.pressure) else 0.0
        c.sendIf("pen", Control14.pen(phase, x, y, streamForSlot(slot).coerceAtLeast(0), pressure, tx, ty, rot, barrel))
    }

    private fun onPen(ev: MotionEvent) {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> { touchSlot = slotAt(ev.rawX); penMessage(ev, "down", touchSlot) }
            MotionEvent.ACTION_MOVE -> penMessage(ev, "move", touchSlot)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> penMessage(ev, "up", touchSlot)
        }
    }

    /** S Pen hovering above the glass moves the Mac pointer without clicking. */
    private fun onPenHover(ev: MotionEvent): Boolean {
        if (!controllingMac() || conn?.has("pen") != true) return false
        if (ev.getToolType(0) != MotionEvent.TOOL_TYPE_STYLUS) return false
        val slot = slotAt(ev.rawX)
        when (ev.actionMasked) {
            MotionEvent.ACTION_HOVER_ENTER -> penMessage(ev, "enter", slot)
            MotionEvent.ACTION_HOVER_MOVE -> penMessage(ev, "hover", slot)
            MotionEvent.ACTION_HOVER_EXIT -> penMessage(ev, "leave", slot)
            else -> return false
        }
        return true
    }

    companion object {
        const val EXTRA_OPEN_MIXER = "open_mixer"
        private val BUTTON = Color.rgb(48, 52, 64)
        private val ACCENT = Color.rgb(37, 99, 235)
        private val DANGER = Color.rgb(170, 40, 50)
    }
}
