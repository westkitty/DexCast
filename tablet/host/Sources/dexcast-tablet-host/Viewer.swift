#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import AudioToolbox
import CoreAudio
import CoreMedia
import Network
import CryptoKit
import DexMirrorProtocol

// "Tablet -> Mac" (protocol 1.1): `dexcast-tablet-host view` opens a window that shows the
// tablet's screen (sent by the DexCast Tablet app's Share mode) and sends mouse, scroll and
// keyboard input back to it. Plain AppKit so it builds with the Command Line Tools alone.

struct ViewerOptions {
    /// v8.3: how this viewer introduces itself (the Webcam Mixer says so; the phone shows "Streaming to …").
    var viewerLabel: String? = nil
    var cameraControls = false
    var host: String?
    var port: UInt16 = ShareDefaults.controlPort
    /// The address came from the last connection, not from the person: only tried after looking on the network.
    var hostRemembered = false
    var pairCode = ""
    var trust = ""
    var bonjourName = ""

    static let usage = """
    dexcast-tablet-host view — show the Galaxy Tab's screen on this Mac and control it.

    Usage: dexcast-tablet-host view (--pair-code NNNNNN | --trust TOKEN) [--host TABLET_IP] [--bonjour NAME] [--port N]
      --pair-code NNNNNN   first-time pairing: the 6-digit code shown on the tablet
      --trust TOKEN        64-hex device token stored after the first pairing (no code needed)
      --host IP            the tablet's IP address (default: find it on the LAN with Bonjour)
      --bonjour NAME       prefer this advertised name (e.g. "DexCast SM-X910") when browsing
      --port N             tablet control port (default 47110; video arrives on N+2 over UDP)
    In the window: click = tap, drag = swipe, scroll = swipe, typing = text into the focused field,
    Esc or right-click = Back, ⌘⇧H = Home, ⌘⇧R = Recent apps.
    Status lines for DexCast are printed to stdout as: DEXSTATUS {json}
    """

    static func parse(_ args: [String]) -> ViewerOptions {
        var o = ViewerOptions()
        var i = 0
        func next() -> String {
            i += 1
            guard i < args.count else { fail("missing value for \(args[i - 1])") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--pair-code":
                let c = next()
                guard c.count == 6, c.allSatisfy(\.isNumber) else { fail("pair code must be 6 digits") }
                o.pairCode = c
            case "--trust":
                let t = next().trimmingCharacters(in: .whitespaces).lowercased()
                guard DeviceToken.isWellFormed(t) else { fail("--trust must be a 64-character hex device token") }
                o.trust = t
            case "--bonjour":
                o.bonjourName = next().trimmingCharacters(in: .whitespaces)
            case "--host":
                let h = next().trimmingCharacters(in: .whitespaces)
                o.host = h.isEmpty ? nil : h
            case "--port":
                guard let p = UInt16(next()), p < 65000 else { fail("bad port") }
                o.port = p
            case "-h", "--help":
                print(usage); exit(0)
            default:
                fail("unknown option \(args[i])\n\n\(usage)")
            }
            i += 1
        }
        // v8.3: one pairing per device. With --bonjour, only that device's record is used (never another
        // device's token or address). Without it (old callers), the old single record if it's consistent.
        let store = DeviceTrustStore()
        store.migrate()
        if o.trust.isEmpty {
            let saved: TrustedTablet? = o.bonjourName.isEmpty
                ? ViewerTrustFile.load().flatMap { DeviceTrustStore.trustworthy($0) ? $0 : nil }
                : store.load(o.bonjourName)
            if let saved = saved, DeviceToken.isWellFormed(saved.token) {
                if saved.requiresPairing != true { o.trust = saved.token }
                if o.host == nil, let h = saved.host, !h.isEmpty { o.host = h }
                if o.host != nil, o.host == saved.host, o.port == ShareDefaults.controlPort {
                    o.port = saved.rememberedPort(camera: false) ?? 0
                    o.hostRemembered = true
                }
                if o.bonjourName.isEmpty { o.bonjourName = saved.bonjour ?? "" }
            }
        }
        guard !o.pairCode.isEmpty || !o.trust.isEmpty else {
            fail("first time, pass --pair-code (shown on the tablet). After that, DexCast remembers the tablet and View Tablet is enough.")
        }
        return o
    }
}

func describeHost(_ h: NWEndpoint.Host) -> String {
    switch h {
    case .name(let n, _): return n
    case .ipv4(let a): return "\(a)"
    case .ipv6(let a): return "\(a)"
    @unknown default: return "\(h)"
    }
}

extension NWBrowser.Result {
    /// Screen or camera, from a `bonjourWithTXTRecord` search.
    var shareKind: ShareKind {
        guard case .service(let name, _, _, _) = endpoint else { return .unknown }
        if case .bonjour(let txt) = metadata { return .of(bonjour: name, txt: txt["kind"]) }
        return .of(bonjour: name, txt: nil)
    }
}

/// A separate, bounded, LAN-only request to a paired Android foreground ready service.
/// It can ask Android to notify the user, but never starts capture or sends the device token.
private final class DirectReadyRequest {
    private let queue: DispatchQueue
    private let wanted: String
    private let trust: String
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var finished = false
    private let complete: (Bool) -> Void

    init(queue: DispatchQueue, wanted: String, trust: String, complete: @escaping (Bool) -> Void) {
        self.queue = queue; self.wanted = wanted; self.trust = trust; self.complete = complete
    }

    func start() {
        guard DeviceToken.isWellFormed(trust), !wanted.isEmpty else { finish(false); return }
        let b = NWBrowser(for: .bonjour(type: "_dexready._tcp", domain: nil), using: .tcp)
        browser = b
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished, self.connection == nil else { return }
            let choices = results.compactMap { r -> (String, NWEndpoint)? in
                if case .service(let name, _, _, _) = r.endpoint { return (name, r.endpoint) }
                return nil
            }
            guard let index = DirectReconnect.serviceIndex(names: choices.map { $0.0 }, wanted: self.wanted) else { return }
            self.browser?.cancel(); self.browser = nil
            self.connect(choices[index].1)
        }
        b.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish(false) }
        }
        b.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in self?.finish(false) }
    }

    private func connect(_ endpoint: NWEndpoint) {
        let c = NWConnection(to: endpoint, using: .tcp)
        connection = c
        c.stateUpdateHandler = { [weak self, weak c] state in
            guard let self, let c, !self.finished else { return }
            switch state {
            case .ready:
                guard case .hostPort(let host, _)? = c.currentPath?.remoteEndpoint,
                      LANGuard.isLocal(describeHost(host)) else { self.finish(false); return }
                c.receive(minimumIncompleteLength: 65, maximumLength: 65) { [weak self, weak c] data, _, _, error in
                    guard let self, let c, !self.finished, error == nil, let data,
                          data.count == 65, data.last == 10 else { self?.finish(false); return }
                    let nonce = String(decoding: data.dropLast(), as: UTF8.self)
                    guard DeviceToken.isWellFormed(nonce) else { self.finish(false); return }
                    let key = SymmetricKey(data: Data(self.trust.utf8))
                    let mac = CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(for: Data(("DexCast.DirectReady.v1:" + nonce).utf8), using: key)
                    let response = mac.map { String(format: "%02x", $0) }.joined() + "\n"
                    c.send(content: Data(response.utf8), completion: .contentProcessed { [weak self, weak c] err in
                        guard let self, let c, !self.finished, err == nil else { self?.finish(false); return }
                        c.receive(minimumIncompleteLength: 3, maximumLength: 3) { [weak self] bytes, _, _, error in
                            self?.finish(error == nil && bytes == Data("OK\n".utf8))
                        }
                    })
                }
            case .failed: self.finish(false)
            default: break
            }
        }
        c.start(queue: queue)
    }

    func cancel() { finish(false) }
    private func finish(_ accepted: Bool) {
        guard !finished else { return }
        finished = true
        browser?.cancel(); browser = nil
        connection?.cancel(); connection = nil
        complete(accepted)
    }
}

/// Network side of the viewer: control TCP to the tablet, UDP video from it.
final class ViewerSession {
    let opts: ViewerOptions
    let queue = DispatchQueue(label: "dexcast.viewer", qos: .userInteractive)
    let decoder: ViewerDecoder
    var onTitle: ((String) -> Void)?
    var onVideoSize: ((CGSize) -> Void)?
    var onFatal: ((String) -> Void)?
    // v4
    var onStats: ((StatusLight, String) -> Void)?
    var onNotice: ((String) -> Void)?
    var onClipboard: ((String) -> Void)?
    /// Phone notifications and deliberate clipboard pushes (protocol 1.5 B on the Mac, main thread).
    var onPhoneEvent: ((PhoneEvent) -> Void)?
    /// A new connection (or none): drop the old list. True when the device agreed to send notifications.
    var onPhoneReset: ((Bool) -> Void)?
    /// v8.2: the sharing device's display name from its welcome (main thread).
    var onCameraState: ((CameraSettings) -> Void)?
    var onCameraCapabilities: ((CameraCapabilities?) -> Void)?
    var onRemoteName: ((String) -> Void)?
    /// Q17: battery, temperature and Wi-Fi as the device reports them (main thread).
    var onHealth: ((DeviceHealth) -> Void)?
    /// Q40: transfer list updates (main thread).
    var onTransferAdd: ((TransferQueue.Item) -> Void)?
    var onTransferUpdate: ((String, (inout TransferQueue.Item) -> Void) -> Void)?
    private let cancelLock = NSLock()
    private var canceled: Set<String> = []
    private var lastProgress: [String: Date] = [:]
    /// A picture that was showing has ended (a notice), or a picture is showing again (nil).
    var onPictureLost: ((LostNotice?) -> Void)?
    private(set) var connected = false
    private var lossMeter = LossMeter()
    let audio = ViewerAudio()
    var audioOn = UserDefaults.standard.object(forKey: "playTabletAudio") as? Bool ?? true
    var preset = QualityPreset(rawValue: UserDefaults.standard.string(forKey: "quality") ?? "") ?? .balanced
    private var incoming: [String: (rx: FileReceiver, fh: FileHandle, part: URL, final: URL)] = [:]
    private let fileQueue = DispatchQueue(label: "dexcast.viewer.files", qos: .utility)

    private var browser: NWBrowser?
    private var control: NWConnection?
    private var video: NWConnection?
    private var deframer = StreamDeframer(width: .u32)
    private var reassembler = Reassembler(stream: 0)
    private var token: UInt64 = 0
    private var timers: [DispatchSourceTimer] = []
    private var lastControlRx = Date()
    private var lastKeyframeAsk = Date.distantPast
    private var firstFrame = false
    private var videoStartedAt = Date.distantPast
    private var gap = VideoGap()
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var tabletName = "tablet"
    /// v8.3: the Bonjour name of the device this session is for (its pairing record's key).
    private var deviceKey: String?
    private var lastKnownIP: String?
    private var lastKnownPort: UInt16?
    private var rejectedFallback: String?
    private var direct: DirectReconnect
    private var isCachedAttempt = false
    private var explicitFirstAttempt = false
    private var ambiguousDiscovery = false
    /// The device answers on this network but shares only the other kind (screen or camera).
    private var onlyOtherKind = false
    private var shares: [(name: String, kind: ShareKind, endpoint: NWEndpoint)] = []
    private var settling = false
    private var readyRequest: DirectReadyRequest?
    private var lastReadyRequest = Date.distantPast
    private var generation = 0
    private var stopped = false
    /// Set when we must not reconnect (wrong pairing code). A new click of View Tablet starts a fresh process.
    private var noRetry = false
    // Stats for the window title.
    private var framesThisSecond = 0
    private var bytesThisSecond = 0
    private var rttMs: Double?

    init(opts: ViewerOptions, decoder: ViewerDecoder) {
        self.opts = opts
        self.decoder = decoder
        self.direct = DirectReconnect(code: opts.pairCode, trust: opts.trust)
        self.lastKnownIP = nil
        switch ViewerHostInput.parse(opts.host ?? "", ownAddresses: Self.localAddresses()) {
        case .host(let h, let p):
            let port = p ?? opts.port
            if port > 0 {
                hostTarget = (h, port); lastKnownIP = h; lastKnownPort = port
                explicitFirstAttempt = opts.trust.isEmpty && !opts.pairCode.isEmpty && !opts.hostRemembered
            }
        case .ownAddress(let a):
            Status.emit(["event": "error", "message": "\(a) is this Mac's own address. Leave the Tablet IP blank (DexCast finds the tablet itself) or type the address shown on the tablet."])
        case .invalid:
            Status.emit(["event": "error", "message": "That Tablet IP doesn't look right. Leave it blank, or type something like 192.168.1.23."])
        case .automatic:
            break
        }
        decoder.onNeedKeyframe = { [weak self] in self?.queue.async { self?.askKeyframe() } }
    }

    func start() { queue.async { self.begin() } }

    /// What to connect to when a tablet address was typed (or remembered). Nil = find it with Bonjour.
    private var hostTarget: (host: String, port: UInt16)?
    private var reconnect = ReconnectPolicy()

    private func begin() {
        guard !stopped, !noRetry else { return }
        generation += 1
        isCachedAttempt = false
        ambiguousDiscovery = false
        onlyOtherKind = false
        if explicitFirstAttempt, let t = hostTarget {
            explicitFirstAttempt = false
            connect(to: .hostPort(host: NWEndpoint.Host(t.host), port: NWEndpoint.Port(rawValue: t.port)!))
        } else {
            // Never keep dialing an old DHCP address before looking for a new advertisement.
            browse()
        }
    }

    private func fallback() -> Bool {
        // A device seen sharing only the other kind has nothing for us; its old port may now belong to that share.
        guard !ambiguousDiscovery, !onlyOtherKind,
              !direct.trust.isEmpty || (opts.hostRemembered && !direct.code.isEmpty), let ip = lastKnownIP, let port = lastKnownPort,
              port > 0, rejectedFallback != "\(ip):\(port)" else { return false }
        isCachedAttempt = !direct.trust.isEmpty   // with a typed code, a refusal must reach the person
        Status.emit(["event": "viewer-fallback", "host": ip, "reason": "trying the last authenticated address"])
        connect(to: .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: port)!))
        return true
    }

    private func browse() {
        title(opts.cameraControls ? "looking for its camera on this Wi-Fi…" : "looking for the tablet on this Wi-Fi…")
        Status.emit(["event": "viewer-browsing"])
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ShareDefaults.serviceType, domain: nil), using: .tcp)
        browser = b
        let gen = generation
        shares = []; settling = false
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self, gen == self.generation, self.control == nil else { return }
            self.shares = results.compactMap { r in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                return (name, r.shareKind, r.endpoint)
            }
            self.chooseShare(settled: false)
        }
        b.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, gen == self.generation, self.control == nil else { return }
            self.browser?.cancel(); self.browser = nil
            self.requestScreenSharingIfReady()
            if !self.fallback() {
                let message = self.waitingMessage()
                self.title(message)
                Status.emit(["event": "viewer-waiting", "message": message])
                self.scheduleRetry()
            }
        }
    }

    private func chooseShare(settled: Bool) {
        guard browser != nil, control == nil else { return }
        let choice = ShareChoice.pick(shares.map { ($0.name, $0.kind) }, wanted: opts.bonjourName, camera: opts.cameraControls)
        ambiguousDiscovery = choice == .ambiguous
        onlyOtherKind = choice == .otherKind
        let index: Int
        switch choice {
        case .take(let i): index = i
        case .settle(let i) where settled: index = i
        case .settle:
            guard !settling else { return }
            settling = true
            let gen = generation
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, gen == self.generation else { return }
                self.settling = false
                self.chooseShare(settled: true)
            }
            return
        default: return
        }
        browser?.cancel(); browser = nil
        let share = shares[index]
        tabletName = DeviceKey.model(fromBonjour: share.name)
        deviceKey = DeviceKey.canonical(share.name)
        Status.emit(["event": "viewer-resolved", "bonjour": share.name])
        connect(to: share.endpoint)
    }

    private func waitingMessage() -> String {
        if ambiguousDiscovery { return "More than one matching device is sharing. Stop sharing on the other one before proceeding." }
        if opts.cameraControls { return "Waiting for its camera. On it, open DexCast → Use as a webcam → Start." }
        if onlyOtherKind { return "It is sharing only its camera. To see its screen too, open DexCast on it → Share this screen → Start sharing." }
        return "Waiting for the tablet. On it, open DexCast → Share this screen → Start sharing (Entire screen). No Wireless debugging needed."
    }

    private func requestScreenSharingIfReady() {
        guard !opts.cameraControls, !ambiguousDiscovery, readyRequest == nil, !direct.trust.isEmpty,
              Date().timeIntervalSince(lastReadyRequest) >= 60 else { return }
        lastReadyRequest = Date()
        let request = DirectReadyRequest(queue: queue, wanted: opts.bonjourName, trust: direct.trust) { [weak self] accepted in
            guard let self else { return }
            self.readyRequest = nil
            if accepted && !self.connected && !self.stopped && !self.noRetry {
                let message = "Your tablet is ready. Tap the DexCast notification and approve Entire screen if Android asks."
                self.title(message)
                Status.emit(["event": "viewer-waiting", "message": message])
            }
        }
        readyRequest = request
        request.start()
    }

    private func connect(to endpoint: NWEndpoint) {
        title("connecting…")
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        let c = NWConnection(to: endpoint, using: params)
        control = c
        let gen = generation
        c.stateUpdateHandler = { [weak self] state in
            guard let self = self, gen == self.generation, self.control === c, !self.noRetry else { return }
            switch state {
            case .ready: self.controlReady(c)
            case .failed(let e): self.failedToConnect(e)
            case .waiting(let e):
                let msg = Self.friendlyWait(e)
                self.title(msg)
                Status.emit(["event": "viewer-waiting", "message": msg])
            case .cancelled: break
            default: break
            }
        }
        c.start(queue: queue)
        // A TCP connection is not a stream. Both connect and hello/welcome have a hard deadline.
        queue.asyncAfter(deadline: .now() + 8) { [weak self, weak c] in
            guard let self, let c, gen == self.generation, self.control === c,
                  !self.connected, !self.stopped, !self.noRetry else { return }
            self.lost("tablet did not complete the handshake")
        }
    }

    /// "Connection refused" etc. in words a person can act on.
    static func friendlyWait(_ e: NWError) -> String {
        let s = "\(e)"
        if s.contains("61") || s.lowercased().contains("refused") {
            return "Nothing is sharing at that address. On the tablet open DexCast → \"Share this screen to my Mac\" → Start."
        }
        if s.contains("65") || s.contains("64") || s.lowercased().contains("route") || s.lowercased().contains("host is down") {
            return "Can't reach the tablet. Is it on the same Wi-Fi as this Mac?"
        }
        return "Waiting for the tablet (\(s))"
    }

    /// This Mac's own IP addresses (typed by mistake for the tablet's).
    static func localAddresses() -> Set<String> {
        var out: Set<String> = ["127.0.0.1", "::1", "localhost"]
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return out }
        defer { freeifaddrs(ifap) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || sa.pointee.sa_family == UInt8(AF_INET6) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    out.insert(String(cString: host).split(separator: "%").first.map(String.init)?.lowercased() ?? "")
                }
            }
            p = cur.pointee.ifa_next
        }
        return out
    }

    private func remoteHost(_ c: NWConnection) -> NWEndpoint.Host? {
        if case .hostPort(let h, _)? = c.currentPath?.remoteEndpoint { return h }
        if case .hostPort(let h, _) = c.endpoint { return h }
        return nil
    }

    private func controlReady(_ c: NWConnection) {
        guard let host = remoteHost(c) else { lost("couldn't resolve the tablet's address"); return }
        let hs = describeHost(host)
        if case .name = host {} else if !LANGuard.isLocal(hs) {
            onFatal?("\(hs) isn't on your local network. DexCast only connects on the LAN.")
            stop(); return
        }
        lastControlRx = Date()
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 2560, height: 1600)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        send(.hello(.init(proto: Proto14.helloProto,
                          pairCode: direct.code.isEmpty ? nil : direct.code,
                          deviceToken: direct.trust.isEmpty ? nil : direct.trust,
                          name: opts.viewerLabel ?? (Host.current().localizedName ?? "Mac"),
                          maxWidth: Int(screen.width * scale), maxHeight: Int(screen.height * scale),
                          maxFps: 120, transport: .udp,
                          audio: audioOn, quality: preset.rawValue, features: Proto14.features + [DeviceHealth.feature, PhoneNotify.feature] + (opts.cameraControls ? ["camera-control"] : []))))
        receiveControl(c)
        title("pairing…")
    }

    private func receiveControl(_ c: NWConnection) {
        let gen = generation
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            guard let self = self, gen == self.generation else { return }
            if let d = data, !d.isEmpty {
                self.lastControlRx = Date()
                do {
                    for body in try self.deframer.push(d) {
                        if let e = PhoneEvent.parse(body) { self.handlePhone(e); continue }
                        if let m = try? ControlMessage.parse(body) { self.handle(m, host: self.remoteHost(c)) }
                    }
                } catch { self.lost("bad data from tablet"); return }
            }
            if done || err != nil {
                self.lost("tablet closed the connection", closedByDevice: err == nil || Self.closedByPeer(err)); return
            }
            self.receiveControl(c)
        }
    }

    private func handle(_ m: ControlMessage, host: NWEndpoint.Host?) {
        switch m {
        case .welcome(let w):
            guard !connected else { return }
            guard let t = UInt64(w.session), let host = host else { lost("bad welcome"); return }
            token = t
            decoder.codec = w.codec == "h264" ? .h264 : .hevc
            if let d = w.displays.first {
                tabletName = d.name
                let size = CGSize(width: d.width, height: d.height)
                let name = d.name
                DispatchQueue.main.async { self.onVideoSize?(size); self.onRemoteName?(name) }
            }
            // A remembered address may have been handed to the device's other share since. Don't settle on that one.
            let isCamera = DeviceKey.namesCamera(tabletName)
            if isCachedAttempt, isCamera != opts.cameraControls {
                rejectCachedEndpoint()
                lost("old address is now the device's other share")
                return
            }
            // v8.3: whose pairing is this? The device's own name decides, not the address we dialed.
            if !opts.bonjourName.isEmpty, !DeviceKey.sameDevice(bonjour: opts.bonjourName, screenName: tabletName) {
                if isCachedAttempt {
                    rejectCachedEndpoint()
                    lost("old address belongs to another device")
                    return
                }
                noRetry = true
                Status.emit(["event": "viewer-wrong-device", "wanted": opts.bonjourName, "found": tabletName])
                onFatal?("Found \(tabletName) at that address, not \(DeviceKey.model(fromBonjour: opts.bonjourName)). Press View again; DexCast will look it up by name.")
                stop(); return
            }
            let key: String = {
                if let k = deviceKey, DeviceKey.sameDevice(bonjour: k, screenName: tabletName) { return k }
                if !opts.bonjourName.isEmpty { return DeviceKey.canonical(opts.bonjourName) }
                return DeviceKey.bonjour(forScreenName: tabletName)
            }()
            deviceKey = key
            let store = DeviceTrustStore()
            readyRequest?.cancel()
            lastReadyRequest = .distantPast
            direct.accepted(token: w.trust)
            // Persist only the endpoint that completed authentication, including an advertised fallback port.
            if case .ipv4 = host, let c = control {
                lastKnownIP = describeHost(host)
                if case .hostPort(_, let port) = c.currentPath?.remoteEndpoint ?? c.endpoint {
                    lastKnownPort = port.rawValue
                } else {
                    lastKnownPort = nil
                }
                rejectedFallback = nil
                Status.emit(["event": "viewer-resolved", "host": lastKnownIP ?? ""])
            }
            if DeviceToken.isWellFormed(direct.trust) {
                store.remember(bonjour: key, token: direct.trust, host: lastKnownIP, name: DeviceKey.model(fromScreenName: tabletName),
                               port: lastKnownPort, camera: isCamera)
                Status.emit(["event": "viewer-trusted", "name": tabletName, "bonjour": key, "host": lastKnownIP ?? ""])
            }
            tabletFeatures = w.features ?? []
            let notify = tabletFeatures.contains(PhoneNotify.feature)
            DispatchQueue.main.async { self.onPhoneReset?(notify) }   // the phone resends what is in its shade
            // v5: auto-tune runs on the tablet (it knows its encoder); old tablets keep the fixed preset.
            if autoQuality && tabletFeatures.contains("autotune") { send(.autoQuality(fallback: preset)) }
            firstFrame = false
            gap = VideoGap()
            videoStartedAt = Date()
            Status.emit(["event": opts.cameraControls ? "viewer-connected" : "viewer-authenticated", "name": tabletName, "codec": w.codec])
            startVideo(host: host, port: UInt16(w.udpPort))
            startTimers()
            connected = true
            title("waiting for video…")
        case .reject(let reason) where reason.hasPrefix(ShareReplaced.prefix):
            // v8.3: another viewer (the Webcam Mixer, another window) took this device. Don't take it back.
            noRetry = true
            let by = ShareReplaced.viewer(from: reason)
            Status.emit(["event": "viewer-replaced", "by": by])
            onFatal?("\(tabletName) is now showing on \(by). This window stopped so they don't take turns.")
            stop()
        case .reject(let reason):
            // A stale IP is not proof the intended device forgot us. Wait for its live service.
            if isCachedAttempt && !connected {
                rejectCachedEndpoint()
                lost("last address rejected the connection; rediscovering")
                return
            }
            noRetry = true
            let pairAgain = reason.caseInsensitiveCompare("unknown device") == .orderedSame
            if pairAgain, !opts.bonjourName.isEmpty, !direct.trust.isEmpty {
                DeviceTrustStore().markPairingRequired(opts.bonjourName, rejectedToken: direct.trust)
            }
            Status.emit(["event": "pairing-rejected", "reason": reason])
            let message = pairAgain ? "Pair this device again. Open DexCast on it and enter the new 6-digit code." :
                "The device refused the connection: \(reason). Check the 6-digit code shown on it."
            onFatal?(message)
            stop()
        case .pong(let t, _):
            rttMs = Double(HostClock.nowUs() - t) / 1000
        case .deviceHealth(let h):
            DispatchQueue.main.async { self.onHealth?(h) }
        case .clipboard(let text):
            DispatchQueue.main.async { self.onClipboard?(text) }
        case .cameraState(let settings) where tabletFeatures.contains("camera-control"):
            DispatchQueue.main.async { self.onCameraState?(settings) }
        case .cameraCapabilities(let caps) where tabletFeatures.contains("camera-control"):
            DispatchQueue.main.async { self.onCameraCapabilities?(caps) }
        case .size(let w, let h):
            // Rotation: the tablet rebuilt its encoder. The decoder also notices from the new SPS.
            let size = CGSize(width: w, height: h)
            DispatchQueue.main.async { self.onVideoSize?(size) }
            decoder.reset()
            askKeyframe()
        case .fileBegin(let id, let name, let size, let sha):
            beginIncoming(id: id, name: name, size: size, sha: sha)
        case .fileChunk(let id, let offset, let data):
            guard let e = incoming[id] else { return }
            if isCanceled(id) { failIncoming(id, "Canceled on the Mac"); return }
            do { let b = try e.rx.chunk(offset: offset, data: data); e.fh.write(b); progress(id, offset + Int64(data.count)) }
            catch { failIncoming(id, "\(error)") }
        case .fileEnd(let id):
            guard let e = incoming.removeValue(forKey: id) else { return }
            do {
                try e.rx.finish()
                try e.fh.close()
                try FileManager.default.moveItem(at: e.part, to: e.final)
                send(.fileResult(id: id, ok: true, reason: nil))
                notice("Saved \(e.final.lastPathComponent) to Downloads/DexCast")
                transfer(id) { $0.state = .done; $0.done = $0.size }
                Status.emit(["event": "file-received", "name": e.final.lastPathComponent])
            } catch {
                try? e.fh.close(); try? FileManager.default.removeItem(at: e.part)
                send(.fileResult(id: id, ok: false, reason: "\(error)"))
                notice("Couldn't receive \(e.final.lastPathComponent): \(error)")
                transfer(id) { $0.state = .failed("\(error)") }
            }
        case .fileResult(let id, let ok, let reason):
            if isCanceled(id) { transfer(id) { $0.state = .canceled }; return }
            notice(ok ? "The tablet saved the file in Downloads/DexCast" : "The tablet refused the file: \(reason ?? "error")")
            transfer(id) { $0.state = ok ? .done : .failed(reason ?? "refused by the device") }
        default:
            break
        }
    }

    // MARK: v4 files

    static var downloadsFolder: URL {
        let d = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        return d.appendingPathComponent(FileTransfer.folderName, isDirectory: true)
    }

    private func beginIncoming(id: String, name: String, size: Int64, sha: String) {
        do {
            let rx = try FileReceiver(id: id, name: name, size: size, sha256: sha)
            let dir = Self.downloadsFolder
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let unique = FileTransfer.uniqueName(rx.name) { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
            let final = dir.appendingPathComponent(unique)
            let part = dir.appendingPathComponent("." + unique + ".dexcast-part")
            FileManager.default.createFile(atPath: part.path, contents: nil)
            let fh = try FileHandle(forWritingTo: part)
            incoming[id]?.fh.closeFile()
            incoming[id] = (rx, fh, part, final)
            notice("Receiving \(unique)…")
            let item = TransferQueue.Item(id: id, name: unique, direction: .fromDevice, size: size, state: .sending, destination: final)
            DispatchQueue.main.async { self.onTransferAdd?(item) }
        } catch {
            send(.fileResult(id: id, ok: false, reason: "\(error)"))
            notice("Refused a file from the tablet: \(error)")
        }
    }

    private func failIncoming(_ id: String, _ why: String) {
        guard let e = incoming.removeValue(forKey: id) else { return }
        try? e.fh.close(); try? FileManager.default.removeItem(at: e.part)
        send(.fileResult(id: id, ok: false, reason: why))
        notice("Couldn't receive \(e.final.lastPathComponent): \(why)")
        let canceledHere = isCanceled(id)
        transfer(id) { $0.state = canceledHere ? .canceled : .failed(why) }
    }

    // MARK: Q40 transfer list

    private func transfer(_ id: String, _ f: @escaping (inout TransferQueue.Item) -> Void) {
        DispatchQueue.main.async { self.onTransferUpdate?(id, f) }
    }
    /// Progress at most 5 times a second per transfer, so the list never slows the picture.
    private func progress(_ id: String, _ done: Int64) {
        let now = Date()
        cancelLock.lock()
        if let t = lastProgress[id], now.timeIntervalSince(t) < 0.2 { cancelLock.unlock(); return }
        lastProgress[id] = now
        cancelLock.unlock()
        transfer(id) { $0.done = done }
    }
    private func isCanceled(_ id: String) -> Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return canceled.contains(id) }
    /// Stops a transfer. An outgoing one ends early, so the device's checksum fails and it deletes the part;
    /// an incoming one is refused at its next chunk and the partial file is removed here.
    func cancelTransfer(_ id: String) {
        cancelLock.lock(); canceled.insert(id); cancelLock.unlock()
        queue.async { if self.incoming[id] != nil { self.failIncoming(id, "Canceled on the Mac") } }
        transfer(id) { $0.state = .canceled }
    }

    /// Mac -> tablet: chunked over the control connection, SHA-256 checked by the tablet.
    /// One file at a time (a serial queue), so transfers never crowd out the picture.
    func sendFiles(_ urls: [URL]) {
        for url in urls {
            let id = UUID().uuidString.lowercased()
            let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            let item = TransferQueue.Item(id: id, name: url.lastPathComponent, direction: .toDevice, size: size, source: url)
            DispatchQueue.main.async { self.onTransferAdd?(item) }
            fileQueue.async { self.sendFile(url, id: id) }
        }
    }

    private func sendFile(_ url: URL, id: String) {
        let name = url.lastPathComponent
        func fail(_ why: String) { notice(why); transfer(id) { $0.state = .failed(why) } }
        if isCanceled(id) { return }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value else { fail("\(name) isn't a regular file"); return }
        guard size <= FileTransfer.maxBytes else { fail("\(name) is over 2 GB"); return }
        guard let c = queue.sync(execute: { connected ? control : nil }) else { fail("Not connected to the tablet"); return }
        guard let reader = try? FileHandle(forReadingFrom: url) else { fail("Can't read \(name)"); return }
        transfer(id) { $0.state = .sending }
        defer { try? reader.close() }
        var hasher = CryptoKit.SHA256()
        while true {
            let d = reader.readData(ofLength: 1 << 20)
            if d.isEmpty { break }
            hasher.update(data: d)
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let inflight = DispatchSemaphore(value: 8)
        func push(_ m: ControlMessage) -> Bool {
            guard let d = try? m.framed() else { return false }
            inflight.wait()
            c.send(content: d, completion: .contentProcessed { _ in inflight.signal() })
            return true
        }
        notice("Sending \(name)…")
        _ = push(.fileBegin(id: id, name: FileTransfer.sanitizeName(name), size: size, sha256: sha))
        reader.seek(toFileOffset: 0)
        var off: Int64 = 0
        while true {
            let d = reader.readData(ofLength: FileTransfer.chunkBytes)
            if d.isEmpty { break }
            if queue.sync(execute: { control }) !== c { fail("Lost the tablet while sending \(name)"); return }
            if isCanceled(id) { break }   // fileEnd below makes the device discard the partial file
            _ = push(.fileChunk(id: id, offset: off, data: d))
            off += Int64(d.count)
            progress(id, off)
        }
        _ = push(.fileEnd(id: id))
        if !isCanceled(id) { transfer(id) { $0.done = size; $0.state = .verifying } }
    }

    private func notice(_ s: String) {
        Status.emit(["event": "notice", "message": s])
        DispatchQueue.main.async { self.onNotice?(s) }
    }

    // MARK: v4 settings

    /// M07: the Webcam Mixer picks this session's quality from where its picture appears. Not saved as the
    /// viewer's own default, and it turns the device's own auto-tuning off for this session only.
    func applyMixerQuality(_ p: QualityPreset) {
        queue.async { self.autoQuality = false; self.preset = p; self.send(.quality(p)) }
    }

    func setQuality(_ p: QualityPreset) {
        UserDefaults.standard.set(p.rawValue, forKey: "quality")
        queue.async { self.preset = p; self.send(.quality(p)) }
    }

    // MARK: v5

    var autoQuality = UserDefaults.standard.object(forKey: "autoQuality") as? Bool ?? true
    private(set) var tabletFeatures: [String] = []
    private var recorder: ClipRecorder?
    var onRecording: ((Bool, String) -> Void)?

    func setAutoQuality(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "autoQuality")
        queue.async {
            self.autoQuality = on
            if on && self.tabletFeatures.contains("autotune") { self.send(.autoQuality(fallback: self.preset)) }
            else { self.send(.quality(self.preset)) }
        }
    }

    /// Records the tablet's picture and sound to ~/Movies/DexCast (no re-encode for the video).
    func toggleRecording() {
        queue.async {
            if let r = self.recorder {
                self.recorder = nil
                self.decoder.recordTap = nil
                r.finish { url, err in
                    let msg = url.map { "Saved \($0.lastPathComponent) in Movies/DexCast" } ?? "Recording failed: \(err ?? "unknown")"
                    Status.emit(["event": "recording", "on": false, "path": url?.path ?? "", "message": msg])
                    DispatchQueue.main.async { self.onRecording?(false, msg) }
                }
                return
            }
            if let why = ClipRecorder.admission() {
                Status.emit(["event": "recording", "on": false, "message": "Can't record: \(why)"])
                DispatchQueue.main.async { self.onRecording?(false, "Can't record: \(why)") }
                return
            }
            let r = ClipRecorder(url: ClipRecorder.newURL(source: "Tablet"), withAudio: true, source: "Tablet", role: "tablet")
            r.onLowDisk = { [weak self] in
                self?.queue.async { if self?.recorder === r { self?.notice("The disk is almost full, so the recording was finished and saved."); self?.toggleRecording() } }
            }
            self.recorder = r
            self.decoder.recordTap = { data, fd, key, pts in r.appendVideo(lengthPrefixed: data, format: fd, keyframe: key, ptsUs: pts) }
            self.askKeyframe()
            Status.emit(["event": "recording", "on": true, "path": r.url.path])
            DispatchQueue.main.async { self.onRecording?(true, "Recording to Movies/DexCast…") }
        }
    }

    var isRecording: Bool { queue.sync { recorder != nil } }
    var recordingPath: String? { queue.sync { recorder?.url.path } }
    /// Q43: a numbered (or named) marker at this point of the recording.
    func addMarker(_ name: String?) -> RecordingMarker? {
        guard let r = queue.sync(execute: { recorder }) else { return nil }
        return r.mark(name)
    }

    /// Webcam Mixer: audio packets go here instead of this window's speaker player (network queue).
    var onAudioPacket: ((AudioPacket) -> Void)?
    /// Asks the device for sound (or stops asking) without changing the viewer's saved preference.
    func requestAudio(_ on: Bool) { queue.async { self.audioOn = on; self.send(.audio(on)) } }

    func setAudio(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "playTabletAudio")
        queue.async { self.audioOn = on; self.send(.audio(on)); if !on { self.audio.stop() } }
    }

    private func startVideo(host: NWEndpoint.Host, port: UInt16) {
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        let v = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: params)
        video = v
        let gen = generation
        v.stateUpdateHandler = { [weak self] state in
            guard let self = self, gen == self.generation else { return }
            if case .ready = state { self.sendVideoHello(); self.receiveVideo(v) }
        }
        v.start(queue: queue)
    }

    private func sendVideoHello() {
        video?.send(content: ClientHello.encode(token: token), completion: .contentProcessed { _ in })
    }

    private func receiveVideo(_ v: NWConnection) {
        let gen = generation
        v.receiveMessage { [weak self] data, _, _, err in
            guard let self = self, gen == self.generation else { return }
            if let d = data, !d.isEmpty, AudioPacket.isAudio(d) {
                if let p = AudioPacket.decode(d) {
                    if let route = self.onAudioPacket { route(p) } else if self.audioOn { self.audio.play(p) }
                    self.recorder?.appendAudio(pcm16: p.payload, channels: Int(p.channels), rate: Int(p.sampleRate), captureUs: Int64(p.captureUs))
                }
            } else if let d = data, !d.isEmpty {
                self.bytesThisSecond += d.count
                for ev in self.reassembler.push(d) {
                    switch ev {
                    case .frame(let f):
                        if !self.firstFrame {
                            self.firstFrame = true
                            DispatchQueue.main.async { self.onPictureLost?(nil) }
                            if !self.opts.cameraControls { Status.emit(["event": "viewer-connected", "name": self.tabletName]) }
                        }
                        self.reconnect.reset()
                        self.direct.receivedFrame()
                        self.framesThisSecond += 1
                        self.gap.frame(at: self.now)
                        self.lossMeter.delivered()
                        self.decoder.decode(f.data, ptsUs: Int64(f.captureUs))
                    case .needKeyframe:
                        self.askKeyframe()
                    }
                }
            }
            if err == nil { self.receiveVideo(v) }
            else if self.connected { self.lost("video connection lost", closedByDevice: Self.closedByPeer(err)) }
        }
    }

    private func askKeyframe() {
        guard control != nil, Date().timeIntervalSince(lastKeyframeAsk) > 0.2 else { return }
        lastKeyframeAsk = Date()
        send(.keyframe(stream: 0))
    }

    private func startTimers() {
        let gen = generation
        func every(_ s: Double, _ f: @escaping () -> Void) {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + s, repeating: s)
            t.setEventHandler { [weak self] in if let self = self, gen == self.generation { f() } }
            t.resume()
            timers.append(t)
        }
        every(0.5) { [weak self] in
            guard let self = self else { return }
            self.send(.ping(clientUs: HostClock.nowUs()))
            if Date().timeIntervalSince(self.lastControlRx) > 5 { self.lost("tablet stopped answering") }
        }
        every(1.0) { [weak self] in
            guard let self = self else { return }
            self.sendVideoHello()   // keepalive; also re-opens the path after Wi-Fi hiccups
            if !self.firstFrame && !self.opts.cameraControls {
                let elapsed = Date().timeIntervalSince(self.videoStartedAt)
                if elapsed >= 15 { self.lost("no video received"); return }
                if elapsed >= 3 { self.askKeyframe() }
            }
            if self.firstFrame && !self.opts.cameraControls {
                switch self.gap.tick(at: self.now, canRefresh: self.tabletFeatures.contains(VideoGap.feature)) {
                case .none: break
                case .ask: self.askKeyframe()
                case .reconnect: self.lost("the picture stopped"); return
                }
            }
            let mbps = Double(self.bytesThisSecond) * 8 / 1_000_000
            let rtt = self.rttMs.map { String(format: " · RTT %.0f ms", $0) } ?? ""
            if self.firstFrame {
                switch self.gap.state {
                case .live: self.title("\(self.framesThisSecond) fps · " + String(format: "%.1f", mbps) + " Mbps" + rtt)
                case .still: self.title("connected · picture not changing")
                case .paused: self.title("picture paused, getting it back…")
                }
            }
            // v4 status light: latency is half the control round trip (the two clocks aren't synced).
            let loss = self.lossMeter.take(totalLost: self.reassembler.framesLost)
            let lat = self.rttMs.map { $0 / 2 }
            let fps = Double(self.framesThisSecond)
            // A still screen sends almost nothing; grade the link, not the missing frames.
            let watching = self.firstFrame && !self.opts.cameraControls
            let still = watching && self.gap.state == .still
            let paused = watching && self.gap.state == .paused
            let light: StatusLight = paused ? .red : StatusLight.grade(fps: still ? 60 : fps, latencyMs: lat, lossPct: loss)
            let summary = paused ? "Picture paused, getting it back…"
                : still ? "Connected · picture not changing" : StatusLight.summary(fps: fps, latencyMs: lat, lossPct: loss)
            self.send(.stats(fps: fps, latencyMs: lat, lossPct: loss))
            DispatchQueue.main.async { self.onStats?(light, summary) }
            Status.emit(["event": "viewer-stats", "fps": self.framesThisSecond, "mbps": mbps, "rttMs": self.rttMs ?? -1])
            self.framesThisSecond = 0; self.bytesThisSecond = 0
        }
    }

    func send(_ m: ControlMessage) {
        guard let c = control, let d = try? m.framed() else { return }
        c.send(content: d, completion: .contentProcessed { _ in })
    }

    /// Input from the window (any thread).
    func sendInput(_ m: ControlMessage) { queue.async { self.send(m) } }

    /// Notifications only once the device agreed to the "notify" feature; a deliberate clipboard push always.
    private func handlePhone(_ e: PhoneEvent) {
        if case .clipboardPush = e {} else if !tabletFeatures.contains(PhoneNotify.feature) { return }
        DispatchQueue.main.async { self.onPhoneEvent?(e) }
    }

    /// Reply to or dismiss a phone notification (PhoneAnswer builds the framed message).
    func sendPhoneAnswer(_ framed: Data?) {
        guard let f = framed else { return }
        queue.async { guard self.connected else { return }; self.control?.send(content: f, completion: .contentProcessed { _ in }) }
    }

    func sendCameraSettings(_ settings: CameraSettings) {
        queue.async {
            guard self.connected, self.tabletFeatures.contains("camera-control") else { return }
            self.send(.cameraControl(settings))
        }
    }

    /// v8: an already-framed control message the enum doesn't model (e.g. the camera flip command).
    func sendRawControl(_ framed: Data) {
        queue.async { self.control?.send(content: framed, completion: .contentProcessed { _ in }) }
    }

    private func teardown() {
        if let r = recorder { recorder = nil; decoder.recordTap = nil; r.finish { url, _ in
            if let url = url { Status.emit(["event": "recording", "on": false, "path": url.path]) } } }
        generation += 1
        timers.forEach { $0.cancel() }; timers = []
        browser?.cancel(); browser = nil
        control?.cancel(); control = nil
        video?.cancel(); video = nil
        deframer = StreamDeframer(width: .u32)
        reassembler = Reassembler(stream: 0)
        lossMeter = LossMeter()
        decoder.reset()
        audio.stop()
        connected = false
        firstFrame = false
        framesThisSecond = 0; bytesThisSecond = 0; rttMs = nil
        for (_, e) in incoming { try? e.fh.close(); try? FileManager.default.removeItem(at: e.part) }
        incoming = [:]
        DispatchQueue.main.async {
            self.onCameraCapabilities?(nil)
            self.onStats?(.off, "not connected")
        }
    }

    private func rejectCachedEndpoint() {
        if let ip = lastKnownIP, let port = lastKnownPort { rejectedFallback = "\(ip):\(port)" }
    }

    private func failedToConnect(_ e: NWError) {
        // Fresh Bonjour on the next cycle, rather than staying in a failed NWConnection.
        lost("connection failed: \(e)")
    }

    /// The device answered, but nothing is listening there any more: sharing ended, not the network.
    private static func closedByPeer(_ e: NWError?) -> Bool {
        guard case .posix(let code)? = e else { return false }
        return code == .ECONNRESET || code == .ECONNREFUSED
    }

    private func lost(_ why: String, closedByDevice: Bool = false) {
        guard !stopped, !noRetry else { return }
        if firstFrame {
            let notice = LostNotice(device: tabletName, closedByDevice: closedByDevice)
            DispatchQueue.main.async { self.onPictureLost?(notice) }
        }
        Status.emit(["event": "viewer-disconnected", "reason": why])
        teardown()
        DispatchQueue.main.async { self.onPhoneReset?(false) }   // the phone's list is no longer current
        switch ViewerPolicy.afterDisconnect(pairingRejected: noRetry, bonjourEndpoint: false, lastKnownIP: lastKnownIP) {
        case .stop:
            title(why)
        default:
            Status.log("viewer: \(why); reconnecting")
            title("\(why) — reconnecting…")
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        let gen = generation
        let delay = opts.cameraControls ? reconnect.nextDelay() : direct.nextDelay()
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.generation, self.control == nil, !self.stopped, !self.noRetry else { return }
            self.begin()
        }
    }

    func stop() {
        queue.async { self.stopped = true; self.readyRequest?.cancel(); self.teardown() }
    }

    private func title(_ s: String) {
        let t = "DexCast — \(tabletName) — \(s)"
        DispatchQueue.main.async { self.onTitle?(t) }
    }
}

/// Q36: mutes while the mouse button is held on it, and unmutes on release (even if released outside).
/// A notification's Reply/Dismiss button remembers which notification it belongs to.
final class PhoneNoteButton: NSButton {
    var noteKey = ""
}

/// Top-down document view for the notification list.
final class PhoneListView: NSView {
    override var isFlipped: Bool { true }
}

final class HoldButton: NSButton {
    var onHold: ((Bool) -> Void)?
    override func mouseDown(with event: NSEvent) {
        onHold?(true)
        super.mouseDown(with: event)   // tracks until the mouse button goes up
        onHold?(false)
    }
}

/// v4: plays the tablet's PCM16 audio (5 ms packets) through AVAudioEngine with a ~40 ms cushion.
final class ViewerAudio {
    private let explicitOnly: Bool
    private let sceneOutput = StrictSceneAudioOutput()
    // The explicit-only path must never instantiate the default-output engine or node.
    private let defaultEngine: AVAudioEngine?
    private let defaultNode: AVAudioPlayerNode?
    private var engine: AVAudioEngine { defaultEngine! } // Invariant: ordinary viewer path only.
    private var node: AVAudioPlayerNode { defaultNode! }

    init(explicitOnly: Bool = false) {
        self.explicitOnly = explicitOnly
        defaultEngine = explicitOnly ? nil : AVAudioEngine()
        defaultNode = explicitOnly ? nil : AVAudioPlayerNode()
    }

    @discardableResult
    func setExplicitOutput(_ id: AudioDeviceID?, uid: String?) -> Bool {
        guard explicitOnly, !muted else { return false }
        return sceneOutput.select(id, uid: uid)
    }

    @discardableResult
    func playExplicit(_ packet: AudioPacket) -> Bool {
        guard explicitOnly, !muted else { return false }
        return sceneOutput.enqueue(packet)
    }
    private var format: AVAudioFormat?
    private var policy = AudioJitterPolicy()
    private var attached = false
    /// Output device (CoreAudio id); nil = the Mac's current default output.
    private var outputDevice: AudioDeviceID?
    /// Q36: silences this Mac's playback only. Recording still gets the tablet's sound.
    var muted = false {
        didSet {
            if explicitOnly {
                if muted { sceneOutput.stop() }
                return
            }
            let m = muted
            DispatchQueue.main.async { self.node.volume = m ? 0 : 1 }
        }
    }
    /// Guards play/setup/stop. Never taken by AVAudio callbacks.
    private let lock = NSLock()
    /// Guards only queuedMs (taken by buffer-completion callbacks, never while calling AVAudio).
    private let qLock = NSLock()
    private var queuedMsValue = 0.0
    private var queuedMs: Double {
        get { qLock.lock(); defer { qLock.unlock() }; return queuedMsValue }
    }
    private func addQueued(_ d: Double) { qLock.lock(); queuedMsValue = max(0, queuedMsValue + d); qLock.unlock() }
    private func clearQueued() { qLock.lock(); queuedMsValue = 0; qLock.unlock() }

    func play(_ p: AudioPacket) {
        guard !explicitOnly, p.format == AudioPacket.formatPCM16, p.channels >= 1, p.channels <= 8, p.sampleRate >= 8000 else { return }
        lock.lock(); defer { lock.unlock() }
        let ch = Int(p.channels)
        if format == nil || format!.channelCount != AVAudioChannelCount(ch) || format!.sampleRate != Double(p.sampleRate) {
            guard setup(rate: Double(p.sampleRate), channels: ch) else { return }
        }
        guard let fmt = format else { return }
        let frames = p.payload.count / (2 * ch)
        guard frames > 0 else { return }
        let ms = Double(frames) * 1000 / Double(p.sampleRate)
        if policy.decide(seq: p.seq, queuedMs: queuedMs) == .drop { return }
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buf.floatChannelData else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        p.payload.withUnsafeBytes { raw in
            for i in 0..<frames {
                for c in 0..<ch {
                    let v = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: (i * ch + c) * 2, as: Int16.self))
                    dst[c][i] = Float(v) / 32768
                }
            }
        }
        addQueued(ms)
        node.scheduleBuffer(buf) { [weak self] in self?.addQueued(-ms) }
        if !node.isPlaying && policy.isPrimed { node.play() }
    }

    private func setup(rate: Double, channels: Int) -> Bool {
        node.stop()
        engine.stop()
        clearQueued()
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) else { return false }
        if !attached { engine.attach(node); attached = true }
        if let dev = outputDevice, let au = engine.outputNode.audioUnit {
            var d = dev
            let err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &d, UInt32(MemoryLayout<AudioDeviceID>.size))
            if err != noErr { Status.log("viewer: couldn't select audio output \(dev): \(err)") }
        }
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        node.volume = muted ? 0 : 1
        do { try engine.start() } catch { Status.log("viewer: audio output failed: \(error)"); format = nil; return false }
        format = fmt
        policy = AudioJitterPolicy()
        return true
    }

    /// Sends the sound to another output device from the next packet on.
    func setOutputDevice(_ id: AudioDeviceID?) {
        guard !explicitOnly else { return }
        lock.lock(); defer { lock.unlock() }
        guard id != outputDevice else { return }
        outputDevice = id
        if format != nil { node.stop(); engine.stop(); format = nil; clearQueued(); policy = AudioJitterPolicy() }
    }

    func stop() {
        if explicitOnly { sceneOutput.stop(); return }
        lock.lock(); defer { lock.unlock() }
        guard format != nil else { return }
        node.stop()
        engine.stop()
        format = nil
        clearQueued()
        policy = AudioJitterPolicy()
    }
}

/// Turns Annex B frames into CMSampleBuffers for AVSampleBufferDisplayLayer (which decodes
/// with VideoToolbox in hardware and shows each frame as soon as it's enqueued).
final class ViewerDecoder {
    let layer: AVSampleBufferDisplayLayer
    var codec: VideoCodecKind = .hevc
    var onNeedKeyframe: (() -> Void)?
    private var format: CMVideoFormatDescription?
    private var lastDims = CMVideoDimensions(width: 0, height: 0)
    var onDimensions: ((CGSize) -> Void)?

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func reset() {
        format = nil
        layer.flush()
    }

    /// v8 Webcam Mixer: when set, decoded-format samples go here (to a VideoToolbox session) instead of the layer.
    var sampleTap: ((CMSampleBuffer) -> Void)?
    /// v8.2: also gets every sample while the layer still shows it (View Tablet of a camera -> Zoom).
    var copyTap: ((CMSampleBuffer) -> Void)?

    /// v5 recording: gets each frame (length-prefixed NAL units) with its format and sender timestamp.
    var recordTap: ((Data, CMVideoFormatDescription, Bool, Int64) -> Void)?

    func decode(_ annexB: Data, ptsUs: Int64 = 0) {
        let nals = AnnexB.splitNALs(annexB)
        let params = nals.filter { AnnexB.isParameterSet($0, codec: codec) }
        if !params.isEmpty, let fd = makeFormat(params) {
            format = fd
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            if dims.width != lastDims.width || dims.height != lastDims.height {
                lastDims = dims
                let size = CGSize(width: Int(dims.width), height: Int(dims.height))
                DispatchQueue.main.async { self.onDimensions?(size) }
            }
        }
        let vcl = nals.filter { !AnnexB.isParameterSet($0, codec: codec) }
        guard let fd = format, !vcl.isEmpty else { onNeedKeyframe?(); return }
        let keyframe = !params.isEmpty
        let payload = AnnexB.lengthPrefixed(vcl)
        recordTap?(payload, fd, keyframe, ptsUs)
        guard let sb = makeSample(payload, format: fd, keyframe: keyframe) else { return }
        copyTap?(sb)
        if let tap = sampleTap { tap(sb); return }
        if layer.status == .failed {
            layer.flush()
            onNeedKeyframe?()
            if !keyframe { return }
        }
        layer.enqueue(sb)
    }

    private func makeFormat(_ params: [Data]) -> CMVideoFormatDescription? {
        let ordered: [Data]
        if codec == .hevc {
            func first(_ t: Int) -> Data? { params.first { AnnexB.nalType($0, codec: .hevc) == t } }
            guard let vps = first(32), let sps = first(33), let pps = first(34) else { return nil }
            ordered = [vps, sps, pps]
        } else {
            func first(_ t: Int) -> Data? { params.first { AnnexB.nalType($0, codec: .h264) == t } }
            guard let sps = first(7), let pps = first(8) else { return nil }
            ordered = [sps, pps]
        }
        let buffers = ordered.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers: [UnsafePointer<UInt8>] = buffers.map { UnsafePointer($0) }
        let sizes = ordered.map { $0.count }
        var fd: CMFormatDescription?
        let status: OSStatus = pointers.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { ss in
                if codec == .hevc {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: ordered.count,
                        parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
                }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: ordered.count,
                    parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
            }
        }
        guard status == noErr else { Status.log("viewer: bad parameter sets (\(status))"); return nil }
        return fd
    }

    private func makeSample(_ data: Data, format: CMVideoFormatDescription, keyframe: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                 blockLength: data.count, blockAllocator: kCFAllocatorDefault,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: 0, blockBufferOut: &block) == noErr, let bb = block else { return nil }
        let copied: OSStatus = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sb = sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            if !keyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return sb
    }
}

/// Black screen with a message, shown over the last picture once it has ended.
final class LostCover: NSView {
    let detail = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let heading = NSTextField(labelWithString: LostNotice.title)
        heading.font = .boldSystemFont(ofSize: 28)
        heading.textColor = .white
        detail.font = .systemFont(ofSize: 16)
        detail.textColor = NSColor(white: 0.8, alpha: 1)
        detail.alignment = .center
        detail.isSelectable = false
        let stack = NSStackView(views: [heading, detail])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 460),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32).withPriority(.defaultHigh),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    /// Clicks and dropped files still go to the screen view underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

/// The video view: shows the tablet and turns mouse/keyboard into touch and text messages.
final class TabletScreenView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    var videoSize = CGSize(width: 2960, height: 1848)
    var onInput: ((ControlMessage) -> Void)?
    /// v4: a mapped key or shortcut (see KeyMap); the delegate handles ⌘V specially.
    var onKey: ((String) -> Void)?
    var onFiles: (([URL]) -> Void)?
    /// Q37: false = view only. Pointer, scroll and keys stay on the Mac.
    var controlling = true { didSet { updateRing() } }
    /// Shortcuts that always stay on the Mac (the viewer's own menu commands), as "⌃⌥⇧⌘" + key.
    var localShortcuts: Set<String> = []
    private var dragging = false
    private var lastMove = Date.distantPast
    private var scroll = ScrollAccumulator()
    private var scrollTimer: Timer?
    private let lostCover = LostCover()

    /// Covers the last picture, so a frozen frame never looks live. nil shows the picture again.
    func showLost(_ notice: LostNotice?) {
        lostCover.isHidden = notice == nil
        guard let notice else { return }
        lostCover.detail.stringValue = notice.detail
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "\(LostNotice.title). \(notice.detail)",
                                        .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        lostCover.frame = bounds
        lostCover.autoresizingMask = [.width, .height]
        lostCover.isHidden = true
        addSubview(lostCover)
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.flushScroll() }
        registerForDraggedTypes([.fileURL])
        layer?.borderWidth = 0
        setAccessibilityLabel("Remote screen")
    }

    /// Focus indicator: an accent ring while keys and clicks go to the device; none in view-only.
    func updateRing() {
        let focused = window?.isKeyWindow == true && window?.firstResponder === self
        layer?.borderWidth = controlling && focused ? 2 : 0
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        setAccessibilityHelp(controlling ? "Clicks and keys go to the device" : "View only: nothing is sent to the device")
    }
    override func becomeFirstResponder() -> Bool { defer { DispatchQueue.main.async { self.updateRing() } }; return true }
    override func resignFirstResponder() -> Bool { defer { DispatchQueue.main.async { self.updateRing() } }; return true }

    static func shortcutKey(_ e: NSEvent) -> String {
        let f = e.modifierFlags
        return (f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) ? "⇧" : "") +
            (f.contains(.command) ? "⌘" : "") + (e.charactersIgnoringModifiers?.lowercased() ?? "")
    }

    // v4 drag-and-drop: files dropped here go to the tablet's Downloads/DexCast.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                               options: [.urlReadingFileURLsOnly: true]) as? [URL],
              !urls.isEmpty else { return false }
        onFiles?(urls)
        return true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }           // top-left origin, like the tablet
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
    }

    private func point(_ e: NSEvent, clamp: Bool) -> (x: Double, y: Double)? {
        let p = convert(e.locationInWindow, from: nil)
        return VideoFit.normalize(x: Double(p.x), y: Double(p.y), viewWidth: Double(bounds.width), viewHeight: Double(bounds.height),
                                  videoWidth: Double(videoSize.width), videoHeight: Double(videoSize.height), clamp: clamp)
    }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        guard controlling, let p = point(e, clamp: false) else { return }
        dragging = true
        onInput?(.pointer(action: .down, x: p.x, y: p.y))
    }

    override func mouseDragged(with e: NSEvent) {
        guard dragging, let p = point(e, clamp: true), Date().timeIntervalSince(lastMove) >= 0.004 else { return }
        lastMove = Date()
        onInput?(.pointer(action: .move, x: p.x, y: p.y))
    }

    override func mouseUp(with e: NSEvent) {
        guard dragging else { return }
        dragging = false
        let p = point(e, clamp: true) ?? (0.5, 0.5)
        onInput?(.pointer(action: .up, x: p.x, y: p.y))
    }

    override func rightMouseDown(with e: NSEvent) { if controlling { onInput?(.key("back")) } }

    override func scrollWheel(with e: NSEvent) {
        guard controlling, let p = point(e, clamp: true) else { return }
        let r = VideoFit.contentRect(viewWidth: Double(bounds.width), viewHeight: Double(bounds.height),
                                     videoWidth: Double(videoSize.width), videoHeight: Double(videoSize.height))
        guard r.width > 0, r.height > 0 else { return }
        // Precise (trackpad) deltas are points; a mouse wheel reports lines, so scale those up.
        let k = e.hasPreciseScrollingDeltas ? 1.0 : 24.0
        scroll.add(x: p.x, y: p.y, dx: Double(e.scrollingDeltaX) * k / r.width, dy: Double(e.scrollingDeltaY) * k / r.height)
        if e.phase == .ended || e.momentumPhase == .ended { flushScroll() }
    }

    private func flushScroll() {
        if let m = scroll.flush() { onInput?(m) }
    }

    private func mapped(_ e: NSEvent) -> String? {
        let f = e.modifierFlags
        return KeyMap.key(keyCode: e.keyCode, command: f.contains(.command), shift: f.contains(.shift),
                          option: f.contains(.option), control: f.contains(.control), characters: e.charactersIgnoringModifiers)
    }

    /// ⌘ shortcuts reach the view before the menu. Leave the app's own (⌘Q, ⌘W, ⌘M, ⌘H, ⌘O, ⌘,) alone.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, e.modifierFlags.contains(.command), window?.firstResponder === self else {
            return super.performKeyEquivalent(with: e)
        }
        let ch = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if !e.modifierFlags.contains(.shift), ["q", "w", "m", "h", "o", ","].contains(ch) { return super.performKeyEquivalent(with: e) }
        if localShortcuts.contains(Self.shortcutKey(e)) || !controlling { return super.performKeyEquivalent(with: e) }
        if let k = mapped(e) { onKey?(k); return true }
        return super.performKeyEquivalent(with: e)
    }

    override func keyDown(with e: NSEvent) {
        guard controlling else { super.keyDown(with: e); return }
        if let k = mapped(e) { onKey?(k); return }
        if e.modifierFlags.contains(.command) || e.modifierFlags.contains(.control) { super.keyDown(with: e); return }
        let text = (e.characters ?? "").filter { !$0.isASCII || ($0.asciiValue ?? 0) >= 0x20 && $0.asciiValue != 0x7F }
        // Arrow/function keys arrive as private-use characters; never type those.
        let typed = text.unicodeScalars.filter { !(0xF700...0xF8FF).contains($0.value) }
        if !typed.isEmpty { onInput?(.text(String(String.UnicodeScalarView(typed)))) }
    }
}

final class ViewerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let opts: ViewerOptions
    var window: NSWindow!
    var view: TabletScreenView!
    var session: ViewerSession!
    // v4 UI: status light + quality slider in the title bar, clipboard sync.
    private let light = NSView(frame: NSRect(x: 0, y: 0, width: 12, height: 12))
    private let statsLabel = NSTextField(labelWithString: "connecting…")
    private let slider = NSSlider(value: 0.5, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var clipboardTimer: Timer?
    private var lastPasteboardCount = -1
    // Q39: per-device, per-direction clipboard sharing. Unknown until the device says who it is: Off.
    private var clipPolicies = ViewerAppDelegate.loadClipPolicies()
    private var deviceName: String?
    private var clipPolicy: ClipboardPolicy { deviceName.map { clipPolicies.policy(for: $0) } ?? .off }
    private var echo = ClipboardEcho()
    private var clipItems: [NSMenuItem] = []
    // Q37
    private var gate = ViewerInputGate()
    private let modeButton = NSButton(title: "Controlling", target: nil, action: nil)
    private var controlItem: NSMenuItem?
    // Q42
    private var navButtons: [NSButton] = []
    private let holdMute = HoldButton(title: "Hold to Mute", target: nil, action: nil)
    private var muteItem: NSMenuItem?
    private var latchedMute = false
    // Q40
    private var transfers = TransferQueue()
    private var transferWindow: TransferWindow?
    // Q38
    private var followRotation = UserDefaults.standard.object(forKey: "viewerFollowRotation") as? Bool ?? true
    private var followItem: NSMenuItem?
    // Q17
    private var health: DeviceHealth?
    private var healthAt: Date?
    private var healthItem: NSMenuItem?
    private var lastHealthWarning: String?
    private var audioItem: NSMenuItem?
    private var qualityItems: [NSMenuItem] = []
    // v5
    private let autoBox = NSButton(checkboxWithTitle: "Auto", target: nil, action: nil)
    private let recButton = NSButton(title: "● Rec", target: nil, action: nil)
    private var autoItem: NSMenuItem?
    private var recItem: NSMenuItem?
    // Phone notifications (protocol 1.5 B): a bell with a count in the title bar, the list in a popover.
    private var phoneInbox = PhoneInbox()
    private var phoneFeature = false
    private let bellButton = NSButton(title: "", target: nil, action: nil)
    private var bellPopover: NSPopover?

    @objc private func autoToggled(_ b: NSButton) { setAuto(b.state == .on) }
    @objc private func toggleAutoMenu() { setAuto(!session.autoQuality) }
    private func setAuto(_ on: Bool) {
        session.setAutoQuality(on)
        autoBox.state = on ? .on : .off
        slider.isEnabled = !on
        syncMenuState()
    }
    @objc private func toggleRecording() { session.toggleRecording() }
    private func showRecording(_ on: Bool, _ msg: String) {
        guard UIGuard.check("showRecording") else { return }
        recButton.title = on ? "■ Stop" : "● Rec"
        recButton.contentTintColor = on ? .systemRed : nil
        recItem?.title = on ? "Stop Recording" : "Start Recording"
        statsLabel.stringValue = msg
    }

    init(opts: ViewerOptions) { self.opts = opts }

    func applicationDidFinishLaunching(_ n: Notification) {
        buildMenu()
        view = TabletScreenView(frame: NSRect(x: 0, y: 0, width: 1480, height: 924))
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "DexCast — tablet"
        window.contentView = view
        window.contentAspectRatio = NSSize(width: 2960, height: 1848)
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)

        let decoder = ViewerDecoder(layer: view.displayLayer)
        decoder.onDimensions = { [weak self] s in self?.setVideoSize(s) }
        session = ViewerSession(opts: opts, decoder: decoder)
        session.onTitle = { [weak self] t in self?.window.title = t }
        session.onVideoSize = { [weak self] s in self?.setVideoSize(s) }
        session.onFatal = { msg in
            DispatchQueue.main.async {
                Status.emit(["event": "error", "message": msg])
                let a = NSAlert()
                a.messageText = "DexCast couldn't view the tablet"
                a.informativeText = msg
                a.runModal()
                NSApp.terminate(nil)
            }
        }
        session.onPictureLost = { [weak self] notice in self?.view.showLost(notice) }
        view.onInput = { [weak self] m in self?.sendInput(m) }
        view.onKey = { [weak self] k in self?.sendKey(k) }
        view.localShortcuts = localShortcutKeys()
        session.onRemoteName = { [weak self] name in self?.deviceConnected(name) }
        session.onHealth = { [weak self] h in self?.receiveHealth(h) }
        session.onTransferAdd = { [weak self] i in self?.transfers.add(i); self?.transferWindow?.reload() }
        session.onTransferUpdate = { [weak self] id, f in self?.transfers.update(id, f); self?.transferWindow?.reload() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.keepOnScreen()
        }
        view.onFiles = { [weak self] urls in self?.session.sendFiles(urls) }
        session.onStats = { [weak self] l, text in self?.showStats(l, text) }
        session.onNotice = { [weak self] text in self?.statsLabel.stringValue = text }
        session.onClipboard = { [weak self] text in self?.receiveClipboard(text) }
        session.onPhoneEvent = { [weak self] e in self?.receivePhone(e) }
        session.onPhoneReset = { [weak self] on in self?.resetPhone(on) }
        session.onRecording = { [weak self] on, msg in self?.showRecording(on, msg) }
        // v8.5: View windows never write to the virtual camera any more; only the Webcam Mixer does
        // (one owner, so Zoom can't be switched to a single camera behind the mixer's back).
        buildAccessory()
        syncMenuState()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.pollClipboard() }
        session.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setVideoSize(_ s: CGSize) {
        guard UIGuard.check("setVideoSize") else { return }
        guard s.width > 0, s.height > 0 else { return }
        let rotated = (s.width >= s.height) != (view.videoSize.width >= view.videoSize.height)
        view.videoSize = s
        guard followRotation else {
            // Keep the window as the user left it; the picture letterboxes inside it and clicks still map.
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            view.needsLayout = true
            return
        }
        window.contentAspectRatio = s
        if rotated {
            // The tablet turned: reshape the window to the new orientation, keeping it on screen.
            let vis = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let k = min(vis.width * 0.9 / s.width, vis.height * 0.9 / s.height)
            let size = NSSize(width: (s.width * k).rounded(), height: (s.height * k).rounded())
            window.setContentSize(size)
            if !vis.contains(window.frame) { window.center() }
        }
        view.needsLayout = true
    }

    // MARK: v4

    private func buildAccessory() {
        light.wantsLayer = true
        light.layer?.cornerRadius = 6
        light.layer?.backgroundColor = NSColor.systemGray.cgColor
        light.translatesAutoresizingMaskIntoConstraints = false
        light.widthAnchor.constraint(equalToConstant: 12).isActive = true
        light.heightAnchor.constraint(equalToConstant: 12).isActive = true
        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .secondaryLabelColor
        statsLabel.lineBreakMode = .byTruncatingTail
        statsLabel.widthAnchor.constraint(equalToConstant: 230).isActive = true
        slider.numberOfTickMarks = 3
        slider.allowsTickMarkValuesOnly = true
        slider.doubleValue = session.preset.sliderValue
        slider.target = self
        slider.action = #selector(sliderMoved(_:))
        slider.controlSize = .small
        slider.widthAnchor.constraint(equalToConstant: 90).isActive = true
        slider.toolTip = "Left: sharper picture. Right: faster, lower delay."
        func small(_ t: String) -> NSTextField {
            let f = NSTextField(labelWithString: t); f.font = .systemFont(ofSize: 10); f.textColor = .secondaryLabelColor; return f
        }
        autoBox.target = self
        autoBox.action = #selector(autoToggled(_:))
        autoBox.controlSize = .small
        autoBox.state = session.autoQuality ? .on : .off
        autoBox.toolTip = "Auto: the tablet adjusts sharpness to your Wi-Fi (needs DexCast Tablet v5)."
        slider.isEnabled = !session.autoQuality
        recButton.bezelStyle = .rounded
        recButton.controlSize = .small
        recButton.target = self
        recButton.action = #selector(toggleRecording)
        recButton.toolTip = "Record the tablet's screen and sound to Movies/DexCast"
        modeButton.bezelStyle = .rounded; modeButton.controlSize = .small
        modeButton.target = self; modeButton.action = #selector(toggleControl)
        modeButton.toolTip = "Switch between controlling the device and only watching it (⌃⌘I works in both)"
        for (sym, label, sel) in [("chevron.backward", "Back", #selector(back)), ("circle", "Home", #selector(home)), ("square.on.square", "Recent apps", #selector(recents))] {
            let b = NSButton(image: NSImage(systemSymbolName: sym, accessibilityDescription: label) ?? NSImage(), target: self, action: sel)
            b.bezelStyle = .texturedRounded; b.controlSize = .small; b.toolTip = label
            b.setAccessibilityLabel(label)
            navButtons.append(b)
        }
        holdMute.bezelStyle = .rounded; holdMute.controlSize = .small
        holdMute.toolTip = "Hold to silence the tablet's sound on this Mac; release to hear it again. Recording still keeps the sound."
        holdMute.setAccessibilityLabel("Hold to mute tablet audio")
        holdMute.onHold = { [weak self] down in self?.applyMute(held: down) }
        updateModeUI()
        bellButton.image = NSImage(systemSymbolName: "bell", accessibilityDescription: "Phone notifications")
        bellButton.imagePosition = .imageLeading
        bellButton.bezelStyle = .texturedRounded; bellButton.controlSize = .small
        bellButton.target = self; bellButton.action = #selector(toggleNotifications(_:))
        bellButton.toolTip = "Notifications from the phone: read, reply or dismiss them here"
        bellButton.isHidden = true
        let stack = NSStackView(views: [light, statsLabel] + navButtons + [modeButton, holdMute, autoBox, small("Sharper"), slider, small("Faster"), recButton, bellButton])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        stack.frame = NSRect(x: 0, y: 0, width: 800, height: 28)
        let acc = NSTitlebarAccessoryViewController()
        acc.view = stack
        acc.layoutAttribute = .trailing
        window.addTitlebarAccessoryViewController(acc)
    }

    private func showStats(_ l: StatusLight, _ text: String) {
        guard UIGuard.check("showStats") else { return }
        let c: NSColor
        switch l {
        case .green: c = .systemGreen
        case .yellow: c = .systemYellow
        case .red: c = .systemRed
        case .off: c = .systemGray
        }
        light.layer?.backgroundColor = c.cgColor
        light.toolTip = "Connection: \(l.rawValue)\n" + healthLine()
        healthItem?.title = healthLine()
        statsLabel.stringValue = text
        updateModeUI()
    }

    @objc private func sliderMoved(_ s: NSSlider) {
        let p = QualityPreset.fromSlider(s.doubleValue)
        s.doubleValue = p.sliderValue
        applyQuality(p)
    }

    private func applyQuality(_ p: QualityPreset) {
        if session.autoQuality { session.autoQuality = false; UserDefaults.standard.set(false, forKey: "autoQuality")
            autoBox.state = .off; slider.isEnabled = true }
        session.setQuality(p)
        slider.doubleValue = p.sliderValue
        syncMenuState()
    }

    @objc private func pickQuality(_ item: NSMenuItem) {
        if let p = QualityPreset(rawValue: item.representedObject as? String ?? "") { applyQuality(p) }
    }

    private func applyMute(held: Bool) {
        let m = held || latchedMute
        session.audio.muted = m
        holdMute.title = m ? "Muted" : "Hold to Mute"
        muteItem?.state = latchedMute ? .on : .off
    }
    @objc private func toggleMute() { latchedMute.toggle(); applyMute(held: false) }

    @objc private func toggleAudio() { session.setAudio(!session.audioOn); DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.syncMenuState() } }

    @objc private func pickClipboard(_ item: NSMenuItem) {
        guard let name = deviceName, let p = ClipboardPolicy(rawValue: item.representedObject as? String ?? "") else { return }
        clipPolicies.set(p, for: name)
        Self.saveClipPolicies(clipPolicies)
        // Start from the current clipboard: turning sharing on never sends what was copied before.
        lastPasteboardCount = NSPasteboard.general.changeCount
        syncMenuState()
    }
    /// One-shot: send what is on the Mac clipboard now, whatever the sharing setting.
    @objc private func sendClipboardNow() {
        guard gate.controlling, session.connected, let t = NSPasteboard.general.string(forType: .string), !t.isEmpty else { NSSound.beep(); return }
        guard t.count <= 16_000 else { statsLabel.stringValue = "The clipboard is too long to send"; return }
        _ = echo.shouldSend(t)
        session.sendInput(.clipboard(t))
        statsLabel.stringValue = "Sent the Mac clipboard to \(deviceName ?? "the device")"
    }

    static func loadClipPolicies() -> ClipboardPolicies {
        let d = UserDefaults.standard
        var p = d.data(forKey: "clipboardPolicies").flatMap { try? JSONDecoder().decode(ClipboardPolicies.self, from: $0) } ?? ClipboardPolicies()
        // An older version kept one switch for every device. Only a value the user actually set is honoured,
        // and only for the next device this Mac views (the one they were using).
        if !d.bool(forKey: "clipboardPolicyMigrated"), let legacy = d.object(forKey: "syncClipboard") as? Bool {
            p.legacyDefault = legacy ? .both : .off
        }
        return p
    }
    static func saveClipPolicies(_ p: ClipboardPolicies) {
        if let data = try? JSONEncoder().encode(p) { UserDefaults.standard.set(data, forKey: "clipboardPolicies") }
    }
    private func deviceConnected(_ name: String) {
        guard UIGuard.check("deviceConnected") else { return }
        deviceName = name
        let d = UserDefaults.standard
        if !d.bool(forKey: "clipboardPolicyMigrated") {
            if let legacy = clipPolicies.legacyDefault, clipPolicies.byDevice[name] == nil { clipPolicies.set(legacy, for: name) }
            clipPolicies.legacyDefault = nil
            Self.saveClipPolicies(clipPolicies)
            d.set(true, forKey: "clipboardPolicyMigrated")
        }
        lastPasteboardCount = NSPasteboard.general.changeCount
        syncMenuState(); updateModeUI()
    }

    // MARK: Q37 control / view only

    private func sendInput(_ m: ControlMessage) { if let m = gate.filter(m) { session.sendInput(m) } }
    @objc func toggleControl() {
        let on = !gate.controlling
        for m in gate.setControlling(on) { session.sendInput(m) }   // release anything held first
        view.controlling = on
        updateModeUI(); syncMenuState()
        statsLabel.stringValue = on ? "Controlling \(deviceName ?? "the device")" : "View only — nothing you do here reaches the device"
        Status.emit(["event": "viewer-input", "controlling": on])
    }
    private func updateModeUI() {
        let on = gate.controlling
        modeButton.title = on ? "Controlling" : "View Only"
        modeButton.contentTintColor = on ? .controlAccentColor : .secondaryLabelColor
        modeButton.setAccessibilityValue(on ? "Controlling the device" : "View only")
        let live = session?.connected == true && on
        for b in navButtons {
            b.isEnabled = live
            b.toolTip = (b.accessibilityLabel() ?? "") + (live ? " on \(deviceName ?? "the device")" : on ? " (not connected)" : " (view only)")
        }
        controlItem?.title = on ? "Switch to View Only" : "Control This Device"
    }
    private func localShortcutKeys() -> Set<String> {
        var out: Set<String> = []
        func walk(_ m: NSMenu) {
            for i in m.items {
                if let sub = i.submenu { walk(sub); continue }
                guard !i.keyEquivalent.isEmpty, (i.target as AnyObject?) === self else { continue }
                // Navigation shortcuts (Back, Home, Recents) are meant for the device anyway.
                if let a = i.action, [#selector(back), #selector(home), #selector(recents)].contains(a) { continue }
                let f = i.keyEquivalentModifierMask
                let upper = i.keyEquivalent != i.keyEquivalent.lowercased()
                out.insert((f.contains(.control) ? "⌃" : "") + (f.contains(.option) ? "⌥" : "") + (f.contains(.shift) || upper ? "⇧" : "") +
                           (f.contains(.command) ? "⌘" : "") + i.keyEquivalent.lowercased())
            }
        }
        if let m = NSApp.mainMenu { walk(m) }
        return out
    }
    func windowDidResignKey(_ n: Notification) {
        // Nothing stays held on the device when the Mac's attention moves elsewhere.
        if gate.controlling { for m in gate.setControlling(false) { session.sendInput(m) }; _ = gate.setControlling(true) }
        view.updateRing()
    }
    func windowDidBecomeKey(_ n: Notification) { view.updateRing() }

    // MARK: Q17 device health

    private func healthLine() -> String {
        guard let h = health, let at = healthAt else { return "Device health: not reported (older DexCast on the device, or not yet received)" }
        return h.line(age: Date().timeIntervalSince(at))
    }
    private func receiveHealth(_ h: DeviceHealth) {
        guard UIGuard.check("receiveHealth") else { return }
        health = h; healthAt = Date()
        healthItem?.title = healthLine()
        // Say a warning once when it appears, not on every report.
        if let w = h.warning, w != lastHealthWarning { statsLabel.stringValue = w }
        lastHealthWarning = h.warning
    }

    // MARK: Q38 size and orientation

    @objc private func fitWindow() {
        let vis = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? .zero
        let f = ViewerSizing.fitSize(video: (Double(view.videoSize.width), Double(view.videoSize.height)), visible: (Double(vis.width), Double(vis.height)))
        window.setContentSize(NSSize(width: f.w, height: f.h)); window.center()
    }
    @objc private func actualSize() {
        let scr = window.screen ?? NSScreen.main
        let vis = scr?.visibleFrame ?? .zero
        let n = ViewerSizing.nativeSize(video: (Double(view.videoSize.width), Double(view.videoSize.height)), scale: Double(scr?.backingScaleFactor ?? 2),
                                        visible: (Double(vis.width), Double(vis.height - 28)))
        window.setContentSize(NSSize(width: n.w, height: n.h))
        if !vis.contains(window.frame) { window.center() }
        statsLabel.stringValue = n.exact ? "Actual size: one device pixel per screen pixel" : "Actual size doesn't fit this screen — shown as large as it fits"
    }
    @objc private func toggleFollowRotation() {
        followRotation.toggle()
        UserDefaults.standard.set(followRotation, forKey: "viewerFollowRotation")
        if followRotation { window.contentAspectRatio = view.videoSize; fitWindow() }
        syncMenuState()
    }
    /// After a display is removed, bring the window back onto one that exists.
    private func keepOnScreen() {
        guard let w = window else { return }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(w.frame) }) || w.screen == nil {
            fitWindow()
        }
    }

    // MARK: Q40 transfers

    @objc private func showTransfers() {
        if transferWindow == nil {
            transferWindow = TransferWindow(items: { [weak self] in self?.transfers.items ?? [] },
                cancel: { [weak self] id in if self?.transfers.item(id)?.state.isFinished == false { self?.session.cancelTransfer(id) } },
                retry: { [weak self] id in if let u = self?.transfers.retrySource(id) { self?.session.sendFiles([u]) } },
                clear: { [weak self] in self?.transfers.clearFinished(); self?.transferWindow?.reload() })
        }
        transferWindow?.show()
    }

    @objc private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Send to Tablet"
        panel.beginSheetModal(for: window) { [weak self] r in
            if r == .OK { self?.session.sendFiles(panel.urls) }
        }
    }

    @objc private func addMarker() { placeMarker(nil) }
    @objc private func addNamedMarker() {
        guard session.isRecording else { statsLabel.stringValue = "Markers are added while recording"; NSSound.beep(); return }
        let a = NSAlert(); a.messageText = "Name this marker"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); f.placeholderString = "Optional"
        a.accessoryView = f; a.addButton(withTitle: "Add Marker"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: window) { [weak self] r in if r == .alertFirstButtonReturn { self?.placeMarker(f.stringValue) } }
    }
    private func placeMarker(_ name: String?) {
        guard let m = session.addMarker(name) else {
            statsLabel.stringValue = session.isRecording ? "Recording hasn't started yet — try again in a moment" : "Markers are added while recording"
            NSSound.beep(); return
        }
        statsLabel.stringValue = "\(m.label) at \(RecordingManifest.timecode(m.seconds))"
        Status.emit(["event": "marker", "ok": true, "number": m.number, "seconds": m.seconds])
    }
    @objc private func showRecordings() {
        RecordingBrowser.shared.show(active: { [weak self] in Set([self?.session.recordingPath].compactMap { $0 }) })
    }

    @objc private func revealMovies() {
        try? FileManager.default.createDirectory(at: ClipRecorder.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(ClipRecorder.folder)
    }

    @objc private func revealDownloads() {
        let dir = ViewerSession.downloadsFolder
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func syncMenuState() {
        audioItem?.state = session.audioOn ? .on : .off
        for i in clipItems {
            if let r = i.representedObject as? String { i.state = clipPolicy.rawValue == r ? .on : .off; i.isEnabled = deviceName != nil }
        }
        followItem?.state = followRotation ? .on : .off
        controlItem?.state = .off
        for i in qualityItems { i.state = !session.autoQuality && (i.representedObject as? String) == session.preset.rawValue ? .on : .off }
        autoItem?.state = session.autoQuality ? .on : .off
    }

    /// ⌘V: send the Mac clipboard first so the tablet pastes what you expect.
    private func sendKey(_ k: String) {
        guard gate.controlling else { return }
        // ⌘V is a deliberate paste: it sends the Mac clipboard once, whatever the sharing setting.
        if k == "paste", let t = NSPasteboard.general.string(forType: .string), !t.isEmpty {
            _ = echo.shouldSend(t)
            session.sendInput(.clipboard(String(t.prefix(16_000))))
        }
        sendInput(.key(k))
    }

    private func pollClipboard() {
        guard clipPolicy.sends, session.connected else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardCount else { return }
        lastPasteboardCount = pb.changeCount
        if let t = pb.string(forType: .string), !t.isEmpty, t.count <= 16_000, echo.shouldSend(t) { session.sendInput(.clipboard(t)) }
    }

    private func receiveClipboard(_ text: String) {
        guard UIGuard.check("receiveClipboard") else { return }
        guard clipPolicy.receives, echo.shouldApply(text) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardCount = pb.changeCount   // don't echo it back
        statsLabel.stringValue = "Copied from the tablet"
    }

    /// The phone pressed "Send clipboard": a deliberate send, so it applies whatever the sharing setting.
    private func receivePushedClipboard(_ text: String) {
        guard UIGuard.check("receivePushedClipboard") else { return }
        _ = echo.shouldApply(text)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardCount = pb.changeCount   // don't echo it back
        statsLabel.stringValue = "Copied from \(deviceName ?? "the device")"
    }

    // MARK: phone notifications

    private func receivePhone(_ e: PhoneEvent) {
        guard UIGuard.check("receivePhone") else { return }
        if case .clipboardPush(let text) = e { receivePushedClipboard(text); return }
        guard phoneInbox.apply(e) else { return }
        if case .post(let n) = e, !(bellPopover?.isShown ?? false) {
            statsLabel.stringValue = "\(n.app): \(n.headline)"
        }
        updateBell()
    }

    private func resetPhone(_ on: Bool) {
        guard UIGuard.check("resetPhone") else { return }
        phoneFeature = on
        phoneInbox.clear()
        updateBell()
    }

    private func updateBell() {
        let n = phoneInbox.count
        bellButton.title = n > 0 ? "\(n)" : ""
        bellButton.isHidden = !phoneFeature && n == 0
        bellButton.contentTintColor = n > 0 ? .controlAccentColor : nil
        bellButton.setAccessibilityLabel(n == 1 ? "1 phone notification" : "\(n) phone notifications")
        if let p = bellPopover, p.isShown { p.contentViewController = notificationsController() }
    }

    @objc private func toggleNotifications(_ sender: NSButton) {
        if let p = bellPopover, p.isShown { p.performClose(nil); return }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = notificationsController()
        bellPopover = p
        p.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private func notificationsController() -> NSViewController {
        let width: CGFloat = 360
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 12
        list.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        list.translatesAutoresizingMaskIntoConstraints = false
        let who = deviceName ?? "the phone"
        let header = NSTextField(labelWithString: phoneInbox.isEmpty ? "No notifications from \(who)" : "Notifications from \(who)")
        header.font = .boldSystemFont(ofSize: 13)
        list.addArrangedSubview(header)
        if phoneInbox.isEmpty {
            let hint = NSTextField(wrappingLabelWithString: "New ones appear here while \(who) shares its screen. Turn this on in DexCast on the phone: Phone and tablet → Phone notifications.")
            hint.font = .systemFont(ofSize: 12); hint.textColor = .secondaryLabelColor
            hint.preferredMaxLayoutWidth = width - 24
            list.addArrangedSubview(hint)
        }
        for n in phoneInbox.items { list.addArrangedSubview(phoneRow(n, width: width - 24)) }
        let doc = PhoneListView()
        doc.addSubview(list)
        NSLayoutConstraint.activate([
            list.topAnchor.constraint(equalTo: doc.topAnchor),
            list.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
            list.widthAnchor.constraint(equalToConstant: width),
        ])
        let height = ceil(list.fittingSize.height)
        doc.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(height, 460)))
        scroll.hasVerticalScroller = height > 460
        scroll.drawsBackground = false
        scroll.documentView = doc
        let vc = NSViewController()
        vc.view = scroll
        vc.preferredContentSize = scroll.frame.size
        return vc
    }

    private func phoneRow(_ n: PhoneNotification, width: CGFloat) -> NSView {
        let textWidth = width - 40
        let title = NSTextField(labelWithString: n.headline)
        title.font = .boldSystemFont(ofSize: 13)
        title.lineBreakMode = .byTruncatingTail
        title.widthAnchor.constraint(lessThanOrEqualToConstant: textWidth).isActive = true
        var meta = n.app
        if n.whenMs > 0 {
            let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none
            meta += " · " + f.string(from: Date(timeIntervalSince1970: Double(n.whenMs) / 1000))
        }
        let metaLabel = NSTextField(labelWithString: meta)
        metaLabel.font = .systemFont(ofSize: 11)
        metaLabel.textColor = .secondaryLabelColor
        var parts: [NSView] = [title, metaLabel]
        if !n.text.isEmpty {
            let body = NSTextField(wrappingLabelWithString: n.text)
            body.font = .systemFont(ofSize: 12)
            body.preferredMaxLayoutWidth = textWidth
            body.maximumNumberOfLines = 6
            parts.append(body)
        }
        var buttons: [NSView] = []
        if n.canReply { buttons.append(phoneButton("Reply…", key: n.key, action: #selector(replyToPhone(_:)))) }
        buttons.append(phoneButton("Dismiss", key: n.key, action: #selector(dismissOnPhone(_:))))
        let actions = NSStackView(views: buttons)
        actions.orientation = .horizontal
        actions.spacing = 6
        parts.append(actions)
        let text = NSStackView(views: parts)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        var rowViews: [NSView] = []
        if let s = n.icon, let d = Data(base64Encoded: s), let img = NSImage(data: d) {
            let iv = NSImageView(image: img)
            iv.imageScaling = .scaleProportionallyUpOrDown
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.widthAnchor.constraint(equalToConstant: 28).isActive = true
            iv.heightAnchor.constraint(equalToConstant: 28).isActive = true
            rowViews.append(iv)
        } else {
            let spacer = NSView()
            spacer.translatesAutoresizingMaskIntoConstraints = false
            spacer.widthAnchor.constraint(equalToConstant: 28).isActive = true
            spacer.heightAnchor.constraint(equalToConstant: 1).isActive = true
            rowViews.append(spacer)
        }
        rowViews.append(text)
        let row = NSStackView(views: rowViews)
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 8
        return row
    }

    private func phoneButton(_ title: String, key: String, action: Selector) -> NSButton {
        let b = PhoneNoteButton(title: title, target: self, action: action)
        b.noteKey = key
        b.bezelStyle = .rounded
        b.controlSize = .small
        return b
    }

    @objc private func dismissOnPhone(_ sender: NSButton) {
        guard let key = (sender as? PhoneNoteButton)?.noteKey else { return }
        session.sendPhoneAnswer(PhoneAnswer.dismiss(key: key))
        phoneInbox.remove(key)
        updateBell()
    }

    @objc private func replyToPhone(_ sender: NSButton) {
        guard let key = (sender as? PhoneNoteButton)?.noteKey, let n = phoneInbox.item(key) else { return }
        bellPopover?.performClose(nil)
        let a = NSAlert()
        a.messageText = "Reply to \(n.headline)"
        a.informativeText = n.text.isEmpty ? "Sent from \(deviceName ?? "the phone") with \(n.app)." : n.text
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Your reply"
        a.accessoryView = field
        a.addButton(withTitle: "Send")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn else { return }
            guard let msg = PhoneAnswer.reply(key: key, text: field.stringValue) else { NSSound.beep(); return }
            self.session.sendPhoneAnswer(msg)
            self.statsLabel.stringValue = "Replied to \(n.headline)"
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { session?.stop() }

    // Q42: these go through the same gate, so View Only also disables them.
    @objc func back() { sendInput(.key("back")) }
    @objc func home() { sendInput(.key("home")) }
    @objc func recents() { sendInput(.key("recents")) }

    private func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem(); main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit DexCast Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        let tabletItem = NSMenuItem(); main.addItem(tabletItem)
        let t = NSMenu(title: "Tablet")
        for (title, sel, key) in [("Back", #selector(back), "["), ("Home", #selector(home), "H"), ("Recent apps", #selector(recents), "R")] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.keyEquivalentModifierMask = key == "[" ? [.command] : [.command, .shift]
            item.target = self
            t.addItem(item)
        }
        t.addItem(.separator())
        let send = NSMenuItem(title: "Send File to Tablet…", action: #selector(chooseFiles), keyEquivalent: "o")
        send.target = self; t.addItem(send)
        let reveal = NSMenuItem(title: "Show Received Files", action: #selector(revealDownloads), keyEquivalent: "")
        reveal.target = self; t.addItem(reveal)
        t.addItem(.separator())
        for p in QualityPreset.allCases {
            let i = NSMenuItem(title: "Quality: \(p.label)", action: #selector(pickQuality(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = p.rawValue
            qualityItems.append(i); t.addItem(i)
        }
        let au = NSMenuItem(title: "Quality: Auto", action: #selector(toggleAutoMenu), keyEquivalent: "")
        au.target = self; autoItem = au; t.addItem(au)
        t.addItem(.separator())
        let rec = NSMenuItem(title: "Start Recording", action: #selector(toggleRecording), keyEquivalent: "r")
        rec.keyEquivalentModifierMask = [.command, .option]
        rec.target = self; recItem = rec; t.addItem(rec)
        let mk = NSMenuItem(title: "Add Marker", action: #selector(addMarker), keyEquivalent: "m")
        mk.keyEquivalentModifierMask = [.command, .option]; mk.target = self; t.addItem(mk)
        let mkn = NSMenuItem(title: "Add Named Marker…", action: #selector(addNamedMarker), keyEquivalent: "m")
        mkn.keyEquivalentModifierMask = [.command, .option, .shift]; mkn.target = self; t.addItem(mkn)
        let browse = NSMenuItem(title: "Recordings…", action: #selector(showRecordings), keyEquivalent: "")
        browse.target = self; t.addItem(browse)
        let movies = NSMenuItem(title: "Show Recordings Folder", action: #selector(revealMovies), keyEquivalent: "")
        movies.target = self; t.addItem(movies)
        t.addItem(.separator())
        let a = NSMenuItem(title: "Play Tablet Audio", action: #selector(toggleAudio), keyEquivalent: "")
        a.target = self; audioItem = a; t.addItem(a)
        let mu = NSMenuItem(title: "Mute Tablet Audio on This Mac", action: #selector(toggleMute), keyEquivalent: "u")
        mu.keyEquivalentModifierMask = [.command, .option]; mu.target = self; muteItem = mu; t.addItem(mu)
        let clipRoot = NSMenuItem(title: "Share Clipboard", action: nil, keyEquivalent: "")
        let cm = NSMenu(title: "Share Clipboard")
        for p in ClipboardPolicy.allCases {
            let i = NSMenuItem(title: p.label, action: #selector(pickClipboard(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = p.rawValue; clipItems.append(i); cm.addItem(i)
        }
        cm.addItem(.separator())
        let now = NSMenuItem(title: "Send Mac Clipboard Now", action: #selector(sendClipboardNow), keyEquivalent: "v")
        now.keyEquivalentModifierMask = [.command, .option]; now.target = self; cm.addItem(now)
        let pull = NSMenuItem(title: "Get Device Clipboard Now (not supported by this device)", action: nil, keyEquivalent: "")
        pull.isEnabled = false; cm.addItem(pull)
        let note = NSMenuItem(title: "Each device starts with sharing Off.", action: nil, keyEquivalent: ""); note.isEnabled = false; cm.addItem(note)
        clipRoot.submenu = cm; t.addItem(clipRoot)
        t.addItem(.separator())
        let tr = NSMenuItem(title: "Transfers…", action: #selector(showTransfers), keyEquivalent: "t")
        tr.keyEquivalentModifierMask = [.command, .option]; tr.target = self; t.addItem(tr)
        tabletItem.submenu = t

        let viewItem = NSMenuItem(); main.addItem(viewItem)
        let v = NSMenu(title: "View")
        let ctl = NSMenuItem(title: "Switch to View Only", action: #selector(toggleControl), keyEquivalent: "i")
        ctl.keyEquivalentModifierMask = [.command, .control]; ctl.target = self; controlItem = ctl; v.addItem(ctl)
        v.addItem(.separator())
        let fit = NSMenuItem(title: "Fit to Screen", action: #selector(fitWindow), keyEquivalent: "0")
        fit.target = self; v.addItem(fit)
        let one = NSMenuItem(title: "Actual Size", action: #selector(actualSize), keyEquivalent: "1")
        one.target = self; v.addItem(one)
        let fr = NSMenuItem(title: "Follow Device Rotation", action: #selector(toggleFollowRotation), keyEquivalent: "")
        fr.target = self; followItem = fr; v.addItem(fr)
        v.addItem(.separator())
        let hi = NSMenuItem(title: "Device health: not reported yet", action: nil, keyEquivalent: "")
        hi.isEnabled = false; healthItem = hi; v.addItem(hi)
        viewItem.submenu = v
        NSApp.mainMenu = main
    }
}

/// Q40: list of file transfers with progress, Cancel, Retry, Reveal and Open.
final class TransferWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private let window: NSWindow
    private let table = NSTableView()
    private let itemsFn: () -> [TransferQueue.Item]
    private let cancel: (String) -> Void, retry: (String) -> Void, clear: () -> Void
    private var rows: [TransferQueue.Item] = []
    private let cancelB = NSButton(title: "Cancel", target: nil, action: nil)
    private let retryB = NSButton(title: "Retry", target: nil, action: nil)
    private let revealB = NSButton(title: "Show in Finder", target: nil, action: nil)
    private let openB = NSButton(title: "Open", target: nil, action: nil)

    init(items: @escaping () -> [TransferQueue.Item], cancel: @escaping (String) -> Void, retry: @escaping (String) -> Void, clear: @escaping () -> Void) {
        itemsFn = items; self.cancel = cancel; self.retry = retry; self.clear = clear
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 320), styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        super.init()
        window.title = "Transfers"; window.isReleasedWhenClosed = false
        for (id, title, w) in [("name", "File", 230.0), ("dir", "To / From", 110.0), ("progress", "Progress", 110.0), ("state", "Status", 150.0)] {
            let c = NSTableColumn(identifier: .init(id)); c.title = title; c.width = w; table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        let sc = NSScrollView(); sc.documentView = table; sc.hasVerticalScroller = true
        for (b, sel) in [(cancelB, #selector(doCancel)), (retryB, #selector(doRetry)), (revealB, #selector(doReveal)), (openB, #selector(doOpen))] { b.target = self; b.action = sel }
        let clearB = NSButton(title: "Clear Finished", target: self, action: #selector(doClear))
        let bar = NSStackView(views: [cancelB, retryB, revealB, openB, clearB])
        let col = NSStackView(views: [sc, bar]); col.orientation = .vertical; col.alignment = .leading
        col.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        sc.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -20).isActive = true
        window.contentView = col
        window.center()
    }
    func show() { window.makeKeyAndOrderFront(nil); reload() }
    func reload() {
        guard window.isVisible else { return }   // the list is cheap to rebuild when shown
        let sel = selected?.id
        rows = itemsFn().reversed()
        table.reloadData()
        if let sel = sel, let k = rows.firstIndex(where: { $0.id == sel }) { table.selectRowIndexes([k], byExtendingSelection: false) }
        updateButtons()
    }
    private var selected: TransferQueue.Item? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }
    private func localFile(_ i: TransferQueue.Item) -> URL? {
        let u = i.direction == .fromDevice ? i.destination : i.source
        guard let f = u, FileManager.default.fileExists(atPath: f.path), i.direction == .toDevice || i.state == .done else { return nil }
        return f
    }
    private func updateButtons() {
        let i = selected
        cancelB.isEnabled = i.map { !$0.state.isFinished } ?? false
        retryB.isEnabled = i.map { $0.direction == .toDevice && ($0.state == .canceled || { if case .failed = $0.state { return true }; return false }($0)) } ?? false
        revealB.isEnabled = i.flatMap(localFile) != nil
        openB.isEnabled = i.flatMap(localFile) != nil
    }
    func tableViewSelectionDidChange(_ n: Notification) { updateButtons() }
    @objc private func doCancel() { if let i = selected { cancel(i.id) } }
    @objc private func doRetry() { if let i = selected { retry(i.id) } }
    @objc private func doReveal() { if let i = selected, let f = localFile(i) { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
    @objc private func doOpen() { if let i = selected, let f = localFile(i) { NSWorkspace.shared.open(f) } }
    @objc private func doClear() { clear() }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let i = rows[row]
        switch col?.identifier.rawValue {
        case "progress":
            let p = NSProgressIndicator(); p.isIndeterminate = false; p.minValue = 0; p.maxValue = 1; p.doubleValue = i.progress
            p.style = .bar; p.controlSize = .small
            p.setAccessibilityValue("\(Int(i.progress * 100)) percent")
            return p
        default:
            let text: String
            switch col?.identifier.rawValue {
            case "name": text = i.name
            case "dir": text = i.direction == .toDevice ? "To device" : "From device"
            default:
                let size = ByteCountFormatter.string(fromByteCount: i.size, countStyle: .file)
                text = i.state.label + (i.state == .sending ? " · \(size)" : "")
            }
            let t = NSTextField(labelWithString: text); t.lineBreakMode = .byTruncatingMiddle; t.font = .systemFont(ofSize: 12)
            if case .failed = i.state { t.textColor = .systemRed }
            return t
        }
    }
}

enum ViewerMain {
    static var delegate: ViewerAppDelegate?

    static func run(_ args: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let opts = ViewerOptions.parse(args)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let d = ViewerAppDelegate(opts: opts)
        delegate = d
        app.delegate = d
        Status.emit(["event": "viewer-starting", "host": opts.host ?? "bonjour"])
        app.run()
    }
}
#endif
