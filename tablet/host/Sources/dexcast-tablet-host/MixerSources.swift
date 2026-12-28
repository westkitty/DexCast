#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import CoreMedia
import VideoToolbox
import ScreenCaptureKit
import QuartzCore
import DexMirrorProtocol

// v8 Webcam Mixer inputs: an Android camera (the same share stream as View Tablet, decoded to pixels),
// a Mac camera (AVFoundation) and the Mac screen (ScreenCaptureKit). Each keeps only its newest frame.

/// The newest frame from one input; the mixer reads it 30 times a second.
final class LatestFrame {
    private let lock = NSLock()
    private var sample: (buffer: CVPixelBuffer, time: CFTimeInterval)?
    func put(_ pb: CVPixelBuffer) {
        lock.lock(); defer { lock.unlock() }
        sample = (pb, CACurrentMediaTime())
    }

    func latest() -> (buffer: CVPixelBuffer, time: CFTimeInterval)? {
        lock.lock(); defer { lock.unlock() }
        return sample
    }

    func get() -> CVPixelBuffer? { latest()?.buffer }
    func clear() { lock.lock(); sample = nil; lock.unlock() }
}

protocol MixerSource: AnyObject {
    var id: String { get }
    var name: String { get }
    var frame: LatestFrame { get }
    /// Cameras fill their box (edges cropped); the screen fits (bars), so no text is cut off.
    var fills: Bool { get }
    var status: String { get }
    func start()
    func stop()
}

/// Turns whole frames by 90° steps on the GPU, so a phone held upright gives an upright picture.
final class FrameTurner {
    private let lock = NSLock()
    private var session: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private var angle = 0
    var degrees: Int {
        get { lock.lock(); defer { lock.unlock() }; return angle }
        set { lock.lock(); angle = [90, 180, 270].contains(newValue) ? newValue : 0; lock.unlock() }
    }

    /// The turned frame, or the original when no turn is needed or it fails.
    func turn(_ pb: CVPixelBuffer) -> CVPixelBuffer {
        lock.lock(); defer { lock.unlock() }
        guard angle != 0 else { return pb }
        if session == nil { VTPixelRotationSessionCreate(kCFAllocatorDefault, &session) }
        guard let session else { return pb }
        let sideways = angle != 180
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let size = sideways ? (h, w) : (w, h)
        if pool == nil || poolSize != size {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(pb),
                kCVPixelBufferWidthKey: size.0, kCVPixelBufferHeightKey: size.1,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            poolSize = size
        }
        let mode = angle == 90 ? kVTRotation_CW90 : angle == 180 ? kVTRotation_180 : kVTRotation_CCW90
        VTSessionSetProperty(session, key: kVTPixelRotationPropertyKey_Rotation, value: mode)
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let out,
              VTPixelRotationSessionRotateImage(session, pb, out) == noErr else { return pb }
        return out
    }
}

/// H.264/HEVC sample buffers -> BGRA IOSurface pixel buffers (hardware VideoToolbox).
final class PixelDecoder {
    /// decode() runs on the network queue, invalidate() on main: the lock keeps them off each other.
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    let out: LatestFrame
    private let decoded: ((CVPixelBuffer, CFTimeInterval) -> Void)?
    private let turner = FrameTurner()
    /// Clockwise degrees each frame is turned before anyone sees it.
    var rotation: Int { get { turner.degrees } set { turner.degrees = newValue } }
    init(out: LatestFrame, decoded: ((CVPixelBuffer, CFTimeInterval) -> Void)? = nil) {
        self.out = out; self.decoded = decoded
    }

    func decode(_ sb: CMSampleBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard let fd = CMSampleBufferGetFormatDescription(sb) else { return }
        if let s = session, !VTDecompressionSessionCanAcceptFormatDescription(s, formatDescription: fd) { invalidateLocked() }
        if session == nil { makeSession(fd) }
        guard let s = session else { return }
        let status = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard st == noErr, let raw = image, let self else { return }
            let pb = self.turner.turn(raw)
            self.out.put(pb)
            self.decoded?(pb, CACurrentMediaTime())
        }
        if status == kVTInvalidSessionErr { invalidateLocked() }
    }

    /// Waits for frames still in flight (self-test).
    func flush() {
        lock.lock(); let s = session; lock.unlock()
        if let s = s { VTDecompressionSessionWaitForAsynchronousFrames(s) }
    }

    private func makeSession(_ fd: CMFormatDescription) {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var s: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd, decoderSpecification: nil,
                                              imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                              decompressionSessionOut: &s)
        if st == noErr { session = s } else { Status.log("mixer: decoder create failed (\(st))") }
    }

    func invalidate() { lock.lock(); invalidateLocked(); lock.unlock() }

    private func invalidateLocked() {
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
    }
}

/// A paired phone/tablet running DexCast → Camera. Uses the View Tablet network code unchanged.
final class AndroidCameraSource: MixerSource {
    let id: String
    let name: String
    let bonjour: String
    let frame = LatestFrame()
    let fills = true
    private(set) var status = "not started"
    var onStatus: ((String) -> Void)?
    private(set) var cameraCapabilities: CameraCapabilities?
    private(set) var cameraState = CameraSettings()

    func adjustCamera(_ settings: CameraSettings) {
        session?.sendCameraSettings(settings)
    }
    /// The camera refused us (wrong or missing pairing code): the UI asks for the code.
    /// v8.3.1: always called on the MAIN thread (it shows an alert); the network queue is never blocked.
    var onNeedsCode: ((String) -> Void)?
    private func needCode() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.pairCode = ""
            self.onNeedsCode?(self.name)
        }
    }
    /// The device was turned upright (true) or sideways (false). Main thread.
    var onTurn: ((Bool) -> Void)?
    /// Kept through a reconnect, so a short drop doesn't flip the picture.
    private var portrait = false
    private func heldAt(_ turn: Int) {
        pixel.rotation = turn
        let now = turn == 90 || turn == 270
        guard now != portrait else { return }
        portrait = now
        onTurn?(now)
    }
    var pairCode = ""
    /// True once the session gave up for good (another viewer took the device, or it refused us). It never retries
    /// by itself, so picking the device again, or a new share from it, has to call start(). Main thread.
    private(set) var gaveUp = false
    /// It gave up because the device refused the pairing.
    private(set) var refused = false
    /// What the phone/tablet shows as the viewer ("… is now showing on <label>").
    var viewerLabel = "Webcam Mixer on " + (Host.current().localizedName ?? "Mac")
    private var session: ViewerSession?
    private let layer = AVSampleBufferDisplayLayer()   // unused: frames go to the pixel decoder
    private lazy var pixel = PixelDecoder(out: frame) { [id = self.id] buffer, time in
        MicRoute.shared.observePrivateClapVideo(from: id, buffer: buffer, decodedAt: time)
    }

    init(bonjour: String) {
        self.bonjour = bonjour
        id = "android:" + bonjour
        name = bonjour.hasPrefix("DexCast ") ? String(bonjour.dropFirst(8)) : bonjour
    }

    /// v8.3: the same per-device pairing as View Tablet (one token per phone/tablet, never shared).
    static func savedTrust(_ bonjour: String) -> TrustedTablet? { DeviceTrustStore().load(bonjour) }

    static func isPaired(_ bonjour: String) -> Bool {
        guard let trust = savedTrust(bonjour) else { return false }
        return trust.requiresPairing != true
    }

    func start() {
        stopSession()
        DispatchQueue.main.async { self.gaveUp = false; self.refused = false }
        var o = ViewerOptions()
        o.bonjourName = bonjour
        if let t = Self.savedTrust(bonjour) {
            if t.requiresPairing != true { o.trust = t.token }
            if let port = t.rememberedPort(camera: true) { o.host = t.host; o.port = port; o.hostRemembered = true }
        }
        if !pairCode.isEmpty { o.pairCode = pairCode }
        o.viewerLabel = viewerLabel
        o.cameraControls = true
        if o.trust.isEmpty && o.pairCode.isEmpty { set("needs the pairing code shown on the phone/tablet"); needCode(); return }
        let dec = ViewerDecoder(layer: layer)
        dec.sampleTap = { [weak self] sb in self?.pixel.decode(sb) }
        let s = ViewerSession(opts: o, decoder: dec)
        s.audioOn = micOn
        let myID = id
        s.onAudioPacket = { p in MicRoute.shared.receive(from: myID, p) }
        if let p = feedPreset { s.autoQuality = false; s.preset = p }
        s.onCameraCapabilities = { [weak self, weak s] caps in
            guard let self, self.session === s else { return }
            self.cameraCapabilities = caps
            if caps == nil { self.cameraState = CameraSettings() }
        }
        s.onCameraState = { [weak self, weak s] state in
            guard let self, self.session === s else { return }
            self.cameraState = state
            if let turn = state.rotation { self.heldAt(turn) }   // older apps don't say how they are held
        }
        s.onTitle = { [weak self, weak s] t in
            guard let self, self.session === s else { return }
            if t.hasSuffix(" — connected") { self.pairCode = "" }
            self.set(t.components(separatedBy: " — ").last ?? t)
        }
        s.onFatal = { [weak self, weak s] msg in
            guard let self = self, self.session === s else { return }
            let refused = msg.contains("refused") || msg.hasPrefix("Pair this device again")
            DispatchQueue.main.async { if self.session === s { self.gaveUp = true; self.refused = refused } }
            self.set(msg)
            if refused { self.needCode() }
        }
        session = s
        set("connecting…")
        s.start()
    }

    private func set(_ s: String) {
        DispatchQueue.main.async { self.status = s; self.onStatus?(s) }
    }

    /// "front", "back" or "flip" (the phone switches cameras; the stream keeps going).
    func camera(_ facing: String) {
        guard let d = CameraCommand.framed(facing: facing) else { return }
        session?.sendRawControl(d)
    }

    private func stopSession() {
        session?.stop(); session = nil
        cameraCapabilities = nil
        cameraState = CameraSettings()
        pixel.invalidate()
    }

    func stop() { stopSession(); frame.clear(); set("stopped") }

    /// The mixer uses this device's microphone: asks it for sound (the device must also allow it there).
    var micOn = false {
        didSet { if micOn != oldValue { session?.requestAudio(micOn) } }
    }

    /// M07: what the mixer currently asks this camera to send (kept across reconnects).
    private(set) var feedPreset: QualityPreset?
    func setFeedPreset(_ p: QualityPreset) {
        feedPreset = p
        session?.applyMixerQuality(p)
    }
}

/// The Mac's own camera (built-in, USB, Continuity). Virtual cameras are never offered (no feedback loop).
final class MacCameraSource: NSObject, MixerSource, AVCaptureVideoDataOutputSampleBufferDelegate {
    let id: String
    let name: String
    let frame = LatestFrame()
    let fills = true
    private(set) var status = "not started"
    private let device: AVCaptureDevice
    private let session = AVCaptureSession()
    private let q = DispatchQueue(label: "dexcast.mixer.maccam")
    private var configured = false

    init(device: AVCaptureDevice) {
        self.device = device
        id = "mac-cam:" + device.uniqueID
        name = device.localizedName
    }

    static func devices() -> [AVCaptureDevice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14.0, *) { types += [.external, .continuityCamera] } else { types.append(.externalUnknown) }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.filter { !VirtualCameraChoice.isVirtual($0.localizedName) }
    }

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { self.set("camera permission is off (System Settings → Privacy & Security → Camera → DexCast)"); return }
            self.q.async { self.stopped = false; self.configureAndRun() }
        }
    }

    private func configureAndRun() {
        if !configured {
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                session.commitConfiguration(); set("couldn't open \(name)"); return
            }
            session.addInput(input)
            let out = AVCaptureVideoDataOutput()
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            out.alwaysDiscardsLateVideoFrames = true
            out.setSampleBufferDelegate(self, queue: q)
            if session.canAddOutput(out) { session.addOutput(out) }
            session.commitConfiguration()
            configured = true
        }
        guard !stopped else { return }
        session.startRunning()
        set("on")
    }

    private var stopped = false   // q only
    private func set(_ s: String) { DispatchQueue.main.async { self.status = s } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) { frame.put(pb) }
    }

    func stop() {
        q.async { self.stopped = true; if self.session.isRunning { self.session.stopRunning() } }
        frame.clear()
        status = "stopped"
    }
}

/// The Mac's main screen (ScreenCaptureKit). The mixer's own window is left out of the picture.
final class ScreenSource: NSObject, MixerSource, SCStreamOutput, SCStreamDelegate {
    let id = "screen"
    let name = "Mac screen"
    let frame = LatestFrame()
    let fills = false
    private(set) var status = "not started"
    private var stream: SCStream?             // main thread
    private var wanted = 0                    // main thread: bumped by start/stop so a late start can't revive a stopped source
    private let q = DispatchQueue(label: "dexcast.mixer.screen")

    private func set(_ s: String) { DispatchQueue.main.async { self.status = s } }

    func start() {
        wanted += 1
        let my = wanted
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            DispatchQueue.main.async { self.begin(content, error, my) }
        }
    }

    private func begin(_ content: SCShareableContent?, _ error: Error?, _ my: Int) {
        guard my == wanted, stream == nil else { return }
        do {
            guard let content = content,
                  let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                self.set("needs Screen Recording permission (System Settings → Privacy & Security → Screen Recording → DexCast)")
                if let e = error { Status.log("mixer: screen: \(e.localizedDescription)") }
                return
            }
            let me = ProcessInfo.processInfo.processIdentifier
            let mine = content.windows.filter { $0.owningApplication?.processID == me }
            let filter = SCContentFilter(display: display, excludingWindows: mine)
            let cfg = SCStreamConfiguration()
            let aspect = Double(display.width) / Double(max(display.height, 1))
            cfg.height = MixGeometry.outputHeight
            cfg.width = Int((Double(MixGeometry.outputHeight) * aspect).rounded()) & ~1
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(MixGeometry.fps))
            cfg.showsCursor = true
            cfg.queueDepth = 3
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.q) } catch {
                self.set("screen capture failed: \(error.localizedDescription)"); return
            }
            s.startCapture { e in self.set(e.map { "screen capture failed: \($0.localizedDescription)" } ?? "on") }
            self.stream = s
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frame.put(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        set("screen capture stopped: \(error.localizedDescription)")
        DispatchQueue.main.async { if self.stream === stream { self.stream = nil; self.frame.clear() } }
    }

    func stop() {
        wanted += 1
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        frame.clear()
        status = "stopped"
    }
}

/// C23: a practice camera for Rehearsal mode. Draws a labelled test picture ("SIMULATED") with a moving bar so
/// freezes are visible; `dropOut(for:)` stops it for a while to practise recovery. Never used outside rehearsal.
final class SimulatedSource: MixerSource {
    let id: String
    let name: String
    let frame = LatestFrame()
    let fills = true
    let status = "Simulated (rehearsal only)"
    private let index: Int
    private var timer: DispatchSourceTimer?
    private let q = DispatchQueue(label: "dexcast.simulated")
    private var pausedUntil: CFTimeInterval = 0
    private var pool: CVPixelBufferPool?
    private var t0 = CACurrentMediaTime()

    init(index: Int) {
        self.index = index
        id = "sim:\(index)"
        name = "Simulated camera \(index)"
    }

    func start() {
        guard timer == nil else { return }
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                    kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 360,
                                    kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / 15)
        t.setEventHandler { [weak self] in self?.draw() }
        t.resume()
        timer = t
    }

    func stop() { timer?.cancel(); timer = nil; frame.clear() }

    func dropOut(for seconds: Double) { q.async { self.pausedUntil = CACurrentMediaTime() + seconds } }

    private func draw() {
        let now = CACurrentMediaTime()
        guard now >= pausedUntil, let pool = pool else { return }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let pb = out else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        let hues: [(CGFloat, CGFloat, CGFloat)] = [(0.20, 0.35, 0.55), (0.45, 0.30, 0.20), (0.20, 0.45, 0.30), (0.40, 0.25, 0.45)]
        let c = hues[(index - 1) % hues.count]
        ctx.setFillColor(red: c.0, green: c.1, blue: c.2, alpha: 1); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Diagonal stripes so the source is never mistaken for a real camera.
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.08)
        for x in stride(from: -h, to: w, by: 40) {
            ctx.beginPath(); ctx.move(to: CGPoint(x: x, y: 0)); ctx.addLine(to: CGPoint(x: x + 20, y: 0))
            ctx.addLine(to: CGPoint(x: x + 20 + h, y: h)); ctx.addLine(to: CGPoint(x: x + h, y: h)); ctx.closePath(); ctx.fillPath()
        }
        let phase = (now - t0).truncatingRemainder(dividingBy: 4) / 4
        ctx.setFillColor(red: 1, green: 0.85, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: CGFloat(phase) * CGFloat(w - 60), y: 40, width: 60, height: 14))
        let ns = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = ns
        let big = NSAttributedString(string: "SIMULATED \(index)", attributes: [.font: NSFont.systemFont(ofSize: 52, weight: .heavy), .foregroundColor: NSColor.white])
        let small = NSAttributedString(string: "Rehearsal only · not a real camera", attributes: [.font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.white])
        big.draw(at: NSPoint(x: (CGFloat(w) - big.size().width) / 2, y: CGFloat(h) / 2))
        small.draw(at: NSPoint(x: (CGFloat(w) - small.size().width) / 2, y: CGFloat(h) / 2 - 36))
        NSGraphicsContext.restoreGraphicsState()
        frame.put(pb)
    }
}
#endif
