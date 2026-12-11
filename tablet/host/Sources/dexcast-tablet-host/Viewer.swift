#if os(macOS)
import Foundation
import AppKit
import AVFoundation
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
    /// v8.2: the sharing device's display name from its welcome (main thread).
    var onCameraState: ((CameraSettings) -> Void)?
    var onCameraCapabilities: ((CameraCapabilities?) -> Void)?
    var onRemoteName: ((String) -> Void)?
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
    private var tabletName = "tablet"
    /// v8.3: the Bonjour name of the device this session is for (its pairing record's key).
    private var deviceKey: String?
    private var lastKnownIP: String?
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
        self.lastKnownIP = nil
        switch ViewerHostInput.parse(opts.host ?? "", ownAddresses: Self.localAddresses()) {
        case .host(let h, let p):
            hostTarget = (h, p ?? opts.port); lastKnownIP = h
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
    private var triedBonjour = false
    private var gotReady = false
    private var reconnect = ReconnectPolicy()

    private func begin() {
        guard !stopped else { return }
        generation += 1
        gotReady = false
        if !triedBonjour, let t = hostTarget {
            connect(to: .hostPort(host: NWEndpoint.Host(t.host), port: NWEndpoint.Port(rawValue: t.port)!))
            // A stale or wrong address must not leave the Mac on "Connecting" forever: after 6 s look for the
            // tablet with Bonjour instead (it follows the tablet if its address changed).
            let gen = generation
            queue.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self = self, gen == self.generation, !self.gotReady, !self.stopped else { return }
                Status.emit(["event": "viewer-fallback", "host": t.host, "reason": "no answer from \(t.host):\(t.port) in 6 s; searching with Bonjour"])
                self.triedBonjour = true
                self.control?.cancel(); self.control = nil
                self.begin()
            }
        } else {
            browse()
        }
    }

    private func browse() {
        title("looking for the tablet on this Wi-Fi…")
        Status.emit(["event": "viewer-browsing"])
        let b = NWBrowser(for: .bonjour(type: ShareDefaults.serviceType, domain: nil), using: .tcp)
        browser = b
        let gen = generation
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self, gen == self.generation, self.control == nil else { return }
            let want = self.opts.bonjourName
            let chosen: NWBrowser.Result? = {
                if !want.isEmpty {
                    // v8.3: only the device asked for. Never fall back to another DexCast device (that is how the
                    // phone got the tablet's pairing on 0.8.x); keep browsing until this one appears.
                    return results.first(where: {
                        if case .service(let name, _, _, _) = $0.endpoint {
                            return DeviceKey.model(fromBonjour: name).caseInsensitiveCompare(DeviceKey.model(fromBonjour: want)) == .orderedSame
                        }
                        return false
                    })
                }
                return results.count == 1 ? results.first : nil   // first pairing with no name: only if unambiguous
            }()
            guard let r = chosen else { return }
            self.browser?.cancel(); self.browser = nil
            if case .service(let name, _, _, _) = r.endpoint {
                self.tabletName = name
                self.deviceKey = name
                Status.emit(["event": "viewer-resolved", "bonjour": name])
            }
            self.connect(to: r.endpoint)
        }
        b.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self, gen == self.generation, self.control == nil else { return }
            self.browser?.cancel(); self.browser = nil
            switch ViewerPolicy.afterBrowseTimeout(lastKnownIP: self.lastKnownIP) {
            case .fallback(let ip):
                Status.emit(["event": "viewer-fallback", "host": ip, "reason": "bonjour-timeout"])
                self.title("Bonjour timed out — trying last address \(ip)")
                self.connect(to: .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: self.opts.port)!))
            default:
                self.title("no tablet found — start sharing on the tablet")
                Status.emit(["event": "error", "message": "No sharing tablet found on this Wi-Fi. On the tablet open DexCast → \"Share this screen to my Mac\" → Start. Or type the tablet's IP address (shown on the tablet)."])
                // Keep looking: the tablet may start sharing a moment later.
                self.scheduleRetry()
            }
        }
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
            guard let self = self, gen == self.generation else { return }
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
        gotReady = true
        guard let host = remoteHost(c) else { lost("couldn't resolve the tablet's address"); return }
        let hs = describeHost(host)
        if case .name = host {} else if !LANGuard.isLocal(hs) {
            onFatal?("\(hs) isn't on your local network. DexCast only connects on the LAN.")
            stop(); return
        }
        // Remember a usable IPv4 so a later Bonjour miss can fall back to it.
        if case .ipv4 = host {
            lastKnownIP = hs
            Status.emit(["event": "viewer-resolved", "host": hs])
        }
        lastControlRx = Date()
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 2560, height: 1600)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        send(.hello(.init(proto: Proto14.helloProto,
                          pairCode: opts.pairCode.isEmpty ? nil : opts.pairCode,
                          deviceToken: opts.pairCode.isEmpty && !opts.trust.isEmpty ? opts.trust : nil,
                          name: opts.viewerLabel ?? (Host.current().localizedName ?? "Mac"),
                          maxWidth: Int(screen.width * scale), maxHeight: Int(screen.height * scale),
                          maxFps: 120, transport: .udp,
                          audio: audioOn, quality: preset.rawValue, features: Proto14.features + (opts.cameraControls ? ["camera-control"] : []))))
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
                        if let m = try? ControlMessage.parse(body) { self.handle(m, host: self.remoteHost(c)) }
                    }
                } catch { self.lost("bad data from tablet"); return }
            }
            if done || err != nil { self.lost("tablet closed the connection"); return }
            self.receiveControl(c)
        }
    }

    private func handle(_ m: ControlMessage, host: NWEndpoint.Host?) {
        switch m {
        case .welcome(let w):
            guard let t = UInt64(w.session), let host = host else { lost("bad welcome"); return }
            token = t
            decoder.codec = w.codec == "h264" ? .h264 : .hevc
            if let d = w.displays.first {
                tabletName = d.name
                let size = CGSize(width: d.width, height: d.height)
                let name = d.name
                DispatchQueue.main.async { self.onVideoSize?(size); self.onRemoteName?(name) }
            }
            // v8.3: whose pairing is this? The device's own name decides, not the address we dialed.
            if !opts.bonjourName.isEmpty, !DeviceKey.sameDevice(bonjour: opts.bonjourName, screenName: tabletName) {
                noRetry = true
                Status.emit(["event": "viewer-wrong-device", "wanted": opts.bonjourName, "found": tabletName])
                onFatal?("Found \(tabletName) at that address, not \(DeviceKey.model(fromBonjour: opts.bonjourName)). Press View again; DexCast will look it up by name.")
                stop(); return
            }
            let key: String = {
                if let k = deviceKey, DeviceKey.sameDevice(bonjour: k, screenName: tabletName) { return k }
                if !opts.bonjourName.isEmpty { return opts.bonjourName }
                return DeviceKey.bonjour(forScreenName: tabletName)
            }()
            deviceKey = key
            let store = DeviceTrustStore()
            if let t = w.trust, DeviceToken.isWellFormed(t) {
                store.remember(bonjour: key, token: t, host: lastKnownIP, name: tabletName)
                Status.emit(["event": "viewer-trusted", "name": tabletName, "bonjour": key, "host": lastKnownIP ?? ""])
            } else if !opts.trust.isEmpty {
                store.remember(bonjour: key, token: opts.trust, host: lastKnownIP, name: tabletName)
            }
            tabletFeatures = w.features ?? []
            // v5: auto-tune runs on the tablet (it knows its encoder); old tablets keep the fixed preset.
            if autoQuality && tabletFeatures.contains("autotune") { send(.autoQuality(fallback: preset)) }
            Status.emit(["event": "viewer-connected", "name": tabletName, "codec": w.codec])
            startVideo(host: host, port: UInt16(w.udpPort))
            startTimers()
            connected = true
            title("connected")
        case .reject(let reason) where reason.hasPrefix(ShareReplaced.prefix):
            // v8.3: another viewer (the Webcam Mixer, another window) took this device. Don't take it back.
            noRetry = true
            let by = ShareReplaced.viewer(from: reason)
            Status.emit(["event": "viewer-replaced", "by": by])
            onFatal?("\(tabletName) is now showing on \(by). This window stopped so they don't take turns.")
            stop()
        case .reject(let reason):
            noRetry = true
            let pairAgain = reason.caseInsensitiveCompare("unknown device") == .orderedSame
            if pairAgain, !opts.bonjourName.isEmpty, !opts.trust.isEmpty {
                DeviceTrustStore().markPairingRequired(opts.bonjourName, rejectedToken: opts.trust)
            }
            Status.emit(["event": "pairing-rejected", "reason": reason])
            let message = pairAgain ? "Pair this device again. Open DexCast on it and enter the new 6-digit code." :
                "The device refused the connection: \(reason). Check the 6-digit code shown on it."
            onFatal?(message)
            stop()
        case .pong(let t, _):
            rttMs = Double(HostClock.nowUs() - t) / 1000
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
            do { let b = try e.rx.chunk(offset: offset, data: data); e.fh.write(b) }
            catch { failIncoming(id, "\(error)") }
        case .fileEnd(let id):
            guard let e = incoming.removeValue(forKey: id) else { return }
            do {
                try e.rx.finish()
                try e.fh.close()
                try FileManager.default.moveItem(at: e.part, to: e.final)
                send(.fileResult(id: id, ok: true, reason: nil))
                notice("Saved \(e.final.lastPathComponent) to Downloads/DexCast")
                Status.emit(["event": "file-received", "name": e.final.lastPathComponent])
            } catch {
                try? e.fh.close(); try? FileManager.default.removeItem(at: e.part)
                send(.fileResult(id: id, ok: false, reason: "\(error)"))
                notice("Couldn't receive \(e.final.lastPathComponent): \(error)")
            }
        case .fileResult(_, let ok, let reason):
            notice(ok ? "The tablet saved the file in Downloads/DexCast" : "The tablet refused the file: \(reason ?? "error")")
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
    }

    /// Mac -> tablet: chunked over the control connection, SHA-256 checked by the tablet.
    func sendFiles(_ urls: [URL]) {
        fileQueue.async {
            for url in urls { self.sendFile(url) }
        }
    }

    private func sendFile(_ url: URL) {
        let name = url.lastPathComponent
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value else { notice("\(name) isn't a regular file"); return }
        guard size <= FileTransfer.maxBytes else { notice("\(name) is over 2 GB"); return }
        guard let c = queue.sync(execute: { connected ? control : nil }) else { notice("Not connected to the tablet"); return }
        guard let reader = try? FileHandle(forReadingFrom: url) else { notice("Can't read \(name)"); return }
        defer { try? reader.close() }
        var hasher = CryptoKit.SHA256()
        while true {
            let d = reader.readData(ofLength: 1 << 20)
            if d.isEmpty { break }
            hasher.update(data: d)
        }
        let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let id = UUID().uuidString.lowercased()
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
            if queue.sync(execute: { control }) !== c { notice("Lost the tablet while sending \(name)"); return }
            _ = push(.fileChunk(id: id, offset: off, data: d))
            off += Int64(d.count)
        }
        _ = push(.fileEnd(id: id))
    }

    private func notice(_ s: String) {
        Status.emit(["event": "notice", "message": s])
        DispatchQueue.main.async { self.onNotice?(s) }
    }

    // MARK: v4 settings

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
            let r = ClipRecorder(url: ClipRecorder.newURL(source: "Tablet"), withAudio: true)
            self.recorder = r
            self.decoder.recordTap = { data, fd, key, pts in r.appendVideo(lengthPrefixed: data, format: fd, keyframe: key, ptsUs: pts) }
            self.askKeyframe()
            Status.emit(["event": "recording", "on": true, "path": r.url.path])
            DispatchQueue.main.async { self.onRecording?(true, "Recording to Movies/DexCast…") }
        }
    }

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
                    if self.audioOn { self.audio.play(p) }
                    self.recorder?.appendAudio(pcm16: p.payload, channels: Int(p.channels), rate: Int(p.sampleRate), captureUs: Int64(p.captureUs))
                }
            } else if let d = data, !d.isEmpty {
                self.bytesThisSecond += d.count
                for ev in self.reassembler.push(d) {
                    switch ev {
                    case .frame(let f):
                        self.reconnect.reset()
                        self.framesThisSecond += 1
                        self.lossMeter.delivered()
                        self.decoder.decode(f.data, ptsUs: Int64(f.captureUs))
                    case .needKeyframe:
                        self.askKeyframe()
                    }
                }
            }
            if err == nil { self.receiveVideo(v) }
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
            let mbps = Double(self.bytesThisSecond) * 8 / 1_000_000
            let rtt = self.rttMs.map { String(format: " · RTT %.0f ms", $0) } ?? ""
            self.title("\(self.framesThisSecond) fps · " + String(format: "%.1f", mbps) + " Mbps" + rtt)
            // v4 status light: latency is half the control round trip (the two clocks aren't synced).
            let loss = self.lossMeter.take(totalLost: self.reassembler.framesLost)
            let lat = self.rttMs.map { $0 / 2 }
            let fps = Double(self.framesThisSecond)
            let light = StatusLight.grade(fps: fps, latencyMs: lat, lossPct: loss)
            let summary = StatusLight.summary(fps: fps, latencyMs: lat, lossPct: loss)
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
        for (_, e) in incoming { try? e.fh.close(); try? FileManager.default.removeItem(at: e.part) }
        incoming = [:]
        DispatchQueue.main.async {
            self.onCameraCapabilities?(nil)
            self.onStats?(.off, "not connected")
        }
    }

    private func failedToConnect(_ e: NWError) {
        let bonjour: Bool
        if case .service = control?.endpoint { bonjour = true } else { bonjour = false }
        switch ViewerPolicy.afterDisconnect(pairingRejected: noRetry, bonjourEndpoint: bonjour, lastKnownIP: lastKnownIP) {
        case .fallback(let ip):
            Status.emit(["event": "viewer-fallback", "host": ip, "reason": "\(e)"])
            control?.cancel(); control = nil
            title("couldn't resolve the name — trying \(ip)")
            connect(to: .hostPort(host: NWEndpoint.Host(ip), port: NWEndpoint.Port(rawValue: opts.port)!))
        default:
            lost("connection failed: \(e)")
        }
    }

    private func lost(_ why: String) {
        guard !stopped else { return }
        Status.emit(["event": "viewer-disconnected", "reason": why])
        teardown()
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
        let delay = opts.cameraControls ? reconnect.nextDelay() : 1
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, gen == self.generation, self.control == nil, !self.stopped else { return }
            self.begin()
        }
    }

    func stop() {
        queue.async { self.stopped = true; self.teardown() }
    }

    private func title(_ s: String) {
        let t = "DexCast — \(tabletName) — \(s)"
        DispatchQueue.main.async { self.onTitle?(t) }
    }
}

/// v4: plays the tablet's PCM16 audio (5 ms packets) through AVAudioEngine with a ~40 ms cushion.
final class ViewerAudio {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var policy = AudioJitterPolicy()
    private var attached = false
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
        guard p.format == AudioPacket.formatPCM16, p.channels >= 1, p.channels <= 8, p.sampleRate >= 8000 else { return }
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
        engine.disconnectNodeOutput(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        do { try engine.start() } catch { Status.log("viewer: audio output failed: \(error)"); format = nil; return false }
        format = fmt
        policy = AudioJitterPolicy()
        return true
    }

    func stop() {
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

/// The video view: shows the tablet and turns mouse/keyboard into touch and text messages.
final class TabletScreenView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    var videoSize = CGSize(width: 2960, height: 1848)
    var onInput: ((ControlMessage) -> Void)?
    /// v4: a mapped key or shortcut (see KeyMap); the delegate handles ⌘V specially.
    var onKey: ((String) -> Void)?
    var onFiles: (([URL]) -> Void)?
    private var dragging = false
    private var lastMove = Date.distantPast
    private var scroll = ScrollAccumulator()
    private var scrollTimer: Timer?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
        scrollTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.flushScroll() }
        registerForDraggedTypes([.fileURL])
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
        guard let p = point(e, clamp: false) else { return }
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

    override func rightMouseDown(with e: NSEvent) { onInput?(.key("back")) }

    override func scrollWheel(with e: NSEvent) {
        guard let p = point(e, clamp: true) else { return }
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
        if let k = mapped(e) { onKey?(k); return true }
        return super.performKeyEquivalent(with: e)
    }

    override func keyDown(with e: NSEvent) {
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
    private var syncClipboard = UserDefaults.standard.object(forKey: "syncClipboard") as? Bool ?? true
    private var audioItem: NSMenuItem?
    private var clipItem: NSMenuItem?
    private var qualityItems: [NSMenuItem] = []
    // v5
    private let autoBox = NSButton(checkboxWithTitle: "Auto", target: nil, action: nil)
    private let recButton = NSButton(title: "● Rec", target: nil, action: nil)
    private var autoItem: NSMenuItem?
    private var recItem: NSMenuItem?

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
        view.onInput = { [weak self] m in self?.session.sendInput(m) }
        view.onKey = { [weak self] k in self?.sendKey(k) }
        view.onFiles = { [weak self] urls in self?.session.sendFiles(urls) }
        session.onStats = { [weak self] l, text in self?.showStats(l, text) }
        session.onNotice = { [weak self] text in self?.statsLabel.stringValue = text }
        session.onClipboard = { [weak self] text in self?.receiveClipboard(text) }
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
        let stack = NSStackView(views: [light, statsLabel, autoBox, small("Sharper"), slider, small("Faster"), recButton])
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        stack.frame = NSRect(x: 0, y: 0, width: 620, height: 28)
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
        light.toolTip = "Connection: \(l.rawValue)"
        statsLabel.stringValue = text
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

    @objc private func toggleAudio() { session.setAudio(!session.audioOn); DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.syncMenuState() } }

    @objc private func toggleClipboard() {
        syncClipboard.toggle()
        UserDefaults.standard.set(syncClipboard, forKey: "syncClipboard")
        lastPasteboardCount = -1
        syncMenuState()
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
        clipItem?.state = syncClipboard ? .on : .off
        for i in qualityItems { i.state = !session.autoQuality && (i.representedObject as? String) == session.preset.rawValue ? .on : .off }
        autoItem?.state = session.autoQuality ? .on : .off
    }

    /// ⌘V: send the Mac clipboard first so the tablet pastes what you expect.
    private func sendKey(_ k: String) {
        if k == "paste", let t = NSPasteboard.general.string(forType: .string), !t.isEmpty {
            session.sendInput(.clipboard(String(t.prefix(16_000))))
        }
        session.sendInput(.key(k))
    }

    private func pollClipboard() {
        guard syncClipboard, session.connected else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardCount else { return }
        lastPasteboardCount = pb.changeCount
        if let t = pb.string(forType: .string), !t.isEmpty, t.count <= 16_000 { session.sendInput(.clipboard(t)) }
    }

    private func receiveClipboard(_ text: String) {
        guard UIGuard.check("receiveClipboard") else { return }
        guard syncClipboard else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardCount = pb.changeCount   // don't echo it back
        statsLabel.stringValue = "Copied from the tablet"
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ n: Notification) { session?.stop() }

    @objc func back() { session.sendInput(.key("back")) }
    @objc func home() { session.sendInput(.key("home")) }
    @objc func recents() { session.sendInput(.key("recents")) }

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
        let movies = NSMenuItem(title: "Show Recordings", action: #selector(revealMovies), keyEquivalent: "")
        movies.target = self; t.addItem(movies)
        t.addItem(.separator())
        let a = NSMenuItem(title: "Play Tablet Audio", action: #selector(toggleAudio), keyEquivalent: "")
        a.target = self; audioItem = a; t.addItem(a)
        let c = NSMenuItem(title: "Sync Clipboard", action: #selector(toggleClipboard), keyEquivalent: "")
        c.target = self; clipItem = c; t.addItem(c)
        tabletItem.submenu = t
        NSApp.mainMenu = main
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
