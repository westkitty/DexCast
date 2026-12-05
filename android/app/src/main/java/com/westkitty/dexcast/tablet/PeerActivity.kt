package com.westkitty.dexcast.tablet

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import org.json.JSONObject

/**
 * DexCast v6 "Phone and tablet": cast this screen to the other Android device, or watch it.
 * Sender = the existing ShareService/ShareServer. Receiver = the existing HostConnection + VideoDecoder.
 * One big button per screen; big text.
 */
class PeerActivity : Activity() {
    private enum class Screen { HOME, CODE, VIEWING, LOST }
    private data class Source(val id: String, val name: String, val host: String, val port: Int)

    private val main = Handler(Looper.getMainLooper())
    private val prefs by lazy { getSharedPreferences(PREFS, MODE_PRIVATE) }
    private lateinit var myId: String
    private val myName: String get() = Build.MODEL ?: "Android"
    private val kind: String get() = if (resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"

    // ---- views
    private lateinit var root: FrameLayout
    private lateinit var panel: ScrollView
    private lateinit var form: LinearLayout
    private lateinit var videoBox: LinearLayout
    private lateinit var surface: AspectSurfaceView
    private lateinit var toolbarNote: TextView
    private var touchButton: Button? = null
    private var soundButton: Button? = null
    private val keyButtons = ArrayList<Button>()
    private var screen = Screen.HOME
    private var codeField: EditText? = null

    // ---- sender state
    private var nsd: PeerNsd? = null
    private var peers: List<PeerDevice> = emptyList()
    private var targetId: String? = null
    private var pendingInvite = false
    private var inviting = false
    private var lastReply: PeerReply? = null
    private var senderNote = ""

    // ---- receiver state
    private var link: PeerLinkServer? = null
    private var linkNote = ""
    @Volatile private var source: Source? = null
    private var conn: HostConnection? = null
    @Volatile private var connGen = 0
    private var welcome: Welcome? = null
    private var videoW = 0
    private var videoH = 0
    private val reassembler = Reassembler(0)
    @Volatile private var decoder: VideoDecoder? = null
    private var surfaceReady = false
    private val reconnect = ReconnectPolicy()
    private var lostReason = ""
    private var codeNote = ""
    private val touch = PeerTouchMapper()
    @Volatile private var remoteControlOn = false
    private var localTouch = true
    private var lastKeyframeAsk = 0L
    @Volatile private var framesDelivered = 0
    private var lastLost = 0
    private var wifiLock: WifiManager.WifiLock? = null
    private var savedMacAudio = true

    private val tick = object : Runnable {
        override fun run() {
            if (pendingInvite && ShareService.running && target() != null) { pendingInvite = false; sendInvite() }
            if (screen == Screen.HOME) render()
            main.postDelayed(this, 1000)
        }
    }

    // ------------------------------------------------------------------ lifecycle

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        myId = prefs.getString("myId", null)?.takeIf { PeerId.isValid(it) } ?: PeerId.generate().also { prefs.edit().putString("myId", it).apply() }
        localTouch = prefs.getBoolean("touch", true)
        savedMacAudio = Control.macAudio
        Control.macAudio = prefs.getBoolean("sound", true)
        root = FrameLayout(this).apply { setBackgroundColor(BG) }
        panel = ScrollView(this)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(dp(28), dp(28), dp(28), dp(28)) }
        panel.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(panel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        buildVideo()
        setContentView(root)
        render()
    }

    override fun onStart() {
        super.onStart()
        val l = PeerLinkServer({ inv, addr -> onInvite(inv, addr.hostAddress ?: "") })
        linkNote = try { l.start(); link = l; "" } catch (e: Exception) {
            "This $kind can't receive right now (port ${PeerDefaults.INVITE_PORT} is busy). Close other DexCast windows and reopen this one."
        }
        nsd = PeerNsd(this, myId, myName) { list -> peers = list; if (screen == Screen.HOME) render() }.also { it.start(PeerDefaults.INVITE_PORT) }
        main.post(tick)
    }

    override fun onResume() {
        super.onResume()
        // Coming back from Accessibility settings: tell a watching device whether touch works now.
        if (ShareService.running) Thread { ShareService.sendPeerControlStatus() }.start()
        render()
    }

    /** v7 B: clipboard sync happens when DexCast is in front (Android 10+ blocks background clipboard reads). */
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) PeerExtras.syncOnFocus(this)
    }

    /** v7 B: the extra features, as small buttons under the main one. */
    private fun addExtrasButtons() {
        val other = PeerExtras.connectedTo
        if (other != null) {
            form.addView(smallButton("📋 Send clipboard to $other") {
                android.widget.Toast.makeText(this, PeerExtras.sendClipboardNow(this), android.widget.Toast.LENGTH_SHORT).show()
            }, full())
            form.addView(smallButton("📎 Send a file to $other") { pickFileToSend() }, full())
        }
        form.addView(smallButton("🔔 Phone notifications on the other device") { startActivity(Intent(this, NotifySettingsActivity::class.java)) }, full())
        form.addView(smallButton("🖱 Remote: touchpad and keyboard") { startActivity(Intent(this, RemoteActivity::class.java)) }, full())
    }

    private fun pickFileToSend() = startActivity(Intent(this, SendToPeerActivity::class.java).setAction(SendToPeerActivity.ACTION_PICK_FILE))

    override fun onStop() {
        main.removeCallbacks(tick)
        nsd?.stop(); nsd = null
        link?.stop(); link = null
        if (conn != null || screen == Screen.VIEWING) {
            stopViewing()
            lostReason = "Paused because DexCast went to the background."
            show(Screen.LOST)
        }
        super.onStop()
    }

    override fun onDestroy() {
        Control.macAudio = savedMacAudio
        super.onDestroy()
    }

    @Deprecated("Back press is handled per screen")
    override fun onBackPressed() {
        when (screen) {
            Screen.VIEWING -> { stopViewing(); show(Screen.HOME) }
            Screen.CODE, Screen.LOST -> { source = null; show(Screen.HOME) }
            Screen.HOME -> @Suppress("DEPRECATION") super.onBackPressed()
        }
    }

    // ------------------------------------------------------------------ small UI helpers

    private fun dp(v: Int) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v.toFloat(), resources.displayMetrics).toInt()
    private fun rounded(color: Int) = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(color) }
    private fun label(t: String, sp: Float, color: Int = Color.WHITE) = TextView(this).apply {
        text = t; setTextSize(TypedValue.COMPLEX_UNIT_SP, sp); setTextColor(color); setPadding(0, dp(8), 0, dp(8))
        setLineSpacing(0f, 1.2f); letterSpacing = 0.02f
    }
    private fun bigButton(t: String, color: Int = ACCENT, onClick: () -> Unit) = Button(this).apply {
        text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 26f)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        background = rounded(color); minHeight = dp(96); setPadding(dp(20), dp(16), dp(20), dp(16))
        setOnClickListener { onClick() }
    }
    private fun smallButton(t: String, onClick: () -> Unit) = Button(this).apply {
        text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
        background = rounded(BUTTON); minHeight = dp(64); setPadding(dp(16), dp(8), dp(16), dp(8))
        setOnClickListener { onClick() }
    }
    private fun full() = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { topMargin = dp(14) }

    private fun show(s: Screen) { screen = s; render() }

    private fun target(): PeerDevice? = peers.firstOrNull { it.id == targetId } ?: peers.firstOrNull()

    // ------------------------------------------------------------------ screens

    private fun render() {
        val viewing = screen == Screen.VIEWING
        videoBox.visibility = if (viewing) View.VISIBLE else View.GONE
        panel.visibility = if (viewing) View.GONE else View.VISIBLE
        if (viewing) { refreshToolbar(); return }
        form.removeAllViews()
        when (screen) {
            Screen.HOME -> renderHome()
            Screen.CODE -> renderCode()
            Screen.LOST -> renderLost()
            Screen.VIEWING -> {}
        }
    }

    private fun renderHome() {
        val t = target()
        val casting = ShareService.running
        form.addView(label("Phone and tablet", 36f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        val watching = ShareService.peerViewer
        val status = when {
            casting && watching != null -> "Your screen is showing on $watching."
            casting && lastReply?.accepted == true && lastReply?.paired == false -> "On ${t?.name ?: "the other device"}, type this code:"
            casting -> "Sharing is on. Waiting for ${t?.name ?: "the other device"} to show it."
            t != null -> "Found ${t.name}."
            else -> "Looking for your other device…\nOn it, open DexCast Phone ↔ Tablet.\nBoth must be on the same Wi-Fi."
        }
        form.addView(label(status, 24f, if (t != null || casting) GOOD else NOTE))
        if (casting && watching == null && lastReply?.paired == false && ShareService.pairCode.isNotEmpty())
            form.addView(label(ShareService.pairCode, 64f, CODE_COLOR).apply { typeface = Typeface.MONOSPACE })

        // The one primary action.
        val primary = when {
            casting -> bigButton("Stop casting", DANGER) {
                startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_STOP))
                lastReply = null; senderNote = ""
                main.postDelayed({ render() }, 300)
            }
            else -> bigButton(if (t != null) "Cast this screen to ${t.name}" else "Cast this screen") { startCasting() }.apply {
                isEnabled = t != null && !inviting
                alpha = if (isEnabled) 1f else 0.5f
            }
        }
        form.addView(primary, full())
        if (senderNote.isNotEmpty()) form.addView(label(senderNote, 20f, NOTE))
        if (linkNote.isNotEmpty()) form.addView(label(linkNote, 20f, NOTE))

        // Secondary, smaller.
        if (casting && watching == null) form.addView(smallButton("Send to ${t?.name ?: "the other device"} again") { sendInvite() }, full())
        if (peers.size > 1) {
            form.addView(label("More than one device found. Tap the one to cast to:", 20f, SOFT))
            peers.forEach { p -> form.addView(smallButton((if (p.id == t?.id) "✓ " else "") + p.name) { targetId = p.id; render() }, full()) }
        }
        val other = t?.name ?: "the other device"
        val allowed = ShareService.peerControlAllowed(this)
        val controlText = when {
            !allowed -> "Let $other control this $kind: Off"
            !InputService.enabled -> "Let $other control this $kind: one more step"
            else -> "Let $other control this $kind: On"
        }
        form.addView(smallButton(controlText) { onControlButton() }, full())
        if (allowed && !InputService.enabled)
            form.addView(label("Turn on \"DexCast input\" in Accessibility. If the switch is grey, open App info → ⋮ → Allow restricted settings first.", 18f, SOFT))
        form.addView(label("To watch the other device here: keep this screen open and press Cast on the other one.", 18f, SOFT).apply { setPadding(0, dp(24), 0, 0) })
        addExtrasButtons()
    }

    private fun renderCode() {
        val s = source
        val name = s?.name ?: "The other device"
        form.addView(label("$name wants to show its screen", 32f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        form.addView(label(codeNote.ifEmpty { "Type the 6-digit code shown on $name. You only do this once." }, 22f, if (codeNote.isEmpty()) SOFT else NOTE))
        val f = EditText(this).apply {
            hint = "6-digit code"; inputType = InputType.TYPE_CLASS_NUMBER; setTextSize(TypedValue.COMPLEX_UNIT_SP, 40f)
            setTextColor(Color.WHITE); setHintTextColor(Color.GRAY); typeface = Typeface.MONOSPACE; gravity = Gravity.CENTER
            minHeight = dp(88); background = rounded(FIELD)
        }
        codeField = f
        form.addView(f, full())
        form.addView(bigButton("Connect") {
            val code = f.text.toString().trim()
            if (!HostAddress.validPairCode(code)) { codeNote = "The code is 6 numbers. Try again."; render(); return@bigButton }
            codeNote = ""
            startViewing(code)
        }, full())
        form.addView(smallButton("Not now") { source = null; show(Screen.HOME) }, full())
    }

    private fun renderLost() {
        val name = source?.name ?: "the other device"
        form.addView(label("Lost $name", 32f).apply { typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL) })
        if (lostReason.isNotEmpty()) form.addView(label(lostReason, 22f, NOTE))
        form.addView(bigButton("Reconnect") { reconnect.reset(); startViewing(null) }.apply {
            isEnabled = source != null; alpha = if (isEnabled) 1f else 0.5f
        }, full())
        form.addView(label("If that doesn't work, press Cast again on $name.", 18f, SOFT))
        form.addView(smallButton("Back") { source = null; show(Screen.HOME) }, full())
    }

    // ------------------------------------------------------------------ sender

    private fun startCasting() {
        val t = target() ?: return
        targetId = t.id
        if (ShareService.running) { sendInvite(); return }
        val wanted = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.POST_NOTIFICATIONS
        // Audio: Android's playback capture needs this permission. It records what this device plays, never the microphone.
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED)
            wanted += Manifest.permission.RECORD_AUDIO
        if (wanted.isNotEmpty()) requestPermissions(wanted.toTypedArray(), REQ_PERMS)
        val mpm = getSystemService(MediaProjectionManager::class.java)
        @Suppress("DEPRECATION")
        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_CAPTURE)
    }

    @Deprecated("Activity result API is not used in this dependency-free app")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_CAPTURE) return
        if (resultCode != RESULT_OK || data == null) { senderNote = "Screen capture wasn't allowed. Press Cast and choose Start."; render(); return }
        startForegroundService(Intent(this, ShareService::class.java)
            .putExtra(ShareService.EXTRA_RESULT_CODE, resultCode)
            .putExtra(ShareService.EXTRA_DATA, data))
        senderNote = "Starting…"
        pendingInvite = true
        render()
    }

    /** Asks the other device to show this screen. Network on a worker thread. */
    private fun sendInvite() {
        val t = target()
        if (t == null) { senderNote = "Can't see your other device. Open DexCast Phone ↔ Tablet on it."; render(); return }
        inviting = true
        senderNote = "Asking ${t.name}…"
        render()
        val invite = PeerInvite(myId, cleanPeerName(myName) ?: "Android", ShareDefaults.CONTROL_PORT)
        Thread {
            val r = try { PeerLinkClient.invite(t.host, t.port, invite) } catch (e: Exception) { null }
            main.post {
                inviting = false
                lastReply = r
                senderNote = when {
                    r == null -> "${t.name} didn't answer. Open DexCast Phone ↔ Tablet on it, then press \"Send again\"."
                    !r.accepted -> "${t.name} said: ${r.reason ?: "not now"}"
                    r.paired -> ""
                    else -> ""
                }
                render()
            }
        }.start()
    }

    private fun onControlButton() {
        val other = target()?.name ?: "the other device"
        if (ShareService.peerControlAllowed(this)) {
            if (!InputService.enabled) { openAccessibility(); return }
            ShareService.setPeerControlAllowed(this, false); render(); return
        }
        AlertDialog.Builder(this)
            .setTitle("Let $other control this $kind?")
            .setMessage("While you cast, taps and swipes on $other will work here too.\n\n" +
                "Android calls this an Accessibility permission. DexCast only uses it to do the taps the other screen sends, " +
                "and only while you are casting.\n\nYou can turn it off here any time. This is optional: casting works without it.")
            .setPositiveButton("Allow") { _, _ ->
                ShareService.setPeerControlAllowed(this, true)
                if (!InputService.enabled) openAccessibility()
                render()
            }
            .setNegativeButton("Not now", null)
            .show()
    }

    private fun openAccessibility() {
        try { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
        catch (_: Exception) { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }
    }

    // ------------------------------------------------------------------ receiver

    /** Invite-server thread. Accept unless we're already watching a different device. */
    private fun onInvite(inv: PeerInvite, fromHost: String): PeerReply {
        val cur = source
        if (conn != null && cur != null && cur.id != inv.id) return PeerReply.busy(myName, "already showing ${cur.name}")
        if (fromHost.isEmpty()) return PeerReply(false, reason = "no address")
        val paired = tokens().get(inv.id) != null
        main.post {
            // Connect back to the address the invite came from, never to an address it names.
            source = Source(inv.id, inv.name, fromHost, inv.port)
            reconnect.reset()
            if (paired) startViewing(null) else { codeNote = ""; show(Screen.CODE) }
        }
        return PeerReply(true, paired, cleanPeerName(myName) ?: "Android")
    }

    private fun tokens() = PeerTokens(prefs.getString("tokens", null))
    private fun saveToken(id: String, token: String) {
        val t = tokens(); t.put(id, token); prefs.edit().putString("tokens", t.serialize()).apply()
    }
    private fun dropToken(id: String) {
        val t = tokens(); t.remove(id); prefs.edit().putString("tokens", t.serialize()).apply()
    }

    private fun startViewing(code: String?) {
        val s = source ?: return
        val token = tokens().get(s.id)
        if (token == null && code == null) { codeNote = ""; show(Screen.CODE); return }
        conn?.close("Replaced", ReconnectPolicy.Cause.USER)
        val gen = ++connGen
        reassembler.reset()
        remoteControlOn = false
        val c = HostConnection(s.host, s.port, code ?: "", myName, 4096, 4096, 120, false, Listener(gen, s.id),
            token = token, proto = Proto14.HELLO_PROTO, wake = false, autoQuality = true,
            helloExtras = JSONObject().put(PeerDefaults.HELLO_PEER, true).put(PeerDefaults.HELLO_PEER_ID, myId),
            who = s.name)
        conn = c
        lostReason = "Connecting to ${s.name}…"
        if (screen != Screen.VIEWING) show(Screen.LOST)
        c.start()
    }

    private fun stopViewing() {
        connGen++
        conn?.close("Closed", ReconnectPolicy.Cause.USER)
        conn = null
        main.removeCallbacks(reconnectRun)
        main.removeCallbacks(statsTick)
        releaseDecoder()
        welcome = null
        touch.reset()
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        wifiLock?.let { if (it.isHeld) it.release() }; wifiLock = null
    }

    private val reconnectRun = Runnable { startViewing(null) }

    private inner class Listener(private val gen: Int, private val peerId: String) : HostConnection.Listener {
        private fun current() = gen == connGen
        override fun onWelcome(w: Welcome) { if (current()) main.post { if (current()) handleWelcome(w) } }
        override fun onState(both: Boolean, stream: Int) {}
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) { if (current()) handlePacket(data, len) }
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) {
            if (current()) main.post { if (current()) handleClosed(reason, cause) }
        }
        override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {
            if (current() && token != null) saveToken(peerId, token)
        }
        override fun onControl(o: JSONObject) {
            if (!current()) return
            PeerControl.parse(o)?.let { on -> remoteControlOn = on; main.post { if (current()) refreshToolbar() } }
            if (o.optString("type") == "size") {
                val w = o.optInt("width", 0); val h = o.optInt("height", 0)
                if (w > 0 && h > 0) main.post { if (current()) onSize(w, h) }
            }
        }
    }

    private fun handleWelcome(w: Welcome) {
        welcome = w
        reconnect.onConnected()
        val d = w.displays.firstOrNull()
        videoW = d?.width ?: 1080; videoH = d?.height ?: 1920
        surface.aspect = videoW.toDouble() / videoH
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        if (wifiLock == null) {
            val wm = applicationContext.getSystemService(WIFI_SERVICE) as WifiManager
            wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "dexcast-peer").apply { acquire() }
        }
        show(Screen.VIEWING)
        ensureDecoder()
        main.removeCallbacks(statsTick); main.post(statsTick)
    }

    /** The sender rotated or changed quality: new picture size, so a new decoder. */
    private fun onSize(w: Int, h: Int) {
        if (w == videoW && h == videoH) return
        videoW = w; videoH = h
        surface.aspect = w.toDouble() / h
        releaseDecoder()
        ensureDecoder()
    }

    private fun handleClosed(reason: String, cause: ReconnectPolicy.Cause) {
        conn = null
        val s = source
        main.removeCallbacks(statsTick)
        releaseDecoder()
        welcome = null
        if (cause == ReconnectPolicy.Cause.USER) return
        if (cause == ReconnectPolicy.Cause.REJECTED && s != null) {
            when {
                reason == "unknown device" -> { dropToken(s.id); codeNote = "${s.name} doesn't know this $kind any more. Type the code shown on it." }
                reason.startsWith("wrong pairing code") -> codeNote = "That code didn't match. Look at ${s.name} and try again."
                reason.startsWith("too many") -> codeNote = "Too many wrong codes. Wait 30 seconds, then try again."
                else -> { lostReason = "${s.name} said: $reason"; show(Screen.LOST); return }
            }
            show(Screen.CODE); return
        }
        val delay = reconnect.nextDelayMs(cause)
        if (delay != null && s != null && tokens().get(s.id) != null) {
            lostReason = "$reason. Trying again…"
            if (screen != Screen.VIEWING) show(Screen.LOST) else refreshToolbar()
            main.postDelayed(reconnectRun, delay)
            return
        }
        lostReason = reason
        stopViewing()
        show(Screen.LOST)
    }

    // ------------------------------------------------------------------ video + touch

    private fun buildVideo() {
        videoBox = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK); visibility = View.GONE }
        val bar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(dp(6), dp(6), dp(6), dp(6)) }
        fun tool(t: String, onClick: () -> Unit) = Button(this).apply {
            text = t; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f)
            background = rounded(BUTTON); minHeight = dp(52); setPadding(dp(14), 0, dp(14), 0)
            setOnClickListener { onClick() }
        }.also { bar.addView(it, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { marginEnd = dp(8) }) }
        tool("✕ Close") { stopViewing(); source = null; show(Screen.HOME) }
        keyButtons += tool("◀ Back") { sendKey("back") }
        keyButtons += tool("● Home") { sendKey("home") }
        keyButtons += tool("▤ Apps") { sendKey("recents") }
        touchButton = tool("Touch") { localTouch = !localTouch; prefs.edit().putBoolean("touch", localTouch).apply(); refreshToolbar() }
        soundButton = tool("Sound") { toggleSound() }
        // v7 B: clipboard and files to the device being watched (drop files on the picture works too).
        tool("📋 Send clipboard") { android.widget.Toast.makeText(this, PeerExtras.sendClipboardNow(this), android.widget.Toast.LENGTH_SHORT).show() }
        tool("📎 Send file") { pickFileToSend() }
        toolbarNote = TextView(this).apply { setTextColor(NOTE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 18f); setPadding(dp(8), 0, dp(8), 0) }
        bar.addView(toolbarNote)
        videoBox.addView(HorizontalScrollView(this).apply { addView(bar) },
            LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        val frame = FrameLayout(this)
        surface = AspectSurfaceView(this)
        surface.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(h: SurfaceHolder) { surfaceReady = true; ensureDecoder() }
            override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}
            override fun surfaceDestroyed(h: SurfaceHolder) { surfaceReady = false; releaseDecoder() }
        })
        surface.setOnTouchListener { v, ev -> onVideoTouch(v, ev); true }
        surface.setOnDragListener(PeerExtras.dropListener(this))   // v7 B
        frame.addView(surface, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        videoBox.addView(frame, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        root.addView(videoBox, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
    }

    private fun refreshToolbar() {
        val name = source?.name ?: "the other device"
        val canControl = remoteControlOn && localTouch
        touchButton?.text = if (localTouch) "Touch: On" else "Touch: Off"
        soundButton?.text = if (Control.macAudio) "Sound: On" else "Sound: Off"
        keyButtons.forEach { it.visibility = if (canControl) View.VISIBLE else View.GONE }
        toolbarNote.text = when {
            lostReason.endsWith("Trying again…") && conn != null && welcome == null -> lostReason
            localTouch && !remoteControlOn -> "Watching only. To control $name, turn it on there."
            else -> ""
        }
    }

    private fun sendKey(k: String) { if (remoteControlOn) conn?.sendRaw(ShareControl.key(k)) }

    private fun toggleSound() {
        Control.macAudio = !Control.macAudio
        prefs.edit().putBoolean("sound", Control.macAudio).apply()
        conn?.sendRaw(Control13.audio(Control.macAudio))
        refreshToolbar()
    }

    private fun onVideoTouch(v: View, ev: MotionEvent) {
        val c = conn ?: return
        if (!localTouch || !remoteControlOn) return
        val action = when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> "down"
            MotionEvent.ACTION_MOVE -> "move"
            MotionEvent.ACTION_UP -> "up"
            MotionEvent.ACTION_CANCEL -> "cancel"
            MotionEvent.ACTION_POINTER_DOWN -> "second-down"
            else -> return
        }
        touch.map(action, ev.getX(0), ev.getY(0), v.width, v.height, ev.eventTime)?.let { c.sendRaw(it) }
    }

    private fun ensureDecoder() {
        val w = welcome ?: return
        if (!surfaceReady || decoder != null) return
        val dec = VideoDecoder(surface.holder.surface, w.codec, videoW.coerceAtLeast(64), videoH.coerceAtLeast(64)) { _, _, _, _ -> }
        try {
            dec.start()
            decoder = dec
            reassembler.reset()
            conn?.requestKeyframe(0)
        } catch (e: Exception) {
            toolbarNote.text = "Video decoder failed: ${e.message}"
        }
    }

    private fun releaseDecoder() { decoder?.release(); decoder = null }

    /** Network thread. */
    private fun handlePacket(data: ByteArray, len: Int) {
        if (len < Wire.HEADER_SIZE || (data[4].toInt() and 0xFF) != 0) return
        for (ev in reassembler.push(data, len)) when (ev) {
            is Reassembler.Event.Delivered -> {
                framesDelivered++
                val dec = decoder
                if (dec != null && !dec.submit(ev.frame)) main.post { releaseDecoder(); ensureDecoder() }
            }
            is Reassembler.Event.NeedKeyframe -> {
                val now = System.nanoTime()
                if (now - lastKeyframeAsk > 150_000_000L) { lastKeyframeAsk = now; conn?.requestKeyframe(0) }
            }
        }
    }

    /** Feeds the sender's auto quality with what actually arrives here. */
    private val statsTick = object : Runnable {
        override fun run() {
            val c = conn ?: return
            val frames = framesDelivered; framesDelivered = 0
            val lost = reassembler.framesLost
            val newLost = (lost - lastLost).coerceAtLeast(0); lastLost = lost
            val lossPct = if (frames + newLost > 0) 100.0 * newLost / (frames + newLost) else 0.0
            c.sendIf("stats", Control13.stats(frames * 2.0, c.clock.lastRttUs?.let { it / 2000.0 }, lossPct))
            main.postDelayed(this, 500)
        }
    }

    companion object {
        const val PREFS = "dexcast-peer"
        private const val REQ_CAPTURE = 61
        private const val REQ_PERMS = 62
        private val BG = Color.rgb(16, 18, 24)
        private val ACCENT = Color.rgb(37, 99, 235)
        private val DANGER = Color.rgb(200, 50, 50)
        private val BUTTON = Color.rgb(48, 54, 68)
        private val FIELD = Color.rgb(36, 40, 52)
        private val GOOD = Color.rgb(120, 230, 140)
        private val NOTE = Color.rgb(255, 200, 110)
        private val SOFT = Color.rgb(190, 190, 190)
        private val CODE_COLOR = Color.rgb(0, 220, 255)
    }
}
