package com.westkitty.dexcast.tablet

import android.app.Activity
import android.app.AlertDialog
import android.os.Bundle
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.ScrollView

/**
 * v7 item 3: "Phone notifications on the tablet". One big button (turn on / turn off), then the mute list.
 * Open this on the phone (the device whose notifications should show on the other one).
 */
class NotifySettingsActivity : Activity() {
    private val ui by lazy { BigUi(this) }
    private lateinit var form: LinearLayout

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        PeerExtras.install(this)
        form = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(28), ui.dp(28), ui.dp(28), ui.dp(28)) }
        setContentView(ScrollView(this).apply {
            setBackgroundColor(BigUi.BG)
            addView(form, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
        })
    }

    override fun onResume() { super.onResume(); render() }

    private fun render() {
        form.removeAllViews()
        val on = NotifForwarder.isOn(this)
        val access = NotifForwarder.hasAccess(this)
        val other = PeerExtras.connectedTo
        form.addView(ui.title("Phone notifications").apply { isAccessibilityHeading = true })
        val status = when {
            on && access && other != null -> "On. Your notifications show on $other."
            on && access -> "On. They show on your other device while the two are connected (casting either way)."
            on -> "One more step: turn on Notification access for DexCast."
            else -> "Off. Your notifications stay on this device."
        }
        form.addView(ui.label(status, 24f, if (on && access) BigUi.GOOD else BigUi.NOTE))
        val primary = when {
            on && !access -> ui.bigButton("Open Notification access") { NotifForwarder.openAccessSettings(this) }
            on -> ui.bigButton("Turn off", BigUi.DANGER) { NotifForwarder.setOn(this, false); render() }
            else -> ui.bigButton("Show my notifications on my other device") { askToTurnOn() }
        }
        form.addView(primary, ui.full())
        if (on && !access) form.addView(ui.label("Find DexCast and switch it on. If the switch is grey, open App info → ⋮ → Allow restricted settings first.", 18f, BigUi.SOFT))
        if (on) {
            form.addView(ui.label("Keep an app's notifications here (mute it):", 22f).apply { setPadding(0, ui.dp(28), 0, ui.dp(4)) })
            val apps = NotifForwarder.seen(this).list()
            if (apps.isEmpty()) form.addView(ui.label("Apps show up here after they send a notification.", 18f, BigUi.SOFT))
            apps.forEach { (pkg, name) ->
                val muted = NotifForwarder.muted(this).isMuted(pkg)
                form.addView(ui.smallButton(if (muted) "🔕  $name: muted" else "🔔  $name: shown") {
                    NotifForwarder.setMuted(this, pkg, !muted); render()
                }, ui.full())
            }
        }
    }

    private fun askToTurnOn() {
        AlertDialog.Builder(this)
            .setTitle("Show notifications on your other device?")
            .setMessage("While your phone and tablet are connected, DexCast sends each new notification (app, title, text and icon) " +
                "to the other device over your Wi-Fi. You can reply and swipe them away there.\n\n" +
                "Android calls this Notification access. Nothing is saved or sent anywhere else. You can mute apps or turn this off here any time.")
            .setPositiveButton("Turn on") { _, _ ->
                NotifForwarder.setOn(this, true)
                if (!NotifForwarder.hasAccess(this)) NotifForwarder.openAccessSettings(this)
                render()
            }
            .setNegativeButton("Not now", null)
            .show()
    }
}
