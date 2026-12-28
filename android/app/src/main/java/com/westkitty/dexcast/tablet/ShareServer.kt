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
    /** v6: pairing for Android receivers (Phone and tablet), kept apart so pairing a phone never unpairs the Mac. */
    private val peerTrust: DeviceTrust = DeviceTrust(),
) {
    interface Listener {
        fun onInput(e: InputEvent)
        fun onKeyframeRequested()
        fun onViewerChanged(name: String?)
        fun onPairingRejected() {}
        fun onTrusted(token: String, issuedNew: Boolean) {}
        fun onForgotten() {}
        // 1.3
        fun onQuality(p: QualityPreset) {}
        /** v5: the Mac asked for (or left) automatic quality. */
        fun onAutoQuality(on: Boolean) {}
        fun onClipboard(text: String) {}
        fun onViewerStats(s: Control13.Stats) {}
        fun onAudioWanted(on: Boolean) {}
        /** Where files dropped on the Mac viewer are saved; null = refuse. */
        fun incomingFiles(): IncomingFiles? = null
        fun onFileReceived(name: String, savedAs: String) {}
        fun onFileFailed(name: String, reason: String) {}
        fun onFileSent(name: String, ok: Boolean, reason: String?) {}
        // v6 (protocol 1.5): an Android receiver paired / revoked (the Mac uses onTrusted / onForgotten).
        fun onPeerTrusted(token: String, issuedNew: Boolean) {}
        fun onPeerForgotten() {}
        /** v7.2: the phone/tablet viewer pressed Stop. */
        fun onCastStop() {}
        /** v8: the viewer (Mac mixer) asked for the front/back camera or a flip. */
        fun onCameraCommand(cmd: String) {}
        fun onCameraSettings(settings: CameraSettings, stillCurrent: () -> Boolean) {}
    }

    /** Storage for files from the Mac (MediaStore Downloads/DexCast on the device, a temp dir in tests). */
    interface IncomingFiles { fun open(name: String, size: Long): Incoming }
    interface Incoming {
        fun write(b: ByteArray)
        /** Returns a human-readable location. */
        fun commit(): String
        fun abort()
    }

    /** What the encoder produces; set before start(). */
    @Volatile var codec = "hevc"
    @Volatile var fps = 60
    @Volatile var width = 2960
    @Volatile var height = 1848
    @Volatile var screenName = "Galaxy Tab"
    @Volatile var cameraControls = false
    /** This share can redraw a still screen on request, so a viewer may treat a lasting gap as a fault. */
    @Volatile var stillRefresh = false

    private class Viewer(val socket: Socket, val out: OutputStream, val token: Long, val name: String, val isPeer: Boolean = false, val cameraControls: Boolean = false) {
        @Volatile var videoTarget: SocketAddress? = null
        @Volatile var wantsAudio = false
        @Volatile var wantsHealth = false
        val files = HashMap<String, Pair<FileReceiver, Incoming>>()
        /** v7 B: this viewer as a PeerLink (Android viewers only), so notifications/clipboard/files can use it. */
        var link: PeerLink? = null
    }

    /** v7 B: the share server's end of a phone<->tablet link. */
    private inner class ServerLink(private val v: Viewer, override val peerFeatures: Set<String>, override val isMac: Boolean = false) : PeerLink {
        override val peerName get() = v.name
        override val secondary get() = this@ShareServer.cameraControls
        override fun send(o: JSONObject): Boolean = if (viewer !== v) false else try { this@ShareServer.send(v.out, o); true } catch (_: Exception) { false }
        override fun sendFile(name: String, size: Long, open: () -> InputStream): Boolean = viewer === v && this@ShareServer.sendFile(name, size, open)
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
    val viewerConnected get() = viewer != null
    /** v6: the current viewer is another Android device (Phone and tablet), not the Mac. */
    val viewerIsPeer get() = viewer?.isPeer == true
    private var audioSeq = 0L

    /** Sends a control message to the current viewer (any thread). Returns false with no viewer. */
    fun sendControl(o: JSONObject): Boolean {
        val v = viewer ?: return false
        return try { send(v.out, o); true } catch (_: Exception) { false }
    }

    fun sendCameraStatus(o: JSONObject) {
        val v = viewer ?: return
        if (v.cameraControls) try { send(v.out, o) } catch (_: Exception) {}
    }

    /** Audio thread: one PCM16 packet to the viewer if it asked for audio. */
    fun sendAudio(pcm: ByteArray, len: Int, channels: Int, sampleRate: Int, captureUs: Long) {
        val v = viewer ?: return
        if (!v.wantsAudio) return
        val target = v.videoTarget ?: return
        val sock = udp ?: return
        val pkt = AudioPacket(channels = channels, sampleRate = sampleRate, seq = audioSeq, captureUs = captureUs,
            payload = if (len == pcm.size) pcm else pcm.copyOf(len)).encode()
        audioSeq = (audioSeq + 1) and 0xFFFFFFFFL
        try { sock.send(DatagramPacket(pkt, pkt.size, target)) } catch (_: Exception) {}
    }

    /**
     * Sends a file to the viewer over the control channel (1.3 file-begin/chunk/end). Blocking:
     * call from a worker thread. `open` must return a fresh stream each time (read twice: hash, then send).
     */
    fun sendFile(name: String, size: Long, open: () -> InputStream): Boolean {
        val v = viewer ?: return false
        if (size < 0 || size > FileTransfer.MAX_BYTES) return false
        val md = java.security.MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(FileTransfer.CHUNK_BYTES)
        open().use { s -> while (true) { val n = s.read(buf); if (n < 0) break; md.update(buf, 0, n) } }
        val id = java.util.UUID.randomUUID().toString()
        val clean = FileTransfer.sanitizeName(name)
        try {
            send(v.out, FileTransfer.begin(id, clean, size, FileTransfer.hex(md.digest())))
            var off = 0L
            open().use { s ->
                while (true) {
                    var n = 0
                    while (n < buf.size) { val r = s.read(buf, n, buf.size - n); if (r < 0) break; n += r }
                    if (n == 0) break
                    if (viewer !== v) return false
                    send(v.out, FileTransfer.chunk(id, off, buf, n))
                    off += n
                    if (n < buf.size) break
                }
            }
            send(v.out, FileTransfer.end(id))
            return true
        } catch (_: Exception) { return false }
    }

    private fun handleFile(v: Viewer, o: JSONObject) {
        val id = o.optString("id")
        when (o.optString("type")) {
            "file-begin" -> {
                val name = o.optString("name", "file")
                val store = listener.incomingFiles()
                if (store == null) { send(v.out, FileTransfer.result(id, false, "this tablet doesn't accept files")); return }
                try {
                    val r = FileReceiver(id, name, o.optLong("size", -1), o.optString("sha256"))
                    synchronized(v.files) { v.files[id]?.second?.abort(); v.files[id] = r to store.open(r.name, r.size) }
                } catch (e: Exception) {
                    send(v.out, FileTransfer.result(id, false, e.message ?: "refused"))
                    listener.onFileFailed(name, e.message ?: "refused")
                }
            }
            "file-chunk" -> {
                val entry = synchronized(v.files) { v.files[id] } ?: return
                try {
                    val bytes = java.util.Base64.getDecoder().decode(o.optString("data"))
                    entry.second.write(entry.first.chunk(o.optLong("offset", -1), bytes))
                } catch (e: Exception) {
                    synchronized(v.files) { v.files.remove(id) }
                    entry.second.abort()
                    send(v.out, FileTransfer.result(id, false, e.message ?: "write failed"))
                    listener.onFileFailed(entry.first.name, e.message ?: "write failed")
                }
            }
            "file-end" -> {
                val entry = synchronized(v.files) { v.files.remove(id) } ?: return
                try {
                    entry.first.finish()
                    val where = entry.second.commit()
                    send(v.out, FileTransfer.result(id, true))
                    listener.onFileReceived(entry.first.name, where)
                } catch (e: Exception) {
                    entry.second.abort()
                    send(v.out, FileTransfer.result(id, false, e.message ?: "failed"))
                    listener.onFileFailed(entry.first.name, e.message ?: "failed")
                }
            }
            "file-result" -> {
                if (v.isPeer) v.link?.let { PeerBus.incoming(o, it) }   // v7 B: tell the phone/tablet UI how the send went
                listener.onFileSent(o.optString("name", id), o.optBoolean("ok"), o.optString("reason").ifEmpty { null })
            }
        }
    }

    /**
     * 0.9.5: something else on the phone (a stuck earlier session, an adb forward) can hold 47110/47112,
     * which made start() fail with EADDRINUSE. Try the usual port first; if it is busy, let the OS pick a
     * free one. Viewers learn the real ports from Bonjour (TCP) and the welcome message (UDP).
     */
    private fun bindControl(): ServerSocket {
        val first = ServerSocket()
        try {
            first.reuseAddress = true
            first.bind(InetSocketAddress(bindAddress, controlPort))
            return first
        } catch (e: java.net.BindException) {
            try { first.close() } catch (_: Exception) {}
            if (controlPort == 0) throw e
        } catch (e: Exception) {
            try { first.close() } catch (_: Exception) {}
            throw e
        }
        val fallback = ServerSocket()
        try {
            fallback.reuseAddress = true
            fallback.bind(InetSocketAddress(bindAddress, 0))
            return fallback
        } catch (e: Exception) {
            try { fallback.close() } catch (_: Exception) {}
            throw e
        }
    }

    private fun bindUdp(): DatagramSocket {
        fun open(port: Int): DatagramSocket {
            val d = DatagramSocket(null)
            try {
                d.reuseAddress = true
                d.bind(InetSocketAddress(bindAddress, port))
                return d
            } catch (e: Exception) {
                try { d.close() } catch (_: Exception) {}
                throw e
            }
        }
        val sock = try {
            open(udpPort)
        } catch (e: java.net.BindException) {
            if (udpPort == 0) throw e
            open(0)
        }
        sock.apply {
            try { trafficClass = 0xA0 } catch (_: Exception) {}   // DSCP CS5 (video), best effort
            sendBufferSize = 4 shl 20
        }
        return sock
    }

    fun start() {
        running = true
        server = try {
            bindControl()
        } catch (e: Exception) {
            running = false
            throw e
        }
        udp = try {
            bindUdp()
        } catch (e: Exception) {
            // Don't leak the control socket if the video socket can't be bound.
            try { server?.close() } catch (_: Exception) {}
            server = null
            running = false
            throw e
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

    /** Q17: only to a viewer that asked for it (older Macs don't know the message). Call off the main thread. */
    fun sendHealth(o: JSONObject) {
        val v = viewer ?: return
        if (!v.wantsHealth) return
        try { send(v.out, o) } catch (_: Exception) {}
    }

    private fun send(out: OutputStream, o: JSONObject) {
        val bytes = Control.frame(o)
        synchronized(out) { out.write(bytes); out.flush() }
    }

    private fun controlLoop(s: Socket) {
        var me: Viewer? = null
        var myToken: String? = null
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
                            val isPeer = h.optBoolean(PeerDefaults.HELLO_PEER, false)
                            val slot = if (isPeer) peerTrust else trust
                            when (val r = slot.accept(h.optString("deviceToken").ifEmpty { null },
                                                       h.optString("pairCode").ifEmpty { null },
                                                       gate, System.currentTimeMillis())) {
                                is DeviceTrust.Result.Accepted -> {
                                    val features = h.optJSONArray("features")
                                    val canControlCamera = cameraControls && !isPeer && features != null &&
                                        (0 until features.length()).any { features.optString(it) == CameraControl.FEATURE }
                                    val v = Viewer(s, out, rng.nextLong(), h.optString("name", if (isPeer) "Android" else "Mac"),
                                        isPeer, canControlCamera)
                                    v.wantsAudio = h.optBoolean("audio", false)
                                    v.wantsHealth = features != null && (0 until features.length()).any { features.optString(it) == DeviceHealthProbe.FEATURE }
                                    val old = viewer
                                    viewer = v; me = v; myToken = r.token
                                    if (old != null && old.socket !== s) {
                                        // v8.3: tell the old viewer it was replaced, so it stops instead of reconnecting
                                        // and taking the stream back (Mac View window vs Webcam Mixer tug of war).
                                        try { send(old.out, ShareControl.reject(ShareControl.replacedReason(v.name))) } catch (_: Exception) {}
                                        try { old.socket.close() } catch (_: Exception) {}
                                    }
                                    // A Mac viewer that asked for phone notifications gets them (older Macs never see notif-*).
                                    val macLink = if (isPeer) emptySet() else ProtoB.macLinkFeatures(ProtoB.features(features))
                                    val supported = Proto14.SHARE_FEATURES + when {
                                        isPeer -> ProtoB.PEER_FEATURES
                                        canControlCamera -> listOf(CameraControl.FEATURE)
                                        else -> emptyList()
                                    } + (if (stillRefresh) listOf(ShareControl.STILL_REFRESH) else emptyList()) + macLink.toList()
                                    send(out, ShareControl.welcome(v.token, boundUdpPort, codec, fps, screenName, width, height, r.token, supported))
                                    // The viewer rides the peer bus so "Send clipboard", files and (when negotiated) notifications reach it.
                                    // A Mac link only carries what the Mac asked for; its clipboard and files keep their own 1.3 paths below.
                                    val linkFeatures = if (isPeer) ProtoB.features(h.optJSONArray(ProtoB.HELLO_PEER_FEATURES)) else macLink
                                    ServerLink(v, linkFeatures, isMac = !isPeer).let { l -> v.link = l; PeerBus.attach(l) }
                                    if (isPeer) listener.onPeerTrusted(r.token, r.issuedNew) else listener.onTrusted(r.token, r.issuedNew)
                                    listener.onViewerChanged(v.name)
                                    listener.onAudioWanted(v.wantsAudio)
                                    if (h.optString("quality") == "auto") listener.onAutoQuality(true)
                                    else QualityPreset.parse(h.optString("quality"))?.let(listener::onQuality)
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
                            // v8.3: only the viewer that asked is forgotten; another Mac/viewer stays paired.
                            if (me!!.isPeer) { peerTrust.forget(myToken); listener.onPeerForgotten() }
                            else { trust.forget(myToken); listener.onForgotten() }
                            return
                        }
                        PeerStop.TYPE -> if (me != null && viewer === me && me!!.isPeer) { listener.onCastStop(); return }
                        CameraControl.COMMAND -> {
                            val current = me
                            if (current != null && viewer === current && current.cameraControls) {
                                CameraControl.parse(o)?.let { listener.onCameraSettings(it) { viewer === current } }
                            }
                        }
                        CameraPlan.TYPE -> if (me != null && viewer === me) CameraPlan.command(o)?.let(listener::onCameraCommand)
                        "ping" -> send(out, ShareControl.pong(o.optLong("t"), System.nanoTime() / 1000))
                        "keyframe" -> if (me != null) listener.onKeyframeRequested()
                        "quality" -> if (me != null && viewer === me) {
                            if (Control14.isAuto(o)) listener.onAutoQuality(true)
                            else { listener.onAutoQuality(false); QualityPreset.parse(o.optString("preset"))?.let(listener::onQuality) }
                        }
                        "clipboard" -> if (me != null && viewer === me) {
                            // v7 B: a phone/tablet's clipboard goes through the peer bus (echo-free sync); the Mac's as before.
                            val l = me!!.link
                            if (l == null || !me!!.isPeer || !PeerBus.incoming(o, l))
                                o.optString("text").takeIf { o.has("text") }?.let { listener.onClipboard(it.take(Control13.MAX_CLIPBOARD)) }
                        }
                        "notif-post", "notif-remove", "notif-reply", "notif-dismiss" -> if (me != null && viewer === me) me!!.link?.let { l ->
                            // A Mac only answers (reply/dismiss), and only after it negotiated notifications.
                            if (me!!.isPeer || ProtoB.macMayAnswer(l.peerFeatures, o.optString("type"))) PeerBus.incoming(o, l)
                        }
                        "stats" -> if (me != null && viewer === me) listener.onViewerStats(Control13.parseStats(o))
                        "audio" -> if (me != null && viewer === me) { me!!.wantsAudio = o.optBoolean("on", true); listener.onAudioWanted(me!!.wantsAudio) }
                        "file-begin", "file-chunk", "file-end", "file-result" -> if (me != null && viewer === me) handleFile(me!!, o)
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
        cur.link?.let { PeerBus.detach(it) }
        synchronized(cur.files) { cur.files.values.forEach { try { it.second.abort() } catch (_: Exception) {} }; cur.files.clear() }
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
