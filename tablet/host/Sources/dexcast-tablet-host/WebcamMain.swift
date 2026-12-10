#if os(macOS)
import Foundation
import CoreVideo
import QuartzCore
import DexMirrorProtocol

/// v8.3.2: `DexCastViewer webcam --bonjour "DexCast SM-G996U"` — no window. Keeps one phone/tablet camera
/// in OBS Virtual Camera for Zoom / Brave Talk / Jitsi for as long as the DexCast app wants it, so the
/// call's camera no longer depends on a View or Mixer window staying open.
///
/// Exit codes the DexCast app acts on: 0 stopped, 2 bad arguments, 3 needs pairing, 4 device taken by
/// another viewer (don't restart right away).
enum WebcamMain {
    static func run(_ args: [String]) -> Never {
        guard let i = args.firstIndex(of: "--bonjour"), i + 1 < args.count else {
            FileHandle.standardError.write(Data("usage: DexCastViewer webcam --bonjour \"DexCast MODEL\"\n".utf8))
            exit(2)
        }
        let bonjour = args[i + 1]
        _ = DeviceTrustStore().migrate()
        guard AndroidCameraSource.isPaired(bonjour) else {
            Status.emit(["event": "feed", "state": "needs-code", "device": bonjour])
            exit(3)
        }
        let feeder = CameraFeeder(bonjour: bonjour)
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler { feeder.stop(); exit(0) }
        term.resume()
        keep = [feeder, term]
        feeder.start()
        dispatchMain()
    }
    private static var keep: [Any] = []
}

/// One Android camera -> full-frame 1080p -> the virtual camera's sink, 30 fps (black while the camera is away).
final class CameraFeeder {
    let source: AndroidCameraSource
    private let engine = MixerEngine()
    private let sink = VirtualCameraSink()
    private let q = DispatchQueue(label: "dexcast.feeder", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var report = DispatchSource.makeTimerSource(queue: .main)
    private var lastTry = Date.distantPast
    private var lastState = ""

    init(bonjour: String) {
        source = AndroidCameraSource(bonjour: bonjour)
        source.viewerLabel = "Zoom camera on " + (Host.current().localizedName ?? "Mac")
        sink.owner = "the background Zoom camera (\(source.name))"
    }

    /// Main thread.
    func start() {
        var s = MixScene()
        s.layout = .single; s.slots = ["cam", nil, nil, nil]; s.program = 0; s.transition = .cut
        engine.setScene(s, now: CACurrentMediaTime())
        source.onStatus = { [weak self] st in
            Status.emit(["event": "feed", "camera": st])
            if st.contains("is now showing on") {   // replaced by a View window / mixer / another Mac
                Status.emit(["event": "feed", "state": "replaced", "message": st])
                self?.stop(); exit(4)
            }
        }
        source.onNeedsCode = { [weak self] _ in
            Status.emit(["event": "feed", "state": "needs-code"])
            self?.stop(); exit(3)
        }
        source.start()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(MixGeometry.fps), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        report.schedule(deadline: .now() + 5, repeating: 5)
        report.setEventHandler { [weak self] in
            guard let self = self else { return }
            if getppid() == 1 { self.stop(); exit(0) }   // DexCast quit: don't keep the camera busy
            let sent = self.q.sync { self.sink.framesSent }
            Status.emit(["event": "feed", "framesSent": sent, "picture": self.source.frame.get() != nil])
        }
        report.resume()
    }

    private func tick() {
        if !sink.isConnected {
            guard Date().timeIntervalSince(lastTry) > 3 else { return }
            lastTry = Date()
            let ok = sink.connect()
            state(ok ? "feeding" : "waiting", ok ? (sink.deviceName ?? "") : sink.lastError)
            if !ok { return }
        }
        let pb = source.frame.get()
        let img = engine.compose(now: CACurrentMediaTime()) { id in id == "cam" ? pb.map { ($0, true) } : nil }
        guard let out = engine.render(img) else { return }
        sink.send(out)
        if !sink.isConnected { state("waiting", sink.lastError) }
    }

    private func state(_ s: String, _ detail: String) {
        let key = s + detail
        guard key != lastState else { return }
        lastState = key
        Status.emit(["event": "feed", "state": s, "detail": detail])
    }

    func stop() {
        timer?.cancel(); timer = nil
        q.sync { sink.disconnect() }
        source.stop()
    }
}
#endif
