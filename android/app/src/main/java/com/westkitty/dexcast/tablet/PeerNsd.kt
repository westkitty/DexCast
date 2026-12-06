package com.westkitty.dexcast.tablet

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log

/** A phone or tablet with DexCast's Phone-and-tablet screen open, found on this Wi-Fi. */
data class PeerDevice(val id: String, val name: String, val host: String, val port: Int)

/**
 * v6: advertises this device as `_dexpeer._tcp` (TXT id + name) and finds the other one.
 * Callbacks arrive on the main thread. Our own advertisement is filtered out by id.
 */
class PeerNsd(context: Context, private val myId: String, private val myName: String,
              /** v7: the receiver service advertises; the screen only looks for the other device. */
              private val advertise: Boolean = true, private val discover: Boolean = true,
              private val onChange: (List<PeerDevice>) -> Unit) {
    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val multicast = wifi.createMulticastLock("dexcast-peer-mdns").apply { setReferenceCounted(false) }
    private val main = Handler(Looper.getMainLooper())
    private val found = LinkedHashMap<String, PeerDevice>()   // serviceName -> device
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var discovery: NsdManager.DiscoveryListener? = null
    private var registration: NsdManager.RegistrationListener? = null

    private var started = false

    fun start(invitePort: Int) {
        if (started) return
        started = true
        multicast.acquire()
        if (advertise) register(invitePort)
        if (discover) discover()
    }

    private fun register(invitePort: Int) {
        val reg = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { advertiseProblem = "" }
            override fun onRegistrationFailed(i: NsdServiceInfo, e: Int) {
                Log.w("DexPeer", "mDNS registration failed $e"); advertiseProblem = "Couldn't announce this device on Wi-Fi (error $e)."
            }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, e: Int) {}
        }
        val info = NsdServiceInfo().apply {
            serviceName = "DexCast $myName"
            serviceType = PeerDefaults.SERVICE_TYPE
            port = invitePort
            setAttribute(PeerDefaults.ATTR_ID, myId)
            setAttribute(PeerDefaults.ATTR_NAME, myName.take(PeerDefaults.MAX_NAME))
        }
        try { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, reg); registration = reg }
        catch (e: Exception) { Log.w("DexPeer", "register", e); advertiseProblem = "Couldn't announce this device: ${e.message}" }
    }

    private fun discover() {
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) { discoverProblem = "" }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                discoverProblem = "Wi-Fi search failed (error $errorCode). Type the other device's address instead."
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) { main.post { toResolve.addLast(info); resolveNext() } }
            override fun onServiceLost(info: NsdServiceInfo) { main.post { if (found.remove(info.serviceName) != null) publish() } }
        }
        discovery = l
        try { nsd.discoverServices(PeerDefaults.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l) }
        catch (e: Exception) { Log.w("DexPeer", "discover", e); discoverProblem = "Wi-Fi search failed: ${e.message}" }
    }

    fun stop() {
        discovery?.let { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        registration?.let { try { nsd.unregisterService(it) } catch (_: Exception) {} }
        discovery = null; registration = null; started = false
        if (multicast.isHeld) multicast.release()
        found.clear(); toResolve.clear(); resolving = false
    }

    // NsdManager resolves one service at a time.
    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val next = toResolve.removeFirstOrNull() ?: return
        resolving = true
        nsd.resolveService(next, object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) { main.post { resolving = false; resolveNext() } }
            override fun onServiceResolved(info: NsdServiceInfo) {
                // v7.2: Android 14+ can list several addresses (IPv6 link-local first); prefer IPv4 on the LAN.
                val all = if (Build.VERSION.SDK_INT >= 34) info.hostAddresses else listOfNotNull(info.host)
                val ip = preferredLanAddress(all.ifEmpty { listOfNotNull(info.host) })?.hostAddress
                val attrs = info.attributes ?: emptyMap()
                val id = attrs[PeerDefaults.ATTR_ID]?.toString(Charsets.UTF_8)
                val name = cleanPeerName(attrs[PeerDefaults.ATTR_NAME]?.toString(Charsets.UTF_8))
                    ?: info.serviceName.removePrefix("DexCast ").ifBlank { "Android device" }
                main.post {
                    resolving = false
                    if (ip != null && PeerId.isValid(id) && id != myId) { found[info.serviceName] = PeerDevice(id!!, name, ip, info.port); publish() }
                    resolveNext()
                }
            }
        })
    }

    private fun publish() = onChange(found.values.distinctBy { it.id })

    companion object {
        /** v7.2: shown on screen (no logs on the phone): why this device may be invisible / blind on Wi-Fi. */
        @Volatile var advertiseProblem = ""
        @Volatile var discoverProblem = ""
    }
}

/** v7.2: what to show on screen when discovery or announcing failed. */
object NsdProblems {
    fun text(): String = listOf(PeerNsd.advertiseProblem, PeerNsd.discoverProblem).filter { it.isNotEmpty() }.joinToString("\n")
}
