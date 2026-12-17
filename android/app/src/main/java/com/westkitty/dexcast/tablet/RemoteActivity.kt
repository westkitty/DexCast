package com.westkitty.dexcast.tablet

import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputMethodManager
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView

/**
 * v7 item 5: "Remote". On the phone: one big button to use it as a touchpad and keyboard for the tablet or the Mac.
 * On the tablet (or any device being controlled): "Let a phone control this", which shows the one-time code.
 */
class RemoteActivity : Activity() {
    private enum class Screen { HOME, CODE, PAD }

    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private val kind: String get() = if (resources.configuration.smallestScreenWidthDp >= 600) "tablet" else "phone"
    private val prefs by lazy { getSharedPreferences("dexcast-remote-client", MODE_PRIVATE) }

    private lateinit var root: FrameLayout
    private lateinit var panel: ScrollView
    private lateinit var form: LinearLayout
    private var padBox: LinearLayout? = null
    private var screen = Screen.HOME

    private var nsd: RemoteNsd? = null
    private var targets: List<RemoteTarget> = emptyList()
    private var chosenKey: String? = null
    private var target: RemoteTarget? = null
    private var client: RemoteClient? = null
    private var note = ""
    private var codeNote = ""
    private var mapper: TouchpadMapper? = null
    private var typed = ""
    private var resetting = false

    private val tick = object : Runnable {
        override fun run() { if (screen == Screen.HOME) render(); main.postDelayed(this, 1500) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerExtras.install(this)
        root = FrameLayout(this).apply { setBackgroundColor(BigUi.BG) }
        panel = ScrollView(this)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(28), ui.dp(28), ui.dp(28), ui.dp(28)) }
        panel.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        root.addView(panel, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        setContentView(root)
    }

    override fun onStart() {
        super.onStart()
        nsd = RemoteNsd(this, DeviceId.get(this)) { list -> targets = list; if (screen == Screen.HOME) render() }.also { it.start() }
        main.post(tick)
        render()
    }

    override fun onStop() {
        main.removeCallbacks(tick)
        nsd?.stop(); nsd = null
        if (client != null) { disconnect(); note = "Paused because DexCast went to the background." }
        super.onStop()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) PeerExtras.syncOnFocus(this)
    }

    @Deprecated("Back press is handled per screen")
    override fun onBackPressed() {
        when (screen) {
            Screen.PAD -> { disconnect(); show(Screen.HOME) }
            Screen.CODE -> show(Screen.HOME)
            Screen.HOME -> @Suppress("DEPRECATION") super.onBackPressed()
        }
    }

    private fun show(s: Screen) { screen = s; render() }
    private fun current(): RemoteTarget? = targets.firstOrNull { it.key == chosenKey } ?: targets.firstOrNull { !it.isMac } ?: targets.firstOrNull()
    private fun tokens() = PeerTokens(prefs.getString("tokens", null))
    private fun saveToken(key: String, t: String) { val b = tokens(); b.put(key, t); prefs.edit().putString("tokens", b.serialize()).apply() }
    private fun dropToken(key: String) { val b = tokens(); b.remove(key); prefs.edit().putString("tokens", b.serialize()).apply() }

    // ------------------------------------------------------------------ screens

    private fun render() {
        val pad = screen == Screen.PAD
        panel.visibility = if (pad) View.GONE else View.VISIBLE
        padBox?.visibility = if (pad) View.VISIBLE else View.GONE
        if (pad) return
        form.removeAllViews()
        if (screen == Screen.CODE) renderCode() else renderHome()
    }

    private fun renderHome() {
        val t = current()
        form.addView(ui.title("Control a device").apply { isAccessibilityHeading = true })
        form.addView(ui.label(when {
            t != null -> "Ready to connect to ${t.name}."
            else -> "Looking for your tablet or Mac…\nOn the tablet: open Remote and turn on \"Let a phone control this tablet\".\nOn the Mac: start Cast to Tablet."
        }, 24f, if (t != null) BigUi.GOOD else BigUi.NOTE))
        form.addView(ui.studioAction(if (t != null) "Control ${t.name}" else "Control a device",
            "Use this $kind as a touchpad and keyboard.", primary = true) { connect(null) }.apply {
            isEnabled = t != null; alpha = if (isEnabled) 1f else 0.5f
        }, ui.full())
        if (note.isNotEmpty()) form.addView(ui.label(note, 20f, BigUi.NOTE))
        if (targets.size > 1) {
            form.addView(ui.label("Tap the one to control:", 20f, BigUi.SOFT))
            targets.forEach { x -> form.addView(ui.smallButton((if (x.key == t?.key) "✓ " else "") + x.name + if (x.isMac) " (Mac)" else "") { chosenKey = x.key; render() }, ui.full()) }
        }

        // The other direction: this device is the screen being controlled.
        form.addView(ui.label("Control this $kind from a phone", 24f).apply { setPadding(0, ui.dp(36), 0, ui.dp(4)) })
        val allowed = RemoteHost.allowed(this)
        form.addView(ui.smallButton(when {
            !allowed -> "Let a phone control this $kind: Off"
            !InputService.enabled -> "Let a phone control this $kind: one more step"
            else -> "Let a phone control this $kind: On"
        }) { onAllowButton() }, ui.full())
        if (allowed && !InputService.enabled)
            form.addView(ui.label("Turn on \"DexCast input\" in Accessibility. If the switch is grey, open App info → ⋮ → Allow restricted settings first.", 18f, BigUi.SOFT))
        if (allowed && RemoteHost.running) {
            val who = RemoteHost.connectedName
            form.addView(ui.label(if (who != null) "$who is controlling this $kind." else "On your phone, type this code once:", 20f, BigUi.SOFT))
            if (who == null) form.addView(ui.label(RemoteHost.code, 64f, BigUi.CODE_COLOR).apply { typeface = Typeface.MONOSPACE })
        }
        if (RemoteHost.note.isNotEmpty()) form.addView(ui.label(RemoteHost.note, 18f, BigUi.NOTE))
    }

    private fun renderCode() {
        val t = target ?: return show(Screen.HOME)
        form.addView(ui.title("Type the code for ${t.name}").apply { isAccessibilityHeading = true })
        form.addView(ui.label(codeNote.ifEmpty {
            if (t.isMac) "It's the 6-digit code DexCast shows on the Mac for Cast to Tablet. You only do this once."
            else "It's on ${t.name}: Remote → Let a phone control this tablet. You only do this once."
        }, 22f, if (codeNote.isEmpty()) BigUi.SOFT else BigUi.NOTE))
        val f = EditText(this).apply {
            hint = "6-digit code"; inputType = InputType.TYPE_CLASS_NUMBER; setTextSize(TypedValue.COMPLEX_UNIT_SP, 40f)
            setTextColor(Color.WHITE); setHintTextColor(Color.GRAY); typeface = Typeface.MONOSPACE; gravity = Gravity.CENTER
            minHeight = ui.dp(88); background = ui.rounded(BigUi.FIELD)
        }
        form.addView(f, ui.full())
        form.addView(ui.bigButton("Connect") {
            val code = f.text.toString().trim()
            if (!HostAddress.validPairCode(code)) { codeNote = "The code is 6 numbers. Try again."; render(); return@bigButton }
            codeNote = ""; connect(code)
        }, ui.full())
        form.addView(ui.smallButton("Not now") { show(Screen.HOME) }, ui.full())
    }

    private fun onAllowButton() {
        if (RemoteHost.allowed(this)) {
            if (!InputService.enabled) { openAccessibility(); return }
            RemoteHost.setAllowed(this, false); render(); return
        }
        AlertDialog.Builder(this)
            .setTitle("Let a phone control this $kind?")
            .setMessage("Your phone becomes a touchpad and keyboard for this $kind: a small dot shows where it points, and taps and typing happen here.\n\n" +
                "Android calls this an Accessibility permission (the same one used for casting control). The phone types a code shown here once.\n\n" +
                "You can turn it off here any time.")
            .setPositiveButton("Allow") { _, _ ->
                RemoteHost.setAllowed(this, true)
                if (!InputService.enabled) openAccessibility()
                main.postDelayed({ render() }, 300)
            }
            .setNegativeButton("Not now", null)
            .show()
    }

    private fun openAccessibility() {
        try { startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
        catch (_: Exception) { startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))) }
    }

    // ------------------------------------------------------------------ connection

    private fun connect(code: String?) {
        val t = (if (code != null) target else current()) ?: return
        target = t
        val token = tokens().get(t.key)
        if (token == null && code == null) { codeNote = ""; show(Screen.CODE); return }
        client?.close("Replaced")
        note = "Connecting to ${t.name}…"
        render()
        var self: RemoteClient? = null
        val c = RemoteClient(t.host, t.port, cleanPeerName(Build.MODEL) ?: "Phone", DeviceId.get(this), code, token, object : RemoteClient.Listener {
            override fun onWelcome(target: String, token: String?, features: Set<String>) {
                if (token != null) saveToken(t.key, token)
                main.post { if (client === self) { note = ""; showPad(t) } }
            }
            override fun onClosed(reason: String, rejected: Boolean) {
                main.post {
                    if (client !== self) return@post
                    client = null
                    when {
                        reason == "unknown device" -> { dropToken(t.key); codeNote = "${t.name} doesn't know this phone any more. Type the code again."; show(Screen.CODE) }
                        reason.startsWith("wrong pairing code", true) -> { codeNote = "That code didn't match. Look at ${t.name} and try again."; show(Screen.CODE) }
                        reason.startsWith("too many", true) -> { codeNote = "Too many wrong codes. Wait 30 seconds, then try again."; show(Screen.CODE) }
                        else -> { note = "Lost ${t.name}: $reason. Press the button to reconnect."; leavePad(); show(Screen.HOME) }
                    }
                }
            }
        })
        self = c
        client = c
        c.start()
    }

    private fun disconnect() { val c = client; client = null; c?.close("Done"); leavePad() }

    private fun leavePad() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        hideKeyboard()
    }

    // ------------------------------------------------------------------ the touchpad

    private fun send(o: org.json.JSONObject) { client?.send(o) }

    private fun showPad(t: RemoteTarget) {
        padBox?.let { root.removeView(it) }
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setBackgroundColor(Color.BLACK) }
        val bar = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL; setPadding(ui.dp(6), ui.dp(6), ui.dp(6), ui.dp(6)) }
        fun tool(label: String, onClick: () -> Unit) = Button(this).apply {
            text = label; isAllCaps = false; setTextColor(Color.WHITE); setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f)
            background = ui.rounded(BigUi.BUTTON); minHeight = ui.dp(60); setPadding(ui.dp(16), 0, ui.dp(16), 0)
            setOnClickListener { onClick() }
        }.also { bar.addView(it, LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { marginEnd = ui.dp(8) }) }
        tool("Disconnect") { disconnect(); show(Screen.HOME) }
        tool("Keyboard") { toggleKeyboard() }
        if (t.isMac) {
            tool("Esc") { send(RemoteControl.key("escape")) }
            tool("Switch app") { send(RemoteControl.key("recents")) }
        } else {
            tool("◀ Back") { send(RemoteControl.key("back")) }
            tool("● Home") { send(RemoteControl.key("home")) }
            tool("▤ Apps") { send(RemoteControl.key("recents")) }
        }
        box.addView(HorizontalScrollView(this).apply { addView(bar) }, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))

        val field = EditText(this).apply {
            hint = "Type here. It goes to ${t.name}."; setTextSize(TypedValue.COMPLEX_UNIT_SP, 24f); setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY); background = ui.rounded(BigUi.FIELD); setPadding(ui.dp(16), ui.dp(12), ui.dp(16), ui.dp(12))
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            imeOptions = EditorInfo.IME_ACTION_SEND or EditorInfo.IME_FLAG_NO_EXTRACT_UI
            visibility = View.GONE
            setOnEditorActionListener { _, _, _ -> send(RemoteControl.key("enter")); true }
            setOnKeyListener { _, code, ev ->
                // Backspace on an empty field still deletes on the other side.
                if (ev.action == KeyEvent.ACTION_DOWN && code == KeyEvent.KEYCODE_DEL && text.isEmpty()) { send(RemoteControl.key("backspace")); true } else false
            }
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                override fun onTextChanged(s: CharSequence?, a: Int, b: Int, c: Int) {}
                override fun afterTextChanged(s: Editable?) {
                    if (resetting) return
                    val now = s?.toString() ?: ""
                    val ops = TypingDiff.diff(typed, now)
                    repeat(ops.backspaces) { send(RemoteControl.key("backspace")) }
                    if (ops.insert.isNotEmpty()) send(RemoteControl.text(ops.insert))
                    typed = now
                    if (now.length > 300) { resetting = true; setText(""); typed = ""; resetting = false }
                }
            })
        }
        keyboardField = field
        box.addView(field, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT).apply { setMargins(ui.dp(8), 0, ui.dp(8), ui.dp(6)) })

        val pad = FrameLayout(this).apply { background = ui.rounded(Color.rgb(28, 32, 42)) }
        pad.addView(TextView(this).apply {
            text = "Move: slide one finger\nClick: tap\nRight-click: tap with two fingers (or hold)\nScroll: slide two fingers\nDrag: hold, then slide"
            setTextColor(Color.rgb(140, 150, 170)); setTextSize(TypedValue.COMPLEX_UNIT_SP, 20f); gravity = Gravity.CENTER; setLineSpacing(0f, 1.3f)
        }, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        pad.setOnTouchListener { v, ev -> onPadTouch(v, ev); true }
        box.addView(pad, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f).apply { setMargins(ui.dp(8), 0, ui.dp(8), ui.dp(8)) })

        padBox = box
        root.addView(box, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        mapper = null
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        show(Screen.PAD)
    }

    private var keyboardField: EditText? = null

    private fun toggleKeyboard() {
        val f = keyboardField ?: return
        val imm = getSystemService(InputMethodManager::class.java)
        if (f.visibility == View.VISIBLE) { hideKeyboard(); return }
        f.visibility = View.VISIBLE
        resetting = true; f.setText(""); typed = ""; resetting = false
        f.requestFocus()
        imm?.showSoftInput(f, InputMethodManager.SHOW_IMPLICIT)
    }

    private fun hideKeyboard() {
        val f = keyboardField ?: return
        getSystemService(InputMethodManager::class.java)?.hideSoftInputFromWindow(f.windowToken, 0)
        f.visibility = View.GONE
    }

    private fun onPadTouch(v: View, ev: MotionEvent) {
        val m = mapper ?: TouchpadMapper(resources.displayMetrics.density, v.height.toFloat()).also { mapper = it }
        val action = when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN -> TouchpadMapper.Action.DOWN
            MotionEvent.ACTION_MOVE -> TouchpadMapper.Action.MOVE
            MotionEvent.ACTION_UP -> TouchpadMapper.Action.UP
            MotionEvent.ACTION_CANCEL -> TouchpadMapper.Action.CANCEL
            MotionEvent.ACTION_POINTER_DOWN -> TouchpadMapper.Action.POINTER_DOWN
            MotionEvent.ACTION_POINTER_UP -> TouchpadMapper.Action.POINTER_UP
            else -> return
        }
        val pts = (0 until ev.pointerCount).map { ev.getX(it) to ev.getY(it) }
        for (o in m.onEvent(action, pts, ev.eventTime)) send(TouchpadMapper.toMessage(o))
    }
}
