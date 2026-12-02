package com.westkitty.dexcast.tablet

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper

/** Finds DexCast hosts on the LAN via mDNS (Bonjour) service "_dexmirror._tcp". */
class Discovery(context: Context, private val onChange: (List<Pair<String, String>>) -> Unit) {
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val multicast = wifi.createMulticastLock("dexcast-mdns").apply { setReferenceCounted(false) }
    private val main = Handler(Looper.getMainLooper())
    private val found = LinkedHashMap<String, String>()   // name -> "ip:port"
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var listener: NsdManager.DiscoveryListener? = null

    fun start() {
        if (listener != null) return
        multicast.acquire()
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) { main.post { enqueue(info) } }
            override fun onServiceLost(info: NsdServiceInfo) {
                main.post { found.remove(info.serviceName); publish() }
            }
        }
        listener = l
        nsd.discoverServices(Wire.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l)
    }

    fun stop() {
        listener?.let { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        listener = null
        if (multicast.isHeld) multicast.release()
    }

    private fun enqueue(info: NsdServiceInfo) {
        toResolve.addLast(info)
        resolveNext()
    }

    // NsdManager can only resolve one service at a time.
    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val next = toResolve.removeFirstOrNull() ?: return
        resolving = true
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) {
                main.post { resolving = false; resolveNext() }
            }
            override fun onServiceResolved(info: NsdServiceInfo) {
                val ip = info.host?.hostAddress
                main.post {
                    resolving = false
                    if (ip != null) { found[info.serviceName] = "$ip:${info.port}"; publish() }
                    resolveNext()
                }
            }
        })
    }

    private fun publish() = onChange(found.entries.map { it.key to it.value })
}
