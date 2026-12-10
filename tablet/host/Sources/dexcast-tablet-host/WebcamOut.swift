#if os(macOS)
import Foundation
import CoreMedia
import CoreVideo
import QuartzCore
import DexMirrorProtocol

/// v8.2: View Tablet showing a phone/tablet camera also feeds the Mac's virtual camera, full frame,
/// so picking "OBS Virtual Camera" in Zoom just works without opening the Webcam Mixer.
final class WebcamOut {
    private let frame = LatestFrame()
    private lazy var pixel = PixelDecoder(out: frame)
    private let engine = MixerEngine()
    private let sink = VirtualCameraSink()
    private let q = DispatchQueue(label: "dexcast.viewer.webcam", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var lastTry = Date.distantPast
    private var lastReport = ""
    var onStatus: ((String) -> Void)?
    /// Shown to other DexCast windows when this one has the camera.
    var owner: String { get { sink.owner } set { q.async { self.sink.owner = newValue } } }

    func start() {
        var s = MixScene()
        s.layout = .single; s.slots = ["cam", nil, nil, nil]; s.program = 0; s.transition = .cut
        engine.setScene(s, now: CACurrentMediaTime())
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(MixGeometry.fps), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        Status.emit(["event": "viewer-webcam", "on": true])
    }

    /// Network queue: compressed camera samples from the viewer's decoder.
    func feed(_ sb: CMSampleBuffer) { pixel.decode(sb) }

    private func tick() {
        if !sink.isConnected {
            guard Date().timeIntervalSince(lastTry) > 3 else { return }
            lastTry = Date()
            let ok = sink.connect()
            report(ok ? "Also in Zoom/Brave/Jitsi as “\(sink.deviceName ?? "")”"
                      : (sink.lastError == "no-virtual-camera" ? "No virtual camera on this Mac for Zoom (see DexCast → Webcam)"
                         : sink.lastError.hasPrefix("busy: ") ? String(sink.lastError.dropFirst(6)) : sink.lastError))
            if !ok { return }
        }
        guard let pb = frame.get() else { return }
        let img = engine.compose(now: CACurrentMediaTime()) { id in id == "cam" ? (pb, true) : nil }
        guard let out = engine.render(img) else { return }
        sink.send(out)
        if !sink.isConnected { report(sink.lastError) }
    }

    private func report(_ s: String) {
        guard s != lastReport else { return }
        lastReport = s
        Status.emit(["event": "viewer-webcam", "status": s, "connected": sink.isConnected])
        DispatchQueue.main.async { self.onStatus?(s) }
    }

    // Self-test hooks.
    var hasPicture: Bool { frame.get() != nil }
    var framesSent: Int { q.sync { sink.framesSent } }
    var cameraName: String? { q.sync { sink.deviceName } }

    func stop() {
        timer?.cancel(); timer = nil
        q.sync { self.sink.disconnect() }
        pixel.invalidate()
        frame.clear()
    }
}
#endif
