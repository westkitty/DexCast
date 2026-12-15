package com.westkitty.dexcast.tablet

import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper

/** Resolves services on one scan at a time and ignores callbacks from a stopped scan. */
internal class LanServiceDiscovery(
    private val nsd: NsdManager,
    private val type: String,
    private val onStatus: (String) -> Unit,
    private val onChange: (List<NsdServiceInfo>) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val visible = LinkedHashMap<String, NsdServiceInfo>()
    private val resolved = LinkedHashMap<String, NsdServiceInfo>()
    private val queued = ArrayDeque<Pair<NsdServiceInfo, Int>>()
    private var listener: NsdManager.DiscoveryListener? = null
    private var generation = 0
    private var resolving = false

    fun start() {
        if (listener != null) return
        val scan = ++generation
        val callback = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {
                main.post { if (scan == generation) onStatus("") }
            }

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                main.post {
                    if (scan == generation) failed()
                }
            }

            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}

            override fun onServiceFound(info: NsdServiceInfo) {
                main.post {
                    if (scan != generation || info.serviceName in visible) return@post
                    visible[info.serviceName] = info
                    queued.addLast(info to 0)
                    resolveNext(scan)
                }
            }

            override fun onServiceLost(info: NsdServiceInfo) {
                main.post {
                    if (scan != generation) return@post
                    visible.remove(info.serviceName)
                    if (resolved.remove(info.serviceName) != null) onChange(resolved.values.toList())
                }
            }
        }
        listener = callback
        try { nsd.discoverServices(type, NsdManager.PROTOCOL_DNS_SD, callback) }
        catch (_: Exception) { failed() }
    }

    fun stop() {
        generation++
        listener?.let { try { nsd.stopServiceDiscovery(it) } catch (_: Exception) {} }
        listener = null
        queued.clear()
        visible.clear()
        resolved.clear()
        resolving = false
    }

    private fun failed() {
        stop()
        onChange(emptyList())
        onStatus("Wi-Fi search couldn't start. Try again or enter the address.")
    }

    @Suppress("DEPRECATION")
    private fun resolveNext(scan: Int) {
        if (scan != generation || resolving) return
        while (queued.isNotEmpty()) {
            val (info, attempt) = queued.removeFirst()
            val name = info.serviceName
            if (visible[name] !== info) continue
            resolving = true
            fun finish(value: NsdServiceInfo?) {
                main.post {
                    if (scan != generation) return@post
                    resolving = false
                    if (visible[name] === info) {
                        if (value != null) {
                            resolved[name] = value
                            onChange(resolved.values.toList())
                        } else if (attempt < 2) {
                            main.postDelayed({
                                if (scan == generation && visible[name] === info && name !in resolved) {
                                    queued.addLast(info to attempt + 1)
                                    resolveNext(scan)
                                }
                            }, 300L * (attempt + 1))
                        }
                    }
                    resolveNext(scan)
                }
            }
            try {
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(info: NsdServiceInfo, errorCode: Int) = finish(null)
                    override fun onServiceResolved(info: NsdServiceInfo) = finish(info)
                })
            } catch (_: Exception) { finish(null) }
            return
        }
    }
}
