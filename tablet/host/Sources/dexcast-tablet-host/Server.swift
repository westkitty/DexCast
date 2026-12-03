#if os(macOS)
import Foundation
import Network
import ScreenCaptureKit
import DexMirrorProtocol

/// Where encoded video goes: UDP datagrams on Wi-Fi, or a length-prefixed TCP
/// stream when the tablet is plugged in over USB (adb reverse).
protocol VideoSink: AnyObject {
    func send(_ packets: [Data], keyframe: Bool)
    func close()
}

final class UDPSink: VideoSink {
    let connection: NWConnection
    init(_ c: NWConnection) { connection = c }
    func send(_ packets: [Data], keyframe: Bool) {
        connection.batch {
            for p in packets { connection.send(content: p, completion: .idempotent) }
        }
    }
    func close() { connection.cancel() }
}

final class TCPSink: VideoSink {
    let connection: NWConnection
    private let lock = NSLock()
    private var inFlight = 0
    /// If this many frames are still unsent, drop P-frames instead of queueing:
    /// on a cable, latency matters more than every frame.
    private let maxInFlight = 3
    var onDrop: (() -> Void)?

    init(_ c: NWConnection) { connection = c }

    func send(_ packets: [Data], keyframe: Bool) {
        lock.lock()
        if inFlight >= maxInFlight && !keyframe {
            lock.unlock()
            onDrop?()
            return
        }
        inFlight += 1
        lock.unlock()
        var blob = Data()
        for p in packets { blob.append(StreamDeframer.frame16(p)) }
        connection.send(content: blob, completion: .contentProcessed { [weak self] _ in
            guard let self = self else { return }
            self.lock.lock(); self.inFlight -= 1; self.lock.unlock()
        })
    }
    func close() { connection.cancel() }
}

final class MirrorServer {
    let options: HostOptions
    private let q = DispatchQueue(label: "dexcast.server", qos: .userInteractive)
    private let gate: PairingGate
    private var controlListener: NWListener?
    private var udpListener: NWListener?
    private var tcpVideoListener: NWListener?
    private var session: ClientSession?
    private var statsTimer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    init(options: HostOptions) {
        self.options = options
        self.gate = PairingGate(code: options.pairCode)
    }

    private func tcpParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let p = NWParameters(tls: nil, tcp: tcp)
        p.serviceClass = .interactiveVideo
        p.allowLocalEndpointReuse = true
        return p
    }

    func start() throws {
        let control = try NWListener(using: tcpParameters(), on: NWEndpoint.Port(rawValue: options.controlPort)!)
        if options.advertise {
            let host = Host.current().localizedName ?? "Mac"
            control.service = NWListener.Service(name: "DexCast on \(host)", type: "_dexmirror._tcp")
        }
        control.newConnectionHandler = { [weak self] c in self?.acceptControl(c) }
        control.stateUpdateHandler = { state in
            if case .failed(let e) = state { fail("control listener failed: \(e)") }
        }
        control.start(queue: q)
        controlListener = control

        let udpParams = NWParameters.udp
        udpParams.serviceClass = .interactiveVideo
        udpParams.allowLocalEndpointReuse = true
        let udp = try NWListener(using: udpParams, on: NWEndpoint.Port(rawValue: options.udpPort)!)
        udp.newConnectionHandler = { [weak self] c in self?.acceptUDP(c) }
        udp.start(queue: q)
        udpListener = udp

        let tcpVideo = try NWListener(using: tcpParameters(), on: NWEndpoint.Port(rawValue: options.tcpVideoPort)!)
        tcpVideo.newConnectionHandler = { [weak self] c in self?.acceptTCPVideo(c) }
        tcpVideo.start(queue: q)
        tcpVideoListener = tcpVideo

        Status.emit(["event": "listening", "port": Int(options.controlPort), "udpPort": Int(options.udpPort),
                     "tcpVideoPort": Int(options.tcpVideoPort), "pairCode": gate.code, "codec": options.codec.rawValue])
        print("DexCast Tablet host listening on port \(options.controlPort). Pairing code: \(gate.code)")

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.emitStats() }
        t.resume()
        statsTimer = t
    }

    func stop() {
        q.sync {
            session?.stop()
            session = nil
            controlListener?.cancel()
            udpListener?.cancel()
            tcpVideoListener?.cancel()
            endActivity()
        }
    }

    private static func peerHost(_ c: NWConnection) -> String? {
        if case .hostPort(let host, _) = c.endpoint { return "\(host)" }
        return nil
    }

    private func isLAN(_ c: NWConnection) -> Bool {
        guard let h = Self.peerHost(c), LANGuard.isLocal(h) else {
            Status.log("refused non-LAN peer \(c.endpoint)")
            return false
        }
        return true
    }

    // MARK: Control channel

    private func acceptControl(_ c: NWConnection) {
        guard isLAN(c) else { c.cancel(); return }
        var deframer = StreamDeframer(width: .u32, maxMessage: 64 * 1024)
        c.start(queue: q)
        func receive() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, err in
                guard let self = self else { return }
                if let data = data, !data.isEmpty {
                    do {
                        for m in try deframer.push(data) {
                            self.handle(try ControlMessage.parse(m), on: c)
                        }
                    } catch {
                        Status.log("bad control message: \(error)")
                        c.cancel()
                        return
                    }
                }
                if done || err != nil {
                    self.controlClosed(c)
                } else {
                    receive()
                }
            }
        }
        receive()
    }

    private func send(_ m: ControlMessage, on c: NWConnection, thenClose: Bool = false) {
        guard let d = try? m.framed() else { return }
        c.send(content: d, completion: .contentProcessed { _ in if thenClose { c.cancel() } })
    }

    private func controlClosed(_ c: NWConnection) {
        if let s = session, s.control === c {
            Status.emit(["event": "client-disconnected", "name": s.clientName])
            s.stop()
            session = nil
            endActivity()
        }
        c.cancel()
    }

    private func handle(_ m: ControlMessage, on c: NWConnection) {
        switch m {
        case .hello(let h):
            switch gate.check(h.pairCode ?? "", now: ProcessInfo.processInfo.systemUptime) {
            case .accepted: break
            case .rejected:
                Status.emit(["event": "pairing-rejected", "name": h.name])
                send(.reject(reason: "Wrong pairing code"), on: c, thenClose: true); return
            case .lockedOut:
                send(.reject(reason: "Too many wrong codes, wait 30 seconds"), on: c, thenClose: true); return
            }
            guard (1...Proto13.helloProto).contains(h.proto) else { send(.reject(reason: "Unsupported protocol \(h.proto)"), on: c, thenClose: true); return }
            session?.stop()
            let s = ClientSession(control: c, hello: h, options: options)
            session = s
            beginActivity()
            Task {
                do {
                    let welcome = try await s.start()
                    self.q.async {
                        guard self.session === s else { return }
                        self.send(.welcome(welcome), on: c)
                        self.send(.state(mode: s.mode, stream: s.primaryStream), on: c)
                        Status.emit(["event": "client-connected", "name": h.name, "transport": h.transport.rawValue,
                                     "displays": welcome.displays.count])
                    }
                } catch {
                    self.q.async {
                        self.send(.reject(reason: "Host could not start capture: \(error.localizedDescription)"), on: c, thenClose: true)
                        if self.session === s { self.session = nil; self.endActivity() }
                    }
                }
            }
        case .select(let mode, let stream):
            guard let s = session, s.control === c else { return }
            s.select(mode: mode, stream: stream)
            send(.state(mode: s.mode, stream: s.primaryStream), on: c)
        case .keyframe(let stream):
            guard let s = session, s.control === c else { return }
            s.requestKeyframe(stream)
        case .ping(let t):
            send(.pong(clientUs: t, hostUs: HostClock.nowUs()), on: c)
        case .quality(let p):
            guard let s = session, s.control === c else { return }
            s.setQuality(p)
            Status.emit(["event": "quality", "preset": p.rawValue])
        case .audio(let on):
            guard let s = session, s.control === c else { return }
            s.setAudio(on)
        default:
            break
        }
    }

    // MARK: Video channels

    private func acceptUDP(_ c: NWConnection) {
        guard isLAN(c) else { c.cancel(); return }
        c.start(queue: q)
        c.receiveMessage { [weak self] data, _, _, _ in
            guard let self = self, let data = data, let token = ClientHello.decode(data),
                  let s = self.session, s.token == token else { c.cancel(); return }
            s.attach(sink: UDPSink(c), fecGroup: self.options.fecGroup)
            self.keepReadingUDP(c)
        }
    }

    /// The tablet repeats its hello every second as a keepalive; just drain them.
    private func keepReadingUDP(_ c: NWConnection) {
        c.receiveMessage { [weak self] _, _, _, err in
            if err == nil { self?.keepReadingUDP(c) }
        }
    }

    private func acceptTCPVideo(_ c: NWConnection) {
        guard isLAN(c) else { c.cancel(); return }
        c.start(queue: q)
        c.receive(minimumIncompleteLength: ClientHello.size, maximumLength: ClientHello.size) { [weak self] data, _, _, _ in
            guard let self = self, let data = data, let token = ClientHello.decode(data),
                  let s = self.session, s.token == token else { c.cancel(); return }
            let sink = TCPSink(c)
            sink.onDrop = { [weak s] in s?.noteDroppedFrame() }
            s.attach(sink: sink, fecGroup: 0)
        }
    }

    // MARK: Housekeeping

    private func emitStats() {
        guard let s = session else { return }
        Status.emit(s.stats())
    }

    private func beginActivity() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
            reason: "Mirroring to DexCast Tablet")
    }

    private func endActivity() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a) }
        activity = nil
    }
}

/// One connected tablet: its pipelines, which screens it is watching, and its video sink.
final class ClientSession {
    let control: NWConnection
    let hello: ControlMessage.Hello
    let options: HostOptions
    let token: UInt64 = UInt64.random(in: 1...UInt64.max)
    var clientName: String { hello.name }

    private let lock = NSLock()
    private var pipelines: [UInt8: DisplayPipeline] = [:]
    private var active: Set<UInt8> = [0]
    private(set) var mode: ControlMessage.ViewMode = .single
    private(set) var primaryStream: UInt8 = 0
    private var sink: VideoSink?
    private var fragmenter = Fragmenter()
    private var seq: [UInt8: UInt32] = [:]
    private var framesSent: [UInt8: Int] = [:]
    private var droppedFrames = 0
    private var started = HostClock.nowUs()

    init(control: NWConnection, hello: ControlMessage.Hello, options: HostOptions) {
        self.control = control
        self.hello = hello
        self.options = options
    }

    func start() async throws -> ControlMessage.Welcome {
        let displays = try await DisplayCatalog.load()
        guard !displays.isEmpty else { throw NSError(domain: "dexcast", code: 1,
                                                     userInfo: [NSLocalizedDescriptionKey: "No displays found"]) }
        let fps = min(options.fps, max(30, hello.maxFps))
        for d in displays {
            let (w, h) = fitSize(width: d.pixelWidth, height: d.pixelHeight,
                                 maxWidth: hello.maxWidth, maxHeight: hello.maxHeight)
            let p = DisplayPipeline(display: d, width: w, height: h, fps: fps, codec: options.codec,
                                    bitrate: options.bitrateSingle, keyframeIntervalSeconds: options.keyframeIntervalSeconds) {
                [weak self] frame in self?.deliver(frame)
            }
            lock.lock(); pipelines[d.stream] = p; lock.unlock()
            // With --no-warm only the shown screen is captured; others start on demand.
            if options.warmStandby || d.stream == 0 { try await p.start() }
        }
        if hello.audio == true && options.audio, let d = displays.first { audioDisplay = d.scDisplay; setAudio(true) }
        return .init(session: String(token), udpPort: Int(options.udpPort), tcpVideoPort: Int(options.tcpVideoPort),
                     codec: options.codec.rawValue, fps: fps, displays: displays.map(\.wire),
                     features: Proto13.features)
    }

    // MARK: v4

    private var audioCapture: HostAudioCapture?
    private var audioDisplay: SCDisplay?

    func setAudio(_ on: Bool) {
        lock.lock()
        let existing = audioCapture
        if !on { audioCapture = nil }
        lock.unlock()
        if !on { existing?.stop(); return }
        guard existing == nil, options.audio, let d = audioDisplay else { return }
        let cap = HostAudioCapture { [weak self] pkt in self?.sendAudio(pkt) }
        lock.lock(); audioCapture = cap; lock.unlock()
        Task {
            do { try await cap.start(display: d) }
            catch { Status.log("audio capture failed: \(error.localizedDescription)") }
        }
    }

    /// Audio rides the UDP video path only (the USB/TCP path stays video-only).
    private func sendAudio(_ pkt: Data) {
        lock.lock(); let s = sink as? UDPSink; lock.unlock()
        s?.send([pkt], keyframe: false)
    }

    /// The tablet's Sharper/Faster slider: bitrate only (resolution stays, so no encoder restart).
    func setQuality(_ p: QualityPreset) {
        lock.lock(); let ps = pipelines; let both = mode == .both; lock.unlock()
        let rate = both ? p.bitrate / 2 : p.bitrate
        for (_, pl) in ps { pl.setBitrate(rate) }
    }

    func stop() {
        lock.lock()
        let ps = Array(pipelines.values)
        pipelines.removeAll()
        let s = sink
        sink = nil
        let a = audioCapture
        audioCapture = nil
        lock.unlock()
        a?.stop()
        ps.forEach { $0.stop() }
        s?.close()
    }

    func attach(sink newSink: VideoSink, fecGroup: Int) {
        lock.lock()
        let old = sink
        sink = newSink
        fragmenter = Fragmenter(fecGroup: fecGroup)
        let shown = active
        lock.unlock()
        if old !== newSink { old?.close() }
        for s in shown { requestKeyframe(s) }
    }

    func select(mode newMode: ControlMessage.ViewMode, stream: UInt8) {
        lock.lock()
        let available = Set(pipelines.keys)
        let target = available.contains(stream) ? stream : 0
        let newActive: Set<UInt8> = newMode == .both ? available : [target]
        let added = newActive.subtracting(active)
        active = newActive
        mode = newMode
        primaryStream = target
        let ps = pipelines
        lock.unlock()
        let bitrate = newMode == .both ? options.bitrateBoth : options.bitrateSingle
        for (id, p) in ps where newActive.contains(id) { p.setBitrate(bitrate) }
        // Every select forces an IDR (with in-band VPS/SPS/PPS) on each shown screen:
        // the tablet keeps one decoder across switches and resets its reassembler.
        for id in newActive {
            guard let p = ps[id] else { continue }
            if options.warmStandby || !added.contains(id) {
                p.requestKeyframe()
            } else {
                Task { try? await p.start(); p.requestKeyframe() }
            }
        }
        Status.emit(["event": "selected", "mode": newMode.rawValue, "stream": Int(target)])
    }

    func requestKeyframe(_ stream: UInt8) {
        lock.lock(); let p = pipelines[stream]; lock.unlock()
        p?.requestKeyframe()
    }

    func noteDroppedFrame() {
        lock.lock(); droppedFrames += 1; let shown = active; lock.unlock()
        // A dropped P-frame breaks the reference chain; resync on the next frame.
        for s in shown { requestKeyframe(s) }
    }

    /// Called on a pipeline queue for every encoded frame. Frames for screens the
    /// tablet isn't showing are discarded here: the encoder stays warm, the network stays quiet.
    private func deliver(_ frame: EncodedFrame) {
        lock.lock()
        guard active.contains(frame.stream), let sink = sink else { lock.unlock(); return }
        let n = (seq[frame.stream] ?? 0) &+ 1
        seq[frame.stream] = n
        framesSent[frame.stream, default: 0] += 1
        let fr = fragmenter
        lock.unlock()
        let packets = fr.packets(for: frame.annexB, info: .init(
            stream: frame.stream, frameSeq: n, keyframe: frame.keyframe, hasParameterSets: frame.hasParameterSets,
            captureUs: UInt64(max(0, frame.captureUs)), encodeUs: UInt32(clamping: frame.encodeUs)))
        sink.send(packets, keyframe: frame.keyframe)
    }

    func stats() -> [String: Any] {
        lock.lock()
        let ps = pipelines
        let sent = framesSent
        framesSent = [:]
        let dropped = droppedFrames
        let elapsed = max(0.001, Double(HostClock.nowUs() - started) / 1_000_000)
        started = HostClock.nowUs()
        let m = mode, primary = primaryStream
        lock.unlock()
        var streams: [[String: Any]] = []
        for (id, p) in ps.sorted(by: { $0.key < $1.key }) {
            let s = p.statsSnapshot(reset: true)
            streams.append(["stream": Int(id), "name": p.display.name, "encodedFps": Double(s.frames) / elapsed,
                            "sentFps": Double(sent[id] ?? 0) / elapsed, "avgEncodeMs": s.avgEncodeMs,
                            "mbps": Double(s.bytes) * 8 / elapsed / 1_000_000, "lowLatencyRC": p.lowLatencyRateControl,
                            "width": p.width, "height": p.height])
        }
        return ["event": "stats", "client": hello.name, "mode": m.rawValue, "stream": Int(primary),
                "droppedFrames": dropped, "streams": streams]
    }
}
#endif
