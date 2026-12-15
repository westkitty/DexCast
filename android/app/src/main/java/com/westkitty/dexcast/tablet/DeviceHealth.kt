package com.westkitty.dexcast.tablet

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.WifiManager
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import org.json.JSONObject

/** Q17: battery, temperature and Wi-Fi as Android reports them. A value Android doesn't give is left out (unknown on the Mac). */
object DeviceHealthProbe {
    const val FEATURE = "device-health"
    private val thermalNames = mapOf(0 to "none", 1 to "light", 2 to "moderate", 3 to "severe", 4 to "critical", 5 to "emergency", 6 to "shutdown")

    fun message(battery: Int?, charging: Boolean?, temperatureC: Double?, thermal: Int?, rssi: Int?, linkMbps: Int?): JSONObject {
        val body = JSONObject()
        battery?.takeIf { it in 0..100 }?.let { body.put("battery", it) }
        charging?.let { body.put("charging", it) }
        temperatureC?.takeIf { it in -40.0..120.0 }?.let { body.put("temperatureC", it) }
        thermal?.let { thermalNames[it] }?.let { body.put("thermal", it) }
        rssi?.takeIf { it in -127..-1 }?.let { body.put("wifiRssi", it) }
        linkMbps?.takeIf { it in 1..10_000 }?.let { body.put("linkMbps", it) }
        return JSONObject().put("type", "deviceHealth").put("deviceHealth", body)
    }

    fun read(ctx: Context): JSONObject {
        val b = ctx.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = b?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = b?.getIntExtra(BatteryManager.EXTRA_SCALE, -1) ?: -1
        val pct = if (level >= 0 && scale > 0) level * 100 / scale else null
        val plugged = b?.getIntExtra(BatteryManager.EXTRA_PLUGGED, -1) ?: -1
        val charging = if (plugged < 0) null else plugged != 0
        val tenths = b?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE) ?: Int.MIN_VALUE
        val temp = if (tenths == Int.MIN_VALUE) null else tenths / 10.0
        val thermal = if (Build.VERSION.SDK_INT >= 29) ctx.getSystemService(PowerManager::class.java)?.currentThermalStatus else null
        @Suppress("DEPRECATION")
        val info = try { ctx.applicationContext.getSystemService(WifiManager::class.java)?.connectionInfo } catch (_: Exception) { null }
        val rssi = info?.rssi?.takeIf { it < 0 && it > -127 }
        val link = info?.linkSpeed?.takeIf { it > 0 }
        return message(pct, charging, temp, thermal, rssi, link)
    }
}
