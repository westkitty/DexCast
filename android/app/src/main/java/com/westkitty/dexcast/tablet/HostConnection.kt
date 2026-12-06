package com.westkitty.dexcast.tablet

import android.util.Log
import org.json.JSONObject
import java.io.InputStream
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket

/**
 * Talks to dexcast-tablet-host: TCP control channel plus a video channel that is
 * UDP on Wi-Fi or a length-prefixed TCP stream over USB (adb reverse to 127.0.0.1).
 * All callbacks arrive on background threads.
 */
class HostConnection(
    private val host: String,
    private val port: Int,
    private val pairCode: String,
    private val deviceName: String,
    private val maxWidth: Int,
    private val maxHeight: Int,
    private val maxFps: Int,
    private val usb: Boolean,
    private val listener: Listener,
    /** v5: the token the Mac handed out last time, so no code is needed. */
    private val token: String? = null,
    /** v5: hello proto; 4 for 1.4 Macs, 3 when a v4 Mac refused 4. */
    private val proto: Int = Proto14.HELLO_PROTO,
    /** v5: ask the Mac to turn its display on (wake-and-connect). */
    private val wake: Boolean = true,
    private val autoQuality: Boolean = true,
    /** v6: extra hello keys (the Phone-and-tablet receiver adds "peer": true and its id). */
    private val helloExtras: JSONObject? = null,
    /** v6: how error messages name the other side ("the Mac" unless it's a phone or tablet). */
    private val who: String = "the Mac",
) {
    interface Listener {
        fun onWelcome(w: Welcome)
        fun onState(both: Boolean, stream: Int)
        fun onPacket(data: ByteArray, len: Int, arrivalUs: Long)
        /** cause tells the activity whether an automatic reconnect makes sense. */
        fun onClosed(reason: String, cause: ReconnectPolicy.Cause)
        /** v5: the Mac gave this tablet a token / told us its MAC address / its current mode. */
        fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) {}
        /** v5: raw audio for the recorder (PCM16). */
        fun onAudio(p: AudioPacket) {}
        /** v5: the Mac is restarting the session (Extend toggled, window cast changed). */
        fun onRestart(reason: String) {}
        /** v6: any control message this class doesn't handle itself (e.g. "size", "peer-control"). */
        fun onControl(o: JSONObject) {}
    }

    /** v7 B: this is a phone<->tablet viewer (hello has peer:true), so notifications/clipboard/files ride on it. */
    private val isPeer = helloExtras?.optBoolean(PeerDefaults.HELLO_PEER, false) == true
    private val peerLink = object : PeerLink {
        override val peerName get() = who
        override val peerFeatures get() = features
        override fun send(o: JSONObject): Boolean { if (closed) return false; this@HostConnection.send(o); return true }
        override fun sendFile(name: String, size: Long, open: () -> InputStream): Boolean =
            FileSend.send(name, size, open, ::sendAndWait) != null
    }

    /** What the Mac said it supports (welcome.features). Empty for v3 Macs. */
    @Volatile var features: Set<String> = emptySet(); private set
    fun has(f: String) = f in features

    val clock = ClockSync()
    @Volatile private var closed = false
    private var control: Socket? = null
    private var controlOut: OutputStream? = null
    private var udp: DatagramSocket? = null
    private var tcpVideo: Socket? = null
    private val threads = ArrayList<Thread>()
    @Volatile var bytesReceived = 0L

    private val audio = AudioPlayer()

    fun start() {
        thread("dexcast-control") { runControl() }
    }

    fun close(reason: String = "Disconnected", cause: ReconnectPolicy.Cause = ReconnectPolicy.Cause.NETWORK) {
        synchronized(this) { if (closed) return; closed = true }
        try { control?.close() } catch (_: Exception) {}
        try { udp?.close() } catch (_: Exception) {}
        try { tcpVideo?.close() } catch (_: Exception) {}
        try { audio.close() } catch (_: Exception) {}
        sender.shutdown()
        if (isPeer) PeerBus.detach(peerLink)
        listener.onClosed(reason, cause)
    }

    fun select(both: Boolean, stream: Int) = send(Control.select(both, stream))

    /** Sends a 1.4 message only when the Mac listed [feature]: v4 Macs drop the connection on unknown types. */
    fun sendIf(feature: String, o: JSONObject) { if (has(feature)) send(o) }
    fun sendRaw(o: JSONObject) = send(o)
    fun requestKeyframe(stream: Int) = send(Control.keyframe(stream))

    private val sender = java.util.concurrent.Executors.newSingleThreadExecutor()

    /** v7 B: write one message and wait until it's on the socket (file chunks: back-pressure, no queue build-up). */
    fun sendAndWait(o: JSONObject): Boolean {
        val out = controlOut ?: return false
        if (closed) return false
        val bytes = Control.frame(o)
        return try { sender.submit { out.write(bytes); out.flush() }.get(); true } catch (e: Exception) { close("Connection lost"); false }
    }

    private fun send(o: JSONObject) {
        val out = controlOut ?: return
        val bytes = Control.frame(o)
        sender.execute {
            try { out.write(bytes); out.flush() } catch (e: Exception) { close("Connection lost") }
        }
    }

    private fun thread(name: String, body: () -> Unit) {
        val t = Thread({
            try { body() } catch (e: Exception) {
                if (!closed) {
                    Log.w("DexCast", "$name failed", e)
                    close(when (e) {
                        is java.net.SocketTimeoutException -> "No reply from $who"
                        is java.net.ConnectException -> if (who == "the Mac") "Can't reach the Mac (is Cast to Tablet running?)" else "Can't reach $who"
                        else -> e.message ?: "Connection error"
                    })
                }
            }
        }, name)
        t.isDaemon = true
        synchronized(threads) { threads.add(t) }
        t.start()
    }

    private fun nowUs() = System.nanoTime() / 1000

    private fun runControl() {
        val s = Socket()
        s.tcpNoDelay = true
        s.trafficClass = 0xA0   // DSCP CS5 (video): Wi-Fi WMM "video" access category
        s.connect(InetSocketAddress(host, port), 4000)
        // The host answers our 500 ms pings, so silence means the link is dead (Wi-Fi drop,
        // Mac asleep). Without a read timeout a dead link would block forever and never reconnect.
        // Longer before the welcome: the host may be starting capture or waiting on a permission.
        s.soTimeout = 10_000
        control = s
        controlOut = s.getOutputStream()
        val hello = Control.hello(pairCode, deviceName, maxWidth, maxHeight, maxFps, usb)
        hello.getJSONObject("hello").apply {
            put("proto", proto)
            if (!token.isNullOrEmpty()) put("deviceToken", token)
            if (proto >= Proto14.HELLO_PROTO) {
                put("wake", wake)
                if (autoQuality) put("quality", "auto")
            }
            helloExtras?.let { x -> for (k in x.keys()) put(k, x.get(k)) }
            if (isPeer && !has(ProtoB.HELLO_PEER_FEATURES)) put(ProtoB.HELLO_PEER_FEATURES, org.json.JSONArray(ProtoB.PEER_FEATURES))
        }
        controlOut!!.write(Control.frame(hello))
        controlOut!!.flush()
        val input: InputStream = s.getInputStream()
        val deframer = StreamDeframer(4, 64 * 1024)
        val buf = ByteArray(16 * 1024)
        while (!closed) {
            val n = input.read(buf)
            if (n < 0) { close(if (who == "the Mac") "The Mac closed the connection" else "${who.replaceFirstChar { it.uppercase() }} stopped sharing"); return }
            for (m in deframer.push(buf, n)) handleControl(JSONObject(String(m, Charsets.UTF_8)))
        }
    }

    private fun handleControl(o: JSONObject) {
        when (o.optString("type")) {
            "welcome" -> {
                val w = Control.parseWelcome(o)
                val inner = o.getJSONObject("welcome")
                features = inner.optJSONArray("features")?.let { a -> (0 until a.length()).map { a.getString(it) }.toSet() } ?: emptySet()
                listener.onTrust(w.trust, inner.optString("mac", "").ifEmpty { null }, inner.optString("mode", "").ifEmpty { null }, features)
                control?.soTimeout = 3_000
                listener.onWelcome(w)
                if (isPeer) PeerBus.attach(peerLink)
                if (usb) thread("dexcast-tcp-video") { runTcpVideo(w) } else thread("dexcast-udp-video") { runUdp(w) }
                thread("dexcast-ping") {
                    while (!closed) {
                        send(Control.ping(nowUs()))
                        Thread.sleep(500)
                    }
                }
            }
            "pong" -> clock.add(o.getLong("t"), o.getLong("host"), nowUs())
            "state" -> Control.parseState(o).let { (both, stream) -> listener.onState(both, stream) }
            "reject" -> close(o.optString("reason", "The Mac refused the connection"), ReconnectPolicy.Cause.REJECTED)
            "restart" -> {
                val why = o.optString("reason", "Changing mode")
                listener.onRestart(why)
                close(why, ReconnectPolicy.Cause.NETWORK)
            }
            else -> if (!(isPeer && o.optString("type") in ProtoB.PEER_BUS_TYPES && PeerBus.incoming(o, peerLink))) listener.onControl(o)
        }
    }

    private fun runUdp(w: Welcome) {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY)
        val sock = DatagramSocket()
        sock.receiveBufferSize = 4 * 1024 * 1024
        sock.trafficClass = 0xA0
        udp = sock
        val addr = InetAddress.getByName(host)
        val hello = ClientHello.encode(w.session)
        // Keepalive: the host only sends to an address that presented the session token.
        thread("dexcast-udp-hello") {
            while (!closed) {
                sock.send(DatagramPacket(hello, hello.size, addr, w.udpPort))
                Thread.sleep(1000)
            }
        }
        val buf = ByteArray(65536)
        val pkt = DatagramPacket(buf, buf.size)
        while (!closed) {
            pkt.setLength(buf.size)
            sock.receive(pkt)
            if (AudioPacket.isAudio(buf, pkt.length)) {
                // v4: Mac audio rides the same UDP socket as the video.
                if (Control.macAudio) AudioPacket.decode(buf, pkt.length)?.let { audio.play(it); listener.onAudio(it) }
                continue
            }
            bytesReceived += pkt.length
            listener.onPacket(buf, pkt.length, nowUs())
        }
    }

    private fun runTcpVideo(w: Welcome) {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY)
        val s = Socket()
        s.tcpNoDelay = true
        s.receiveBufferSize = 2 * 1024 * 1024
        s.connect(InetSocketAddress(host, w.tcpVideoPort), 4000)
        tcpVideo = s
        s.getOutputStream().apply { write(ClientHello.encode(w.session)); flush() }
        val input = s.getInputStream()
        val deframer = StreamDeframer(2, 0xFFFF)
        val buf = ByteArray(256 * 1024)
        while (!closed) {
            val n = input.read(buf)
            if (n < 0) { close("USB video stream ended"); return }
            bytesReceived += n
            val now = nowUs()
            for (p in deframer.push(buf, n)) listener.onPacket(p, p.size, now)
        }
    }
}
