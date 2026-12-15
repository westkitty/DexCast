package com.westkitty.dexcast.tablet

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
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
    private val scan = LanServiceDiscovery(nsd, PeerDefaults.SERVICE_TYPE, { discoverProblem = it }) { services ->
        onChange(services.mapNotNull { info ->
            val address = dexCastAddress(info) ?: return@mapNotNull null
            val attrs = info.attributes
            val id = attrs[PeerDefaults.ATTR_ID]?.toString(Charsets.UTF_8) ?: return@mapNotNull null
            if (!PeerId.isValid(id) || id == myId) return@mapNotNull null
            val name = cleanPeerName(attrs[PeerDefaults.ATTR_NAME]?.toString(Charsets.UTF_8))
                ?: info.serviceName.removePrefix("DexCast ").ifBlank { "Android device" }
            PeerDevice(id, name, address, info.port)
        }.distinctBy { it.id })
    }
    private var registration: NsdManager.RegistrationListener? = null

    private var started = false

    fun start(invitePort: Int) {
        if (started) return
        started = true
        multicast.acquire()
        if (advertise) register(invitePort)
        if (discover) scan.start()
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

    fun stop() {
        scan.stop()
        registration?.let { try { nsd.unregisterService(it) } catch (_: Exception) {} }
        registration = null
        started = false
        if (multicast.isHeld) multicast.release()
    }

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
