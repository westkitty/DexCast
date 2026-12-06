package com.westkitty.dexcast.tablet

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.security.MessageDigest

/** Something the phone remote can drive: a tablet with "Let a phone control this" on, or a Mac running DexCast. */
data class RemoteTarget(val isMac: Boolean, val key: String, val name: String, val host: String, val port: Int)

/** v7: finds `_dexremote._tcp` (Android) and `_dexmirror._tcp` (Mac host) on this Wi-Fi. Callbacks on the main thread. */
class RemoteNsd(context: Context, private val myId: String, private val onChange: (List<RemoteTarget>) -> Unit) {
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val multicast = wifi.createMulticastLock("dexcast-remote-mdns").apply { setReferenceCounted(false) }
    private val main = Handler(Looper.getMainLooper())
    private val found = LinkedHashMap<String, RemoteTarget>()
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private val listeners = ArrayList<NsdManager.DiscoveryListener>()

    fun start() {
        if (listeners.isNotEmpty()) return
        multicast.acquire()
        for (type in listOf(RemoteControl.SERVICE_TYPE, "_dexmirror._tcp.")) {
            val l = object : NsdManager.DiscoveryListener {
                override fun onDiscoveryStarted(serviceType: String) {}
                override fun onDiscoveryStopped(serviceType: String) {}
                override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {}
                override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
                override fun onServiceFound(info: NsdServiceInfo) { main.post { toResolve.addLast(info); resolveNext() } }
                override fun onServiceLost(info: NsdServiceInfo) { main.post { if (found.remove(info.serviceName) != null) onChange(found.values.toList()) } }
            }
            try { nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, l); listeners += l } catch (e: Exception) { Log.w("DexRemote", "discover", e) }
        }
    }

    fun stop() {
        listeners.forEach { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        listeners.clear()
        if (multicast.isHeld) multicast.release()
        found.clear(); toResolve.clear(); resolving = false
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val next = toResolve.removeFirstOrNull() ?: return
        resolving = true
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) { main.post { resolving = false; resolveNext() } }
            override fun onServiceResolved(info: NsdServiceInfo) {
                main.post {
                    resolving = false
                    targetOf(info)?.let { found[info.serviceName] = it; onChange(found.values.toList()) }
                    resolveNext()
                }
            }
        })
    }

    private fun targetOf(info: NsdServiceInfo): RemoteTarget? {
        val host = info.host?.hostAddress ?: return null
        val isMac = info.serviceType.contains("dexmirror")
        return if (isMac) {
            val name = info.serviceName.removePrefix("DexCast on ").ifEmpty { "Mac" }
            RemoteTarget(true, macKey(info.serviceName), name, host, info.port)
        } else {
            val id = info.attributes[PeerDefaults.ATTR_ID]?.let { String(it, Charsets.UTF_8) }?.takeIf { PeerId.isValid(it) } ?: return null
            if (id == myId) return null
            val name = cleanPeerName(info.attributes[PeerDefaults.ATTR_NAME]?.let { String(it, Charsets.UTF_8) }) ?: "Tablet"
            RemoteTarget(false, id, name, host, info.port)
        }
    }

    companion object {
        /** A token-book key for a Mac (its Bonjour name, hashed into the PeerId alphabet). */
        fun macKey(serviceName: String): String =
            "mac-" + MessageDigest.getInstance("SHA-256").digest(serviceName.toByteArray()).joinToString("") { String.format("%02x", it) }.take(24)
    }
}
