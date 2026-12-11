package com.westkitty.dexcast.tablet

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build

/** Finds DexCast Mac hosts on the local network. */
class Discovery(
    context: Context,
    onStatus: (String) -> Unit = {},
    onChange: (List<Pair<String, String>>) -> Unit,
) {
    private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val multicast = wifi.createMulticastLock("dexcast-mdns").apply { setReferenceCounted(false) }
    private val scan = LanServiceDiscovery(
        context.getSystemService(Context.NSD_SERVICE) as NsdManager, Wire.SERVICE_TYPE, onStatus,
    ) { services ->
        onChange(services.mapNotNull { info ->
            val address = dexCastAddress(info) ?: return@mapNotNull null
            val host = if (address.contains(':')) "[$address]" else address
            info.serviceName to "$host:${info.port}"
        }.distinctBy { it.second })
    }

    fun start() {
        if (!multicast.isHeld) multicast.acquire()
        scan.start()
    }

    fun stop() {
        scan.stop()
        if (multicast.isHeld) multicast.release()
    }
}

@Suppress("DEPRECATION")
internal fun dexCastAddress(info: NsdServiceInfo): String? {
    val addresses = if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
    return preferredLanAddress(addresses.ifEmpty { listOfNotNull(info.host) })?.hostAddress
}
