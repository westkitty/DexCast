#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import CoreMedia
import Network
import DexMirrorProtocol

// "Tablet -> Mac" (protocol 1.1): `dexcast-tablet-host view` opens a window that shows the
// tablet's screen (sent by the DexCast Tablet app's Share mode) and sends mouse, scroll and
// keyboard input back to it. Plain AppKit so it builds with the Command Line Tools alone.

struct ViewerOptions {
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
        if o.trust.isEmpty, let saved = ViewerTrustFile.load(), DeviceToken.isWellFormed(saved.token) {
            o.trust = saved.token
            if o.host == nil, let h = saved.host, !h.isEmpty { o.host = h }
            if o.bonjourName.isEmpty { o.bonjourName = saved.bonjour ?? "" }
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
        self.lastKnownIP = opts.host
        decoder.onNeedKeyframe = { [weak self] in self?.queue.async { self?.askKeyframe() } }
    }

    func start() { queue.async { self.begin() } }

    private func begin() {
        guard !stopped else { return }
        generation += 1
        if let h = opts.host {
            connect(to: .hostPort(host: NWEndpoint.Host(h), port: NWEndpoint.Port(rawValue: opts.port)!))
        } else {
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
                        if let m = results.first(where: {
                            if case .service(let name, _, _, _) = $0.endpoint { return name == want || name.contains(want) }
                            return false
                        }) { return m }
                    }
                    return results.first
                }()
                guard let r = chosen else { return }
                self.browser?.cancel(); self.browser = nil
                if case .service(let name, _, _, _) = r.endpoint {
                    self.tabletName = name
                    ViewerTrustFile.remember(bonjour: name)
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
                    self.title("no tablet found — type its IP address in DexCast")
                    Status.emit(["event": "error", "message": "No sharing tablet found on this Wi-Fi. Type the tablet's IP address (shown on the tablet)."])
                }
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
                self.title("waiting for the tablet (\(e))")
                Status.emit(["event": "viewer-waiting", "message": "\(e)"])
            case .cancelled: break
            default: break
            }
        }
        c.start(queue: queue)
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
        // Remember a usable IPv4 so a later Bonjour miss can fall back to it.
        if case .ipv4 = host {
            lastKnownIP = hs
            ViewerTrustFile.remember(host: hs)
            Status.emit(["event": "viewer-resolved", "host": hs])
        }
        lastControlRx = Date()
        let screen = NSScreen.main?.frame.size ?? CGSize(width: 2560, height: 1600)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        send(.hello(.init(proto: 2,
                          pairCode: opts.pairCode.isEmpty ? nil : opts.pairCode,
                          deviceToken: opts.trust.isEmpty ? nil : opts.trust,
                          name: Host.current().localizedName ?? "Mac",
                          maxWidth: Int(screen.width * scale), maxHeight: Int(screen.height * scale),
                          maxFps: 120, transport: .udp)))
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
                DispatchQueue.main.async { self.onVideoSize?(size) }
            }
            if let t = w.trust, DeviceToken.isWellFormed(t) {
                ViewerTrustFile.remember(token: t, host: lastKnownIP, bonjour: opts.bonjourName.isEmpty ? tabletName : opts.bonjourName, name: tabletName)
                Status.emit(["event": "viewer-trusted", "name": tabletName, "host": lastKnownIP ?? ""])
            }
            Status.emit(["event": "viewer-connected", "name": tabletName, "codec": w.codec])
            startVideo(host: host, port: UInt16(w.udpPort))
            startTimers()
            title("connected")
        case .reject(let reason):
            noRetry = true
            Status.emit(["event": "pairing-rejected", "reason": reason])
            onFatal?("The tablet refused the connection: \(reason). Check the pairing code shown on the tablet.")
            stop()
        case .pong(let t, _):
            rttMs = Double(HostClock.nowUs() - t) / 1000
        default:
            break
        }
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
            if let d = data, !d.isEmpty {
                self.bytesThisSecond += d.count
                for ev in self.reassembler.push(d) {
                    switch ev {
                    case .frame(let f):
                        self.framesThisSecond += 1
                        self.decoder.decode(f.data)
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

    private func teardown() {
        generation += 1
        timers.forEach { $0.cancel() }; timers = []
        browser?.cancel(); browser = nil
        control?.cancel(); control = nil
        video?.cancel(); video = nil
        deframer = StreamDeframer(width: .u32)
        reassembler = Reassembler(stream: 0)
        decoder.reset()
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
            queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.begin() }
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

    func decode(_ annexB: Data) {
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
        guard let sb = makeSample(AnnexB.lengthPrefixed(vcl), format: fd, keyframe: keyframe) else { return }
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

    override func keyDown(with e: NSEvent) {
        if e.modifierFlags.contains(.command) { super.keyDown(with: e); return }
        switch e.keyCode {
        case 51: onInput?(.key("backspace"))
        case 36, 76: onInput?(.key("enter"))
        case 53: onInput?(.key("back"))
        case 117, 123, 124, 125, 126: break   // forward delete and arrows: not mapped in v1
        default:
            let text = (e.characters ?? "").filter { !$0.isASCII || ($0.asciiValue ?? 0) >= 0x20 && $0.asciiValue != 0x7F }
            if !text.isEmpty { onInput?(.text(String(text))) }
        }
    }
}

final class ViewerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let opts: ViewerOptions
    var window: NSWindow!
    var view: TabletScreenView!
    var session: ViewerSession!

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
        session.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setVideoSize(_ s: CGSize) {
        guard s.width > 0, s.height > 0 else { return }
        view.videoSize = s
        window.contentAspectRatio = s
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
