#if os(macOS)
import Foundation
import Network
import CoreGraphics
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
    private struct PendingShare {
        let request: UUID
        let control: NWConnection
        let hello: ControlMessage.Hello
        let trustToken: String
    }
    // The same serial queue owns the authenticated socket, consent gate, and capture session.
    private var pendingShare: PendingShare?
    private var shareApproval = LocalShareApproval()
    private var desiredExtend: Bool
    private var startActivity: Task<Void, Never>?
    private var statsTimer: DispatchSourceTimer?
    private var listeningCount = 0
    private var mixerRequestInFlight = false
    private var activity: NSObjectProtocol?
    /// v5: the tablet's long-lived token (protocol 1.2 rules, now for Mac -> tablet too), saved in
    /// ~/Library/Application Support/DexCast/host-trust.json so the tablet reconnects with no code.
    private let trust: DeviceTrust
    /// v5: keep recording across tablet reconnects until the user stops it.
    private var recordWanted = false
    /// v7 (1.5 B): the phone remote's control connection (input only, no video) and its own trust slot.
    private var remoteControl: NWConnection?
    private let remoteTrust = DeviceTrust(token: RemoteTrustFile.load()?.token)

    init(options: HostOptions) {
        self.options = options
        self.desiredExtend = options.extend
        self.gate = PairingGate(code: options.pairCode)
        let saved = HostTrustFile.load()
        self.trust = DeviceTrust(token: saved?.token, previous: saved?.previousTokens ?? [], capacity: 8)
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
        control.stateUpdateHandler = { [weak self] state in self?.listenerState(state) }
        control.start(queue: q)
        controlListener = control

        let udpParams = NWParameters.udp
        udpParams.serviceClass = .interactiveVideo
        udpParams.allowLocalEndpointReuse = true
        let udp = try NWListener(using: udpParams, on: NWEndpoint.Port(rawValue: options.udpPort)!)
        udp.newConnectionHandler = { [weak self] c in self?.acceptUDP(c) }
        udp.stateUpdateHandler = { [weak self] state in self?.listenerState(state) }
        udp.start(queue: q)
        udpListener = udp

        let tcpVideo = try NWListener(using: tcpParameters(), on: NWEndpoint.Port(rawValue: options.tcpVideoPort)!)
        tcpVideo.newConnectionHandler = { [weak self] c in self?.acceptTCPVideo(c) }
        tcpVideo.stateUpdateHandler = { [weak self] state in self?.listenerState(state) }
        tcpVideo.start(queue: q)
        tcpVideoListener = tcpVideo

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.emitStats() }
        t.resume()
        statsTimer = t
    }

    private func listenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            listeningCount += 1
            guard listeningCount == 3 else { return }
            Status.emit(["event": "listening", "port": Int(options.controlPort), "udpPort": Int(options.udpPort),
                         "tcpVideoPort": Int(options.tcpVideoPort), "pairCode": gate.code, "codec": options.codec.rawValue])
            print("DexCast Tablet host listening on port \(options.controlPort). Pairing code: \(gate.code)")

        case .failed(.posix(.EADDRINUSE)):
            fail("Cast to Tablet is already running on this Mac. Quit the other DexCast host, then start again.")
        case .failed(let error):
            fail("Couldn't start Cast to Tablet: \(error)")
        default:
            break
        }
    }

    func stop() {
        q.sync {
            pendingShare?.control.cancel()
            pendingShare = nil
            shareApproval.revoke()
            startActivity?.cancel()
            startActivity = nil
            session?.stop()
            session?.control.cancel()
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
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c else { return }
            switch state {
            case .failed, .cancelled: self.controlClosed(c)
            default: break
            }
        }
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
                        self.controlClosed(c)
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
        if let pending = pendingShare, pending.control === c {
            pendingShare = nil
            shareApproval.revoke()
            Status.emit(["event": "client-disconnected", "name": pending.hello.name, "reason": "approval-cancelled"])
        }
        if remoteControl === c {
            remoteControl = nil
            RemoteInput.forget()
            Status.emit(["event": "remote-disconnected"])
        }
        if let s = session, s.control === c {
            Status.emit(["event": "client-disconnected", "name": s.clientName])
            startActivity?.cancel()
            startActivity = nil
            if options.requestsCaptureApproval { recordWanted = false; RemoteInput.forget() }
            s.finishRecording()
            s.stop()
            session = nil
            endActivity()
            removeUnusedVirtualDisplay()
        }
        c.cancel()
    }

    private func handle(_ m: ControlMessage, on c: NWConnection) {
        if let r = remoteControl, r === c { handleRemote(m, on: c); return }
        if options.requestsCaptureApproval {
            // An authenticated-but-unapproved peer may remain connected, but gets neither media nor input.
            if pendingShare?.control === c { return }
            if session?.control === c && session?.readyForMixerControls == false { return }
        }
        switch m {
        case .hello(let h):
            switch Proto15B.classify(h) {
            case .remote: acceptRemote(h, on: c); return
            case .unsupported: send(.reject(reason: "Unsupported protocol \(h.proto)"), on: c, thenClose: true); return
            case .viewer: break
            }
            if options.requestsCaptureApproval && (pendingShare != nil || session != nil) {
                send(.reject(reason: "The Mac already has another connected tablet. Disconnect it before pairing another."), on: c, thenClose: true)
                return
            }
            let issued: String
            switch trust.accept(deviceToken: h.deviceToken, pairCode: h.pairCode, gate: gate, now: ProcessInfo.processInfo.systemUptime) {
            case .accepted(let token, let isNew):
                issued = token
                if isNew {
                    HostTrustFile.save(.init(token: token, name: h.name, previousTokens: Array(trust.tokens.dropLast())))
                    Status.emit(["event": "tablet-trusted", "name": h.name])
                }
            case .rejected:
                Status.emit(["event": "pairing-rejected", "name": h.name])
                send(.reject(reason: "Wrong pairing code"), on: c, thenClose: true); return
            case .lockedOut:
                send(.reject(reason: "Too many wrong codes, wait 30 seconds"), on: c, thenClose: true); return
            case .unknownDevice:
                Status.emit(["event": "pairing-rejected", "name": h.name, "reason": "unknown device"])
                send(.reject(reason: "unknown device"), on: c, thenClose: true); return
            }
            if options.requestsCaptureApproval {
                let request = UUID()
                guard shareApproval.issue(request, now: ProcessInfo.processInfo.systemUptime) else {
                    c.cancel()
                    return
                }
                pendingShare = PendingShare(request: request, control: c, hello: h, trustToken: issued)
                send(.sharePending, on: c)
                // The approval identifier never crosses the network and applies only to this socket.
                Status.emit(["event": "client-authenticated", "name": h.name, "transport": h.transport.rawValue,
                             "approvalID": request.uuidString])
            } else {
                if h.wake == true { PowerControl.wakeDisplay() }
                beginViewer(h, on: c, trustToken: issued)
            }
        case .mixerCommand(let command):
            guard let s = session, s.control === c, s.readyForMixerControls, s.supportsMixerControls,
                  command.isValid else { return }
            syncMixer(for: s, command: command)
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
            s.setAuto(false)
            s.setQuality(p)
            Status.emit(["event": "quality", "preset": p.rawValue])
        case .autoQuality:
            guard let s = session, s.control === c else { return }
            s.setAuto(true)
            Status.emit(["event": "quality", "preset": "auto"])
        case .stats(let fps, let lat, let loss):
            guard let s = session, s.control === c else { return }
            s.viewerStats(fps: fps, latencyMs: lat, lossPct: loss)
        case .audio(let on):
            guard let s = session, s.control === c else { return }
            s.setAudio(on)
        // v5 (protocol 1.4): the tablet controls the Mac.
        case .mouse(let phase, let x, let y, let stream, let button):
            guard let s = session, s.control === c, let b = s.inputBounds(stream) else { return }
            let p = InputMath.globalPoint(x: x, y: y, in: b)
            MacInput.shared.mouse(phase: phase, at: CGPoint(x: p.x, y: p.y), button: button)
        case .pen(let sample):
            guard let s = session, s.control === c, let b = s.inputBounds(sample.stream) else { return }
            let p = InputMath.globalPoint(x: sample.x, y: sample.y, in: b)
            MacInput.shared.pen(sample, at: CGPoint(x: p.x, y: p.y))
        case .wheel(let x, let y, let stream, let dx, let dy):
            guard let s = session, s.control === c, let b = s.inputBounds(stream) else { return }
            let p = InputMath.globalPoint(x: x, y: y, in: b)
            let px = InputMath.wheelPixels(dx: dx, dy: dy, bounds: b)
            MacInput.shared.wheel(dx: px.dx, dy: px.dy, at: CGPoint(x: p.x, y: p.y))
        case .gesture(let kind, let phase, let scale, let dir):
            guard let s = session, s.control === c else { return }
            if kind == "zoom", let sc = scale { MacInput.shared.zoom(scale: sc, phase: phase) }
            if kind == "swipe", let d = dir { MacInput.shared.swipe(d) }
        case .wake:
            guard let s = session, s.control === c else { return }
            PowerControl.wakeDisplay()
        case .displayMode(let extend):
            guard let s = session, s.control === c else { return }
            if options.requestsCaptureApproval { setRequestedExtend(extend) }
            else {
                DispatchQueue.main.async {
                    HostCommands.setExtend(extend)
                    self.restartSession(reason: extend ? "extend" : "mirror")
                }
            }
        default:
            break
        }
    }

    func approveShare(_ id: UUID) {
        q.async {
            guard self.options.requestsCaptureApproval, let pending = self.pendingShare, pending.request == id,
                  self.shareApproval.permit(id, now: ProcessInfo.processInfo.systemUptime) else { return }
            self.pendingShare = nil
            Status.emit(["event": "share-starting", "name": pending.hello.name])
            self.beginViewer(pending.hello, on: pending.control, trustToken: pending.trustToken)
        }
    }

    /// Only read by the host stdin command; no tablet control type can mint a local approval.
    func stopSharing() { restartSession(reason: "Sharing stopped on the Mac") }

    func setRequestedExtend(_ on: Bool) {
        q.async {
            self.desiredExtend = on
            self.restartSession(reason: on ? "Extend selected; start sharing again" : "Mirror selected; start sharing again")
        }
    }

    private func beginViewer(_ h: ControlMessage.Hello, on c: NWConnection, trustToken: String) {
        startActivity?.cancel()
        session?.finishRecording()
        session?.stop()
        let s = ClientSession(control: c, hello: h, options: options, trustToken: trustToken)
        session = s
        let extend = desiredExtend && CastSelection.windowID == nil
        startActivity = Task {
            do {
                if self.options.requestsCaptureApproval {
                    try await MainActor.run {
                        guard self.q.sync(execute: { self.session === s }) else { throw CancellationError() }
                        guard CGPreflightScreenCaptureAccess() else {
                            _ = CGRequestScreenCaptureAccess()
                            Status.emit(["event": "needs-permission", "permission": "screen-recording"])
                            throw NSError(domain: "dexcast", code: 1, userInfo: [NSLocalizedDescriptionKey:
                                "Allow Screen & System Audio Recording on the Mac, then reconnect and start sharing again."])
                        }
                        guard self.q.sync(execute: { self.session === s }) else { throw CancellationError() }
                        HostCommands.setExtend(extend)
                    }
                }
                try Task.checkCancellation()
                let welcome = try await s.start()
                self.q.async {
                    guard self.session === s else { return }
                    self.startActivity = nil
                    s.readyForMixerControls = true
                    self.send(.welcome(welcome), on: c)
                    self.send(.state(mode: s.mode, stream: s.primaryStream), on: c)
                    self.beginActivity()
                    self.syncMixer(for: s)
                    if self.recordWanted { s.startRecording() }
                    Status.emit(["event": "client-connected", "name": h.name, "transport": h.transport.rawValue,
                                 "displays": welcome.displays.count])
                }
            } catch {
                self.q.async {
                    guard self.session === s else { return }
                    self.startActivity = nil
                    self.send(.reject(reason: "Host could not start capture: \(error.localizedDescription)"), on: c, thenClose: true)
                    s.stop()
                    self.session = nil
                    self.endActivity()
                    self.removeUnusedVirtualDisplay()
                    Status.emit(["event": "client-disconnected", "name": h.name, "reason": "capture-start-failed"])
                }
            }
        }
    }

    private func removeUnusedVirtualDisplay() {
        guard options.requestsCaptureApproval else { return }
        DispatchQueue.main.async {
            guard self.q.sync(execute: { self.session == nil }) else { return }
            VirtualTabletDisplay.destroy()
            DisplayCatalog.preferredID = nil
        }
    }

    // MARK: v7 phone remote (protocol 1.5 B)

    /// A phone touchpad/keyboard. Same pairing code as the tablet, its own token, no capture session,
    /// and the tablet's session and pairing are left alone.
    private func acceptRemote(_ h: ControlMessage.Hello, on c: NWConnection) {
        let token: String
        switch remoteTrust.accept(deviceToken: h.deviceToken, pairCode: h.pairCode, gate: gate, now: ProcessInfo.processInfo.systemUptime) {
        case .accepted(let t, let isNew):
            token = t
            if isNew { RemoteTrustFile.save(.init(token: t, name: h.name)); Status.emit(["event": "remote-trusted", "name": h.name]) }
        case .rejected:
            send(.reject(reason: "Wrong pairing code"), on: c, thenClose: true); return
        case .lockedOut:
            send(.reject(reason: "Too many wrong codes, wait 30 seconds"), on: c, thenClose: true); return
        case .unknownDevice:
            send(.reject(reason: "unknown device"), on: c, thenClose: true); return
        }
        if let old = remoteControl, old !== c {
            old.cancel()
            RemoteInput.forget()
        }
        remoteControl = c
        let b = CGDisplayBounds(CGMainDisplayID())
        let name = Host.current().localizedName ?? "Mac"
        let w = ControlMessage.Welcome(session: "0", udpPort: 0, tcpVideoPort: 0, codec: "none", fps: 0,
                                       displays: [.init(stream: 0, name: name, width: Int(b.width), height: Int(b.height), builtin: true)],
                                       trust: token, features: [Proto15B.remoteFeature])
        send(.welcome(w), on: c)
        if !MacInput.isTrusted(prompt: false) { Status.emit(["event": "needs-permission", "permission": "accessibility"]) }
        Status.emit(["event": "remote-connected", "name": h.name])
    }

    private func handleRemote(_ m: ControlMessage, on c: NWConnection) {
        guard Proto15B.allowedFromRemote(m) else { return }
        // This path is only for the separately authenticated existing remote-control session.
        // Its owner-approved input access is independent of screen-share viewer approval.
        switch m {
        case .ping(let t): send(.pong(clientUs: t, hostUs: HostClock.nowUs()), on: c)
        case .pad(let dx, let dy): RemoteInput.pad(dx: dx, dy: dy)
        case .padClick(let b, let ph): RemoteInput.click(button: b, phase: ph)
        case .wheel(_, _, _, let dx, let dy): RemoteInput.wheel(dx: dx, dy: dy)
        case .text(let t): RemoteInput.text(t)
        case .key(let k): RemoteInput.key(k)
        case .revoke:
            remoteTrust.forget(); RemoteTrustFile.forget()
            Status.emit(["event": "remote-forgotten"])
            c.cancel()
        default: break
        }
    }

    // MARK: v5 live changes

    /// Displays changed (Extend toggled, window cast started/stopped): tell the tablet to reconnect,
    /// which gives it a fresh welcome with the new screen list. A v4 tablet just sees a drop and reconnects.
    func restartSession(reason: String) {
        q.async {
            guard let s = self.session else { return }
            let c = s.control
            self.send(.restart(reason: reason), on: c)
            self.startActivity?.cancel()
            self.startActivity = nil
            if self.options.requestsCaptureApproval { self.recordWanted = false; RemoteInput.forget() }
            s.finishRecording()
            s.stop()
            self.session = nil
            self.endActivity()
            self.removeUnusedVirtualDisplay()
            Status.emit(["event": "client-disconnected", "name": s.clientName, "reason": reason])
            self.q.asyncAfter(deadline: .now() + 0.3) { c.cancel() }
        }
    }

    func setRecording(_ on: Bool) {
        q.async {
            if self.options.requestsCaptureApproval && self.session?.readyForMixerControls != true { return }
            self.recordWanted = on
            guard let s = self.session else {
                if on { Status.emit(["event": "recording", "on": false, "message": "Recording starts when the tablet is watching."]) }
                Status.emit(["event": "record-armed", "on": on])
                return
            }
            if on { s.startRecording() } else { s.finishRecording() }
        }
    }

    func addMarker(_ name: String?) {
        q.async {
            guard let s = self.session else { Status.emit(["event": "marker", "ok": false, "message": "Not recording"]); return }
            s.addMarker(name)
        }
    }

    func forgetTablet() {
        q.async {
            if let pending = self.pendingShare {
                self.controlClosed(pending.control)
            }
            if self.options.requestsCaptureApproval, let active = self.session {
                self.controlClosed(active.control)
            }
            self.trust.forget()
            HostTrustFile.forget()
            Status.emit(["event": "tablet-forgotten"])
        }
    }

    // MARK: Video channels

    private func acceptUDP(_ c: NWConnection) {
        guard isLAN(c) else { c.cancel(); return }
        c.start(queue: q)
        c.receiveMessage { [weak self] data, _, _, _ in
            guard let self = self, let data = data, let token = ClientHello.decode(data),
                  let s = self.session, s.readyForMixerControls, s.token == token else { c.cancel(); return }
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
                  let s = self.session, s.readyForMixerControls, s.token == token else { c.cancel(); return }
            let sink = TCPSink(c)
            sink.onDrop = { [weak s] in s?.noteDroppedFrame() }
            s.attach(sink: sink, fecGroup: 0)
        }
    }

    // MARK: Housekeeping

    private func emitStats() {
        if let pending = pendingShare {
            if shareApproval.expired(now: ProcessInfo.processInfo.systemUptime) {
                pendingShare = nil
                shareApproval.revoke()
                send(.reject(reason: "The Mac did not start sharing. Connect again when ready."), on: pending.control, thenClose: true)
                Status.emit(["event": "client-disconnected", "name": pending.hello.name, "reason": "approval-expired"])
            } else {
                // Existing Android clients ignore this type but their pre-welcome read timeout stays alive.
                send(.sharePending, on: pending.control)
            }
            return
        }
        guard let s = session, s.readyForMixerControls else { return }
        Status.emit(s.stats())
        syncMixer(for: s)
    }

    private func syncMixer(for s: ClientSession, command: MixerCommand? = nil) {
        guard s.readyForMixerControls, s.supportsMixerControls else { return }
        if let command, s.pendingMixerCommands.count < 8 { s.pendingMixerCommands.append(command) }
        guard !mixerRequestInFlight else { return }
        let command = s.pendingMixerCommands.isEmpty ? nil : s.pendingMixerCommands.removeFirst()
        mixerRequestInFlight = true
        MixerBridge.request(command, queue: q) { [weak self, weak s] state in
            guard let self else { return }
            self.mixerRequestInFlight = false
            guard let s, self.session === s else { return }
            let current = state ?? MixerState(available: false)
            if s.lastMixerState != current {
                s.lastMixerState = current
                self.send(.mixerState(current), on: s.control)
            }
            if !s.pendingMixerCommands.isEmpty { self.syncMixer(for: s) }
        }
    }

    private func beginActivity() {
        PowerControl.keepDisplayAwake(true)
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled, .latencyCritical],
            reason: "Mirroring to DexCast Tablet")
    }

    private func endActivity() {
        PowerControl.keepDisplayAwake(false)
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
    private var stopped = false
    private func canStart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped
    }
    private func remember(_ pipeline: DisplayPipeline, stream: UInt8) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return false }
        pipelines[stream] = pipeline
        return true
    }
    private var active: Set<UInt8> = [0]
    private(set) var mode: ControlMessage.ViewMode = .single
    private(set) var primaryStream: UInt8 = 0
    private var sink: VideoSink?
    private var fragmenter = Fragmenter()
    private var seq: [UInt8: UInt32] = [:]
    private var framesSent: [UInt8: Int] = [:]
    private var droppedFrames = 0
    private var started = HostClock.nowUs()

    let trustToken: String?
    var readyForMixerControls = false
    var lastMixerState: MixerState?
    var pendingMixerCommands: [MixerCommand] = []
    var supportsMixerControls: Bool { hello.features?.contains(MixerCommand.feature) == true }

    init(control: NWConnection, hello: ControlMessage.Hello, options: HostOptions, trustToken: String? = nil) {
        self.control = control
        self.hello = hello
        self.options = options
        self.trustToken = trustToken
        // v5: "auto" quality from the tablet's hello turns on auto-tune right away.
        if hello.quality == "auto" { tuner = AutoTuner() }
    }

    func start() async throws -> ControlMessage.Welcome {
        try Task.checkCancellation()
        guard canStart() else { throw CancellationError() }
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
            try Task.checkCancellation()
            guard remember(p, stream: d.stream) else { throw CancellationError() }
            // With --no-warm only the shown screen is captured; others start on demand.
            if options.warmStandby || d.stream == 0 {
                try await p.start()
                if Task.isCancelled || !canStart() { p.stop(); throw CancellationError() }
            }
        }
        try Task.checkCancellation()
        guard canStart() else { throw CancellationError() }
        audioDisplay = displays.first?.scDisplay
        if hello.audio == true && options.audio { setAudio(true) }
        if let t = tuner { apply(t.level) }
        let mode = displays.first?.scWindow != nil ? "window" : (VirtualTabletDisplay.displayID != nil ? "extend" : "mirror")
        Status.emit(["event": "mode", "mode": mode])
        return .init(session: String(token), udpPort: Int(options.udpPort), tcpVideoPort: Int(options.tcpVideoPort),
                     codec: options.codec.rawValue, fps: fps, displays: displays.map(\.wire),
                     trust: hello.proto >= 4 ? trustToken : nil,
                     features: Proto14.features + (supportsMixerControls ? [MixerCommand.feature] : []), mac: HardwareAddress.primary(), mode: mode)
    }

    // MARK: v5

    func inputBounds(_ stream: UInt8) -> InputMath.Rect? {
        lock.lock(); let p = pipelines[stream]; lock.unlock()
        return p?.display.inputBounds
    }

    private var tuner: AutoTuner?

    func setAuto(_ on: Bool) {
        lock.lock()
        if on { if tuner == nil { tuner = AutoTuner() } } else { tuner = nil }
        let level = tuner?.level
        lock.unlock()
        if let l = level { apply(l) }
    }

    /// Once a second from a v5 tablet: drives auto-tune and the host status line.
    func viewerStats(fps: Double, latencyMs: Double?, lossPct: Double) {
        lock.lock()
        let changed = tuner?.update(lossPct: lossPct, latencyMs: latencyMs)
        lock.unlock()
        Status.emit(["event": "viewer-stats", "fps": fps, "latencyMs": latencyMs ?? -1, "lossPct": lossPct,
                     "light": StatusLight.grade(fps: fps, latencyMs: latencyMs, lossPct: lossPct).rawValue])
        if let l = changed {
            apply(l)
            Status.emit(["event": "autotune", "mbps": l.bitrate / 1_000_000, "fps": l.fps])
        }
    }

    private func apply(_ l: AutoTuner.Level) {
        lock.lock(); let ps = pipelines; let both = mode == .both; lock.unlock()
        let fpsCap = min(l.fps, min(options.fps, max(30, hello.maxFps)))
        for (_, p) in ps { p.setBitrate(both ? l.bitrate / 2 : l.bitrate); p.setFrameRate(fpsCap) }
    }

    // Recording (Mac screen -> ~/Movies/DexCast), straight from the encoder, plus Mac audio.
    private var recorder: ClipRecorder?
    private var recordStream: UInt8 = 0
    private var audioForRecorder = false

    func startRecording() {
        if let why = ClipRecorder.admission() {
            Status.emit(["event": "recording", "on": false, "message": "Can't record: \(why)"]); return
        }
        lock.lock()
        guard recorder == nil else { lock.unlock(); return }
        let r = ClipRecorder(url: ClipRecorder.newURL(source: "Mac"), withAudio: options.audio, source: "Mac screen", role: "screen")
        r.onLowDisk = { [weak self] in
            Status.emit(["event": "notice", "message": "The disk is almost full, so the recording was finished and saved."])
            DispatchQueue.global().async { self?.finishRecording() }
        }
        recorder = r
        recordStream = primaryStream
        let p = pipelines[primaryStream]
        lock.unlock()
        if options.audio { audioForRecorder = true; setAudio(true, forRecorder: true) }
        p?.requestKeyframe()
        Status.emit(["event": "recording", "on": true, "path": r.url.path])
    }

    func addMarker(_ name: String?) {
        lock.lock(); let r = recorder; lock.unlock()
        guard let m = r?.mark(name) else { Status.emit(["event": "marker", "ok": false, "message": "Not recording yet"]); return }
        Status.emit(["event": "marker", "ok": true, "number": m.number, "seconds": m.seconds])
    }

    func finishRecording() {
        lock.lock(); let r = recorder; recorder = nil; lock.unlock()
        guard let r = r else { return }
        if audioForRecorder { audioForRecorder = false; if hello.audio != true || !tabletWantsAudio { setAudio(false) } }
        r.finish { url, err in
            if let url = url { Status.emit(["event": "recording", "on": false, "path": url.path]) }
            else { Status.emit(["event": "recording", "on": false, "message": "Recording failed: \(err ?? "unknown")"]) }
        }
    }

    // MARK: v4

    private var audioCapture: HostAudioCapture?
    private var audioDisplay: SCDisplay?
    /// What the tablet asked for (hello.audio / `audio`); recording may run capture without sending.
    private var tabletWantsAudio = false

    func setAudio(_ on: Bool, forRecorder: Bool = false) {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        if !forRecorder { tabletWantsAudio = on }
        let keep = on || (recorder != nil && audioForRecorder)
        let existing = audioCapture
        if !keep { audioCapture = nil }
        lock.unlock()
        if !keep { existing?.stop(); return }
        guard existing == nil, options.audio, let d = audioDisplay else { return }
        let cap = HostAudioCapture { [weak self] pkt in self?.sendAudio(pkt) }
        lock.lock(); audioCapture = cap; lock.unlock()
        Task {
            guard self.canStart() else { return }
            do {
                try await cap.start(display: d)
                if !self.canStart() { cap.stop() }
            } catch { Status.log("audio capture failed: \(error.localizedDescription)") }
        }
    }

    /// Audio rides the UDP video path only (the USB/TCP path stays video-only).
    private func sendAudio(_ pkt: Data) {
        lock.lock(); let s = sink as? UDPSink; let r = recorder; let send = tabletWantsAudio; lock.unlock()
        if send { s?.send([pkt], keyframe: false) }
        if let r = r, let a = AudioPacket.decode(pkt) {
            r.appendAudio(pcm16: a.payload, channels: Int(a.channels), rate: Int(a.sampleRate), captureUs: Int64(a.captureUs))
        }
    }

    /// The tablet's Sharper/Faster slider: bitrate only (resolution stays, so no encoder restart).
    func setQuality(_ p: QualityPreset) {
        lock.lock(); let ps = pipelines; let both = mode == .both; lock.unlock()
        let rate = both ? p.bitrate / 2 : p.bitrate
        for (_, pl) in ps { pl.setBitrate(rate) }
    }

    func stop() {
        lock.lock()
        stopped = true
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
                Task {
                    guard self.canStart() else { return }
                    try? await p.start()
                    if self.canStart() { p.requestKeyframe() } else { p.stop() }
                }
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
        if let r = recorder, frame.stream == recordStream, let sb = frame.sample { r.appendVideo(sb, keyframe: frame.keyframe) }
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
