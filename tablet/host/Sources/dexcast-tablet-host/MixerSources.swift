#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import CoreMedia
import VideoToolbox
import ScreenCaptureKit
import DexMirrorProtocol

// v8 Webcam Mixer inputs: an Android camera (the same share stream as View Tablet, decoded to pixels),
// a Mac camera (AVFoundation) and the Mac screen (ScreenCaptureKit). Each keeps only its newest frame.

/// The newest frame from one input; the mixer reads it 30 times a second.
final class LatestFrame {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?
    func put(_ pb: CVPixelBuffer) { lock.lock(); buffer = pb; lock.unlock() }
    func get() -> CVPixelBuffer? { lock.lock(); defer { lock.unlock() }; return buffer }
    func clear() { lock.lock(); buffer = nil; lock.unlock() }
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

/// H.264/HEVC sample buffers -> BGRA IOSurface pixel buffers (hardware VideoToolbox).
final class PixelDecoder {
    private var session: VTDecompressionSession?
    let out: LatestFrame
    init(out: LatestFrame) { self.out = out }

    func decode(_ sb: CMSampleBuffer) {
        guard let fd = CMSampleBufferGetFormatDescription(sb) else { return }
        if let s = session, !VTDecompressionSessionCanAcceptFormatDescription(s, formatDescription: fd) { invalidate() }
        if session == nil { makeSession(fd) }
        guard let s = session else { return }
        let status = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [._EnableAsynchronousDecompression],
                                                       infoFlagsOut: nil) { [weak self] st, _, image, _, _ in
            guard st == noErr, let pb = image else { return }
            self?.out.put(pb)
        }
        if status == kVTInvalidSessionErr { invalidate() }
    }

    /// Waits for frames still in flight (self-test).
    func flush() { if let s = session { VTDecompressionSessionWaitForAsynchronousFrames(s) } }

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

    func invalidate() {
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
    /// The camera refused us (wrong or missing pairing code): the UI asks for the code.
    var onNeedsCode: ((String) -> Void)?
    var pairCode = ""
    private var session: ViewerSession?
    private let layer = AVSampleBufferDisplayLayer()   // unused: frames go to the pixel decoder
    private lazy var pixel = PixelDecoder(out: frame)

    init(bonjour: String) {
        self.bonjour = bonjour
        id = "android:" + bonjour
        name = bonjour.hasPrefix("DexCast ") ? String(bonjour.dropFirst(8)) : bonjour
    }

    /// The token for this device: its own camera file, or View Tablet's when it's the same tablet
    /// (so adding the tablet's camera never re-pairs and never breaks View Tablet).
    static func savedTrust(_ bonjour: String) -> (token: String, host: String?, file: URL?)? {
        let own = CameraTrust.url(forDevice: bonjour)
        if let t = ViewerTrustFile.load(at: own) { return (t.token, t.host, own) }
        if let t = ViewerTrustFile.load(), t.bonjour == bonjour { return (t.token, t.host, nil) }
        return nil
    }

    static func isPaired(_ bonjour: String) -> Bool { savedTrust(bonjour) != nil }

    func start() {
        stopSession()
        var o = ViewerOptions()
        o.bonjourName = bonjour
        if let t = Self.savedTrust(bonjour) {
            o.trust = t.token
            o.trustURL = t.file
            o.host = t.host
        } else {
            o.trustURL = CameraTrust.url(forDevice: bonjour)
        }
        if !pairCode.isEmpty { o.pairCode = pairCode }
        if o.trust.isEmpty && o.pairCode.isEmpty { set("needs the pairing code shown on the phone/tablet"); onNeedsCode?(name); return }
        let dec = ViewerDecoder(layer: layer)
        dec.sampleTap = { [weak self] sb in self?.pixel.decode(sb) }
        let s = ViewerSession(opts: o, decoder: dec)
        s.audioOn = false
        s.onTitle = { [weak self] t in self?.set(t.components(separatedBy: " — ").last ?? t) }
        s.onFatal = { [weak self] msg in
            guard let self = self else { return }
            self.set(msg)
            if msg.contains("refused") { self.pairCode = ""; self.onNeedsCode?(self.name) }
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
        pixel.invalidate()
    }

    func stop() { stopSession(); frame.clear(); set("stopped") }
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
            guard ok else { self.status = "camera permission is off (System Settings → Privacy & Security → Camera → DexCast)"; return }
            self.q.async { self.configureAndRun() }
        }
    }

    private func configureAndRun() {
        if !configured {
            session.beginConfiguration()
            if session.canSetSessionPreset(.hd1280x720) { session.sessionPreset = .hd1280x720 }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                session.commitConfiguration(); status = "couldn't open \(name)"; return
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
        session.startRunning()
        status = "on"
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if let pb = CMSampleBufferGetImageBuffer(sampleBuffer) { frame.put(pb) }
    }

    func stop() {
        q.async { if self.session.isRunning { self.session.stopRunning() } }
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
    private var stream: SCStream?
    private let q = DispatchQueue(label: "dexcast.mixer.screen")

    func start() {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            guard let content = content,
                  let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) ?? content.displays.first else {
                self.status = "needs Screen Recording permission (System Settings → Privacy & Security → Screen Recording → DexCast)"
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
                self.status = "screen capture failed: \(error.localizedDescription)"; return
            }
            s.startCapture { e in self.status = e.map { "screen capture failed: \($0.localizedDescription)" } ?? "on" }
            self.stream = s
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        frame.put(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        status = "screen capture stopped: \(error.localizedDescription)"
    }

    func stop() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        frame.clear()
        status = "stopped"
    }
}
#endif
