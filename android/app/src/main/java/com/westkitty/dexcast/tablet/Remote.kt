package com.westkitty.dexcast.tablet

import org.json.JSONObject
import java.io.InputStream
import java.io.OutputStream
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.Executors

/**
 * DexCast v7 item 5: the phone as a touchpad and keyboard (protocol 1.5 B).
 * The tablet runs [RemoteServer] on TCP 47121 (`_dexremote._tcp`) while "Let a phone control this tablet" is on;
 * the phone's [RemoteClient] talks to it, or to the Mac host on 47100 with the same messages.
 * Plain java.net so both run in JVM unit tests.
 */
class RemoteServer(
    private val gate: PairingGate,
    private val trust: DeviceTrust,
    private val listener: Listener,
    private val port: Int = RemoteControl.PORT,
    private val isAllowed: (InetAddress) -> Boolean = ::isLanAddress,
    private val bindAddress: InetAddress? = null,
    private val silenceTimeoutMs: Int = ShareDefaults.SILENCE_TIMEOUT_MS,
) {
    interface Listener {
        fun onEvent(e: RemoteEvent)
        fun onConnected(name: String) {}
        fun onDisconnected() {}
        fun onTrusted(token: String, issuedNew: Boolean) {}
        fun onForgotten() {}
        fun onPairingRejected() {}
        /** Name and screen size put in the welcome. */
        fun screen(): Triple<String, Int, Int> = Triple("Android", 1920, 1080)
    }

    private var server: ServerSocket? = null
    @Volatile private var running = false
    @Volatile private var client: Socket? = null
    val boundPort get() = server?.localPort ?: -1
    val connected get() = client != null

    fun start() {
        server = ServerSocket().apply { reuseAddress = true; bind(InetSocketAddress(bindAddress, port)) }
        running = true
        Thread({ acceptLoop() }, "remote-accept").apply { isDaemon = true; start() }
    }

    fun stop() {
        running = false
        try { server?.close() } catch (_: Exception) {}
        try { client?.close() } catch (_: Exception) {}
    }

    private fun acceptLoop() {
        while (running) {
            val s = try { server!!.accept() } catch (_: Exception) { break }
            if (!isAllowed(s.inetAddress)) { try { s.close() } catch (_: Exception) {}; continue }
            Thread({ loop(s) }, "remote-conn").apply { isDaemon = true; start() }
        }
    }

    private fun send(out: OutputStream, o: JSONObject) { val b = Control.frame(o); synchronized(out) { out.write(b); out.flush() } }

    private fun loop(s: Socket) {
        var me = false
        try {
            s.tcpNoDelay = true
            s.soTimeout = silenceTimeoutMs
            val input: InputStream = s.getInputStream()
            val out = s.getOutputStream()
            val d = StreamDeframer(4, 64 * 1024)
            val buf = ByteArray(8192)
            while (running) {
                val n = try { input.read(buf) } catch (_: SocketTimeoutException) { break }
                if (n < 0) break
                for (body in d.push(buf, n)) {
                    val o = try { JSONObject(String(body, Charsets.UTF_8)) } catch (_: Exception) { continue }
                    when (o.optString("type")) {
                        "hello" -> {
                            val h = o.optJSONObject("hello") ?: return
                            if (!h.optBoolean("remote", false) || h.optInt("proto") != RemoteControl.HELLO_PROTO) {
                                send(out, ShareControl.reject("Unsupported protocol ${h.optInt("proto")}")); return
                            }
                            when (val r = trust.accept(h.optString("deviceToken").ifEmpty { null }, h.optString("pairCode").ifEmpty { null },
                                gate, System.currentTimeMillis())) {
                                is DeviceTrust.Result.Accepted -> {
                                    val old = client
                                    client = s; me = true
                                    if (old != null && old !== s) try { old.close() } catch (_: Exception) {}
                                    val (name, w, h2) = listener.screen()
                                    // Record trust before the phone can see (and keep) the token, so a fast reconnect
                                    // never presents a token this side hasn't stored yet.
                                    listener.onTrusted(r.token, r.issuedNew)
                                    send(out, ShareControl.welcome(0, 0, "none", 0, name, w, h2, r.token, listOf(ProtoB.REMOTE)))
                                    listener.onConnected(cleanPeerName(h.optString("name")) ?: "Phone")
                                }
                                DeviceTrust.Result.Rejected -> { listener.onPairingRejected(); send(out, ShareControl.reject("wrong pairing code")); return }
                                DeviceTrust.Result.LockedOut -> { listener.onPairingRejected(); send(out, ShareControl.reject("too many wrong codes; wait 30 seconds")); return }
                                DeviceTrust.Result.UnknownDevice -> { send(out, ShareControl.reject("unknown device")); return }
                            }
                        }
                        "ping" -> send(out, ShareControl.pong(o.optLong("t"), System.nanoTime() / 1000))
                        "revoke" -> if (me && client === s) { trust.forget(); listener.onForgotten(); return }
                        else -> if (me && client === s) RemoteControl.parse(o)?.let(listener::onEvent)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            try { s.close() } catch (_: Exception) {}
            if (me && client === s) { client = null; listener.onDisconnected() }
        }
    }
}

/** The phone end of the remote. Callbacks arrive on background threads. */
class RemoteClient(
    private val host: String,
    private val port: Int,
    private val name: String,
    private val peerId: String,
    private val pairCode: String?,
    private val token: String?,
    private val listener: Listener,
) {
    interface Listener {
        /** target = the name in the welcome; token to keep for next time. */
        fun onWelcome(target: String, token: String?, features: Set<String>)
        /** rejected = the other side said no (wrong code, unknown device, too old), so don't retry by itself. */
        fun onClosed(reason: String, rejected: Boolean)
    }

    @Volatile private var closed = false
    @Volatile private var socket: Socket? = null
    private var out: OutputStream? = null
    private val sender = Executors.newSingleThreadExecutor()
    @Volatile var ready = false; private set

    fun start() { Thread({ run() }, "remote-client").apply { isDaemon = true; start() } }

    /** Queues a message (any thread). Dropped before the welcome. */
    fun send(o: JSONObject) {
        if (!ready || closed) return
        val o2 = out ?: return
        val b = Control.frame(o)
        try { sender.execute { try { o2.write(b); o2.flush() } catch (_: Exception) { close("Connection lost", false) } } } catch (_: Exception) {}
    }

    fun close(reason: String = "Closed", rejected: Boolean = false) {
        synchronized(this) { if (closed) return; closed = true }
        ready = false
        try { socket?.close() } catch (_: Exception) {}
        sender.shutdown()
        listener.onClosed(reason, rejected)
    }

    private fun run() {
        try {
            val s = Socket()
            socket = s
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(host, port), 4000)
            s.soTimeout = 10_000
            val o = s.getOutputStream(); out = o
            o.write(Control.frame(RemoteControl.hello(name, peerId, pairCode, token))); o.flush()
            val input = s.getInputStream()
            val d = StreamDeframer(4, 64 * 1024)
            val buf = ByteArray(8192)
            while (!closed) {
                val n = input.read(buf)
                if (n < 0) { close("The other device closed the remote", false); return }
                for (m in d.push(buf, n)) {
                    val msg = JSONObject(String(m, Charsets.UTF_8))
                    when (msg.optString("type")) {
                        "welcome" -> {
                            val w = msg.getJSONObject("welcome")
                            val target = w.optJSONArray("displays")?.optJSONObject(0)?.optString("name")?.ifEmpty { null } ?: "the other device"
                            val features = ProtoB.features(w.optJSONArray("features"))
                            if (ProtoB.REMOTE !in features) { close("That device needs the DexCast update for the remote", true); return }
                            s.soTimeout = 5_000
                            ready = true
                            listener.onWelcome(target, w.optString("trust").ifEmpty { null }, features)
                            Thread({ while (!closed) { send(Control.ping(System.nanoTime() / 1000)); try { Thread.sleep(1000) } catch (_: Exception) { break } } },
                                "remote-ping").apply { isDaemon = true; start() }
                        }
                        "reject" -> {
                            val r = msg.optString("reason", "refused")
                            close(if (r.startsWith("Unsupported protocol")) "That device needs the DexCast update for the remote" else r, true); return
                        }
                    }
                }
            }
        } catch (e: SocketTimeoutException) {
            close("No reply", false)
        } catch (e: java.net.ConnectException) {
            close("Can't reach it", false)
        } catch (e: Exception) {
            if (!closed) close(e.message ?: "Connection error", false)
        }
    }
}
