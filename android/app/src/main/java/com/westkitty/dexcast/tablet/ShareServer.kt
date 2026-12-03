package com.westkitty.dexcast.tablet

import org.json.JSONObject
import java.io.InputStream
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketAddress
import java.net.SocketTimeoutException
import java.security.SecureRandom

/**
 * Network side of "Tablet -> Mac". Plain java.net so it runs in JVM unit tests.
 * One viewer at a time; a new successful hello replaces the old viewer.
 */
class ShareServer(
    private val gate: PairingGate,
    private val listener: Listener,
    private val trust: DeviceTrust = DeviceTrust(),
    private val controlPort: Int = ShareDefaults.CONTROL_PORT,
    private val udpPort: Int = ShareDefaults.UDP_PORT,
    private val isAllowed: (InetAddress) -> Boolean = ::isLanAddress,
    private val bindAddress: InetAddress? = null,
    private val silenceTimeoutMs: Int = ShareDefaults.SILENCE_TIMEOUT_MS,
) {
    interface Listener {
        fun onInput(e: InputEvent)
        fun onKeyframeRequested()
        fun onViewerChanged(name: String?)
        fun onPairingRejected() {}
        fun onTrusted(token: String, issuedNew: Boolean) {}
        fun onForgotten() {}
    }

    /** What the encoder produces; set before start(). */
    @Volatile var codec = "hevc"
    @Volatile var fps = 60
    @Volatile var width = 2960
    @Volatile var height = 1848
    @Volatile var screenName = "Galaxy Tab"

    private class Viewer(val socket: Socket, val out: OutputStream, val token: Long, val name: String) {
        @Volatile var videoTarget: SocketAddress? = null
    }

    private val rng = SecureRandom()
    private val fragmenter = Fragmenter()
    private var server: ServerSocket? = null
    private var udp: DatagramSocket? = null
    @Volatile private var viewer: Viewer? = null
    @Volatile private var running = false
    private var frameSeq = 0L
    var framesSent = 0L; private set

    val boundControlPort get() = server?.localPort ?: -1
    val boundUdpPort get() = udp?.localPort ?: -1
    val hasViewer get() = viewer?.videoTarget != null

    fun start() {
        running = true
        server = ServerSocket().apply { reuseAddress = true; bind(InetSocketAddress(bindAddress, controlPort)) }
        udp = DatagramSocket(null).apply {
            reuseAddress = true
            bind(InetSocketAddress(bindAddress, udpPort))
            try { trafficClass = 0xA0 } catch (_: Exception) {}   // DSCP CS5 (video), best effort
            sendBufferSize = 4 shl 20
        }
        thread("share-accept") { acceptLoop() }
        thread("share-udp") { udpLoop() }
    }

    fun stop() {
        running = false
        dropViewer(null)
        try { server?.close() } catch (_: Exception) {}
        try { udp?.close() } catch (_: Exception) {}
    }

    /** Encoder thread: sends one Annex B frame to the current viewer, if any. */
    fun sendFrame(data: ByteArray, keyframe: Boolean, parameterSets: Boolean, captureUs: Long, encodeUs: Long) {
        val v = viewer ?: return
        val target = v.videoTarget ?: return
        val sock = udp ?: return
        val seq: Long
        synchronized(this) { frameSeq = (frameSeq + 1) and 0xFFFFFFFFL; seq = frameSeq }
        try {
            for (p in fragmenter.packets(data, 0, seq, keyframe, parameterSets, captureUs, encodeUs)) {
                sock.send(DatagramPacket(p, p.size, target))
            }
            framesSent++
        } catch (_: Exception) {
        }
    }

    private fun thread(name: String, body: () -> Unit) = Thread(body, name).apply { isDaemon = true; start() }

    private fun acceptLoop() {
        while (running) {
            val s = try { server!!.accept() } catch (_: Exception) { break }
            if (!isAllowed(s.inetAddress)) { s.close(); continue }
            thread("share-control") { controlLoop(s) }
        }
    }

    private fun send(out: OutputStream, o: JSONObject) {
        val bytes = Control.frame(o)
        synchronized(out) { out.write(bytes); out.flush() }
    }

    private fun controlLoop(s: Socket) {
        var me: Viewer? = null
        try {
            s.tcpNoDelay = true
            s.soTimeout = silenceTimeoutMs
            val input: InputStream = s.getInputStream()
            val out = s.getOutputStream()
            val deframer = StreamDeframer(4, 64 * 1024)
            val buf = ByteArray(16 * 1024)
            while (running) {
                val n = try { input.read(buf) } catch (_: SocketTimeoutException) { break }
                if (n < 0) break
                for (body in deframer.push(buf, n)) {
                    val o = try { JSONObject(String(body, Charsets.UTF_8)) } catch (_: Exception) { continue }
                    when (o.optString("type")) {
                        "hello" -> {
                            val h = o.optJSONObject("hello") ?: continue
                            when (val r = trust.accept(h.optString("deviceToken").ifEmpty { null },
                                                       h.optString("pairCode").ifEmpty { null },
                                                       gate, System.currentTimeMillis())) {
                                is DeviceTrust.Result.Accepted -> {
                                    val v = Viewer(s, out, rng.nextLong(), h.optString("name", "Mac"))
                                    val old = viewer
                                    viewer = v; me = v
                                    if (old != null && old.socket !== s) try { old.socket.close() } catch (_: Exception) {}
                                    send(out, ShareControl.welcome(v.token, boundUdpPort, codec, fps, screenName, width, height, r.token))
                                    listener.onTrusted(r.token, r.issuedNew)
                                    listener.onViewerChanged(v.name)
                                }
                                DeviceTrust.Result.Rejected -> {
                                    listener.onPairingRejected()
                                    send(out, ShareControl.reject("wrong pairing code")); return
                                }
                                DeviceTrust.Result.LockedOut -> {
                                    listener.onPairingRejected()
                                    send(out, ShareControl.reject("too many wrong codes; wait 30 seconds")); return
                                }
                                DeviceTrust.Result.UnknownDevice -> {
                                    send(out, ShareControl.reject("unknown device")); return
                                }
                            }
                        }
                        "revoke" -> if (me != null && viewer === me) {
                            trust.forget()
                            listener.onForgotten()
                            return
                        }
                        "ping" -> send(out, ShareControl.pong(o.optLong("t"), System.nanoTime() / 1000))
                        "keyframe" -> if (me != null) listener.onKeyframeRequested()
                        else -> if (me != null && viewer === me) ShareControl.parseInput(o)?.let(listener::onInput)
                    }
                }
            }
        } catch (_: Exception) {
        } finally {
            try { s.close() } catch (_: Exception) {}
            me?.let { dropViewer(it) }
        }
    }

    private fun dropViewer(v: Viewer?) {
        val cur = viewer ?: return
        if (v != null && cur !== v) return
        viewer = null
        try { cur.socket.close() } catch (_: Exception) {}
        listener.onViewerChanged(null)
    }

    private fun udpLoop() {
        val buf = ByteArray(64)
        val p = DatagramPacket(buf, buf.size)
        while (running) {
            try { udp!!.receive(p) } catch (_: Exception) { if (!running) break else continue }
            if (p.length != ClientHello.SIZE || !isAllowed(p.address)) continue
            if (String(buf, 0, 4, Charsets.US_ASCII) != "DMC1") continue
            var token = 0L
            for (i in 4 until 12) token = (token shl 8) or (buf[i].toLong() and 0xFF)
            val v = viewer ?: continue
            if (token != v.token) continue
            val first = v.videoTarget == null
            v.videoTarget = p.socketAddress
            if (first) listener.onKeyframeRequested()
        }
    }
}
