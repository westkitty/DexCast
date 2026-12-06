package com.westkitty.dexcast.tablet

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.ScrollView

/**
 * v7.2: the one DexCast icon. Pick what to do here (it used to be three separate launcher icons).
 * When something is running, the first button stops it.
 */
class HomeActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private val main = Handler(Looper.getMainLooper())
    private lateinit var form: LinearLayout
    private val tick = object : Runnable { override fun run() { render(); main.postDelayed(this, 1500) } }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerReceiver.init(this)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(28), ui.dp(28), ui.dp(28), ui.dp(28)) }
        val scroll = ScrollView(this).apply { setBackgroundColor(BigUi.BG); fitsSystemWindows = true }
        scroll.addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        setContentView(scroll)
    }

    override fun onResume() { super.onResume(); main.post(tick) }
    override fun onPause() { main.removeCallbacks(tick); super.onPause() }

    private fun render() {
        form.removeAllViews()
        form.addView(ui.title("DexCast"))
        for (item in HomeMenu.items(ShareService.running, PeerReceiver.active)) {
            val b = if (item.danger) ui.bigButton(item.label, BigUi.DANGER) { act(item.action) }
                    else if (item.primary) ui.bigButton(item.label) { act(item.action) }
                    else ui.smallButton(item.label) { act(item.action) }
            form.addView(b, ui.full())
            if (item.hint.isNotEmpty()) form.addView(ui.label(item.hint, 18f, BigUi.SOFT))
        }
    }

    private fun act(a: HomeMenu.Action) {
        when (a) {
            HomeMenu.Action.STOP_SHARING -> {
                startService(Intent(this, ShareService::class.java).setAction(ShareService.ACTION_STOP))
                main.postDelayed({ render() }, 400)
            }
            HomeMenu.Action.STOP_WATCHING -> { PeerReceiver.stop(); main.postDelayed({ render() }, 400) }
            HomeMenu.Action.PHONE_TABLET -> startActivity(Intent(this, PeerActivity::class.java))
            HomeMenu.Action.REMOTE -> startActivity(Intent(this, RemoteActivity::class.java))
            HomeMenu.Action.MAC_VIEWER -> startActivity(Intent(this, MainActivity::class.java))
            HomeMenu.Action.SHARE_TO_MAC -> startActivity(Intent(this, ShareActivity::class.java))
        }
    }
}

/** Pure: what the home screen offers (unit tested). */
object HomeMenu {
    enum class Action { STOP_SHARING, STOP_WATCHING, PHONE_TABLET, REMOTE, MAC_VIEWER, SHARE_TO_MAC }
    data class Item(val label: String, val action: Action, val hint: String = "", val primary: Boolean = false, val danger: Boolean = false)

    fun items(sharing: Boolean, watching: Boolean): List<Item> {
        val out = ArrayList<Item>()
        if (sharing) out += Item("■ Stop casting this screen", Action.STOP_SHARING, danger = true)
        if (watching) out += Item("■ Stop watching the other device", Action.STOP_WATCHING, danger = true)
        out += Item("Phone ↔ Tablet", Action.PHONE_TABLET,
            "Cast this screen to your other phone/tablet, or watch it here. Open this on BOTH devices.", primary = true)
        out += Item("Remote: use this as a touchpad", Action.REMOTE)
        out += Item("Show my Mac's screen here", Action.MAC_VIEWER)
        out += Item("Share this screen to my Mac", Action.SHARE_TO_MAC)
        return out
    }
}
