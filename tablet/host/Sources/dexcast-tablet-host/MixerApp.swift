#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreText
import Network
import UniformTypeIdentifiers
import QuartzCore
import VideoToolbox
import Vision
import DexMirrorProtocol

// v8 Webcam Mixer window: `DexCastViewer mixer` (launched from DexCast → Webcam).
// Inputs: paired Android cameras, Mac cameras, the Mac screen. Output: one virtual camera.

enum MixerMain {
    static var delegate: MixerAppDelegate?

    static let usage = """
    dexcast-tablet-host mixer — DexCast Webcam Mixer (the ONLY thing that writes to the virtual camera).
      (no options)          open the mixer window
      --headless            run without a window (DexCast keeps it running so Zoom always gets the mix);
                            SIGUSR1 opens the window, closing the window goes back to headless
      --preset single:NAME  headless with just one Android camera full screen (the saved mix is untouched)
      --selftest            headless check: layouts, fade, decode loopback, output discovery (prints DEXSTATUS, exit 0 = pass)
      --control privacy on|off
                            ask the running mixer (private local socket) to turn Privacy on or off; prints its state.
                            Never starts a mixer. Exit 0 = the running mixer confirmed the new state.
    """
    private static var signalSources: [DispatchSourceSignal] = []

    /// Q45 / C14: lets DexCast's menu bar reach the already-running mixer without a second instance.
    static func control(_ a: [String]) -> Int32 {
        guard a.count == 2, a[0] == "privacy", a[1] == "on" || a[1] == "off" else { print(usage); return 2 }
        let want = a[1] == "on"
        let q = DispatchQueue(label: "mixer-control")
        let done = DispatchSemaphore(value: 0)
        var answer: MixerState?
        MixerBridge.request(MixerCommand(action: "setPrivacy", enabled: want), queue: q) { state in answer = state; done.signal() }
        _ = done.wait(timeout: .now() + 3)
        guard let st = answer else { Status.emit(["event": "mixer-control", "ok": false, "error": "no running mixer"]); return 1 }
        let ok = st.privacy == want
        Status.emit(["event": "mixer-control", "ok": ok, "privacy": st.privacy ?? false])
        return ok ? 0 : 1
    }

    static func run(_ args: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        if args.contains("-h") || args.contains("--help") { print(usage); exit(0) }
        if args.contains("--selftest") { exit(MixerSelfTest.run() ? 0 : 1) }
        if let i = args.firstIndex(of: "--control") { exit(control(Array(args[(i + 1)...]))) }
        let app = NSApplication.shared
        let headless = args.contains("--headless")
        app.setActivationPolicy(headless ? .accessory : .regular)
        let d = MixerAppDelegate()
        d.headless = headless
        if let i = args.firstIndex(of: "--preset"), args.indices.contains(i + 1) { d.preset = args[i + 1] }
        delegate = d
        app.delegate = d
        // v8.5: DexCast talks to the one long-lived mixer with signals: USR1 = show the window, TERM = stop cleanly
        // (the virtual camera is released properly instead of the process just vanishing).
        for (sig, action) in [(SIGUSR1, { d.showWindow() }), (SIGTERM, { NSApp.terminate(nil) }), (SIGINT, { NSApp.terminate(nil) })] as [(Int32, () -> Void)] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            s.setEventHandler(handler: action)
            s.resume()
            signalSources.append(s)
        }
        Status.emit(["event": "mixer-starting"])
        app.run()
    }
}

/// Owns the inputs, the 30 fps render loop and the output.
final class MixerController {
    let engine = MixerEngine()
    let sink: VirtualCameraSink = { let s = VirtualCameraSink(); s.owner = "the Webcam Mixer"; return s }()
    private let q = DispatchQueue(label: "dexcast.mixer.render", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private(set) var sources: [String: MixerSource] = [:]           // main thread
    private var snapshot: [String: (LatestFrame, Bool)] = [:]        // render queue
    private var lastSinkTry = Date.distantPast
    private var outputEnabled = true
    private var frameNo = 0
    private var draftEngine: MixerEngine?
    private var lastGood: [String: (buffer: CVPixelBuffer, time: CFTimeInterval)] = [:]
    var onPreview: ((CVPixelBuffer, Set<String>) -> Void)?
    var onOutput: ((String?, String) -> Void)?                      // device name or nil, error
    /// Confidence release (Q19): privacy card. While on, the virtual camera gets only a plain neutral card — no
    /// camera pixels at all — from the next frame (≤ 1/30 s). If the card can't be made, output stops (fails closed).
    private var privacy = false
    private lazy var privacyCard: CVPixelBuffer? = MixerSelfTest.solidOrNil(MixGeometry.outputWidth, MixGeometry.outputHeight,
                                                                           .init(r: 38, g: 40, b: 46))
    /// C04: what the output is really doing, re-evaluated twice a second on the render queue.
    private var liveIDs: [String] = []
    private var liveBRB = false
    private var lastSentTime: CFTimeInterval?
    private var lastTruthTime: CFTimeInterval = 0
    private var lastTruth: OutputTruth?
    var onTruth: ((OutputTruth, [String: Double]) -> Void)?

    /// Q14: the program (exactly what is sent, privacy card included) for the pop-out monitor. Same buffers, no extra render.
    var onProgram: ((CVPixelBuffer) -> Void)?
    private var programWanted = false
    /// Q26: one source's latest decoded frame for the local inspect window.
    var onInspect: ((CVPixelBuffer) -> Void)?
    private var inspectID: String?
    func setProgramMonitor(_ on: Bool) { q.async { self.programWanted = on } }
    /// Q27: a scene the preview shows instead of the draft/live one (before/after compare). Output never uses it.
    private var previewOverride: MixScene?
    private var lastStudio: StudioModeState?
    func setPreviewOverride(_ scene: MixScene?) { q.async { self.previewOverride = scene; self.updatePreviewEngine(now: CACurrentMediaTime()) } }
    /// Covers missing approved sources without substituting another device.
    private var safety = ProgramSafety.Guard()
    private var coveringStopped = false
    private lazy var reconnectingCard = Self.makeSlate("Reconnecting camera")
    private lazy var noCameraCard = Self.makeSlate("No camera selected")
    private var lastSceneEnqueue: CFTimeInterval?
    private var preflight: (model: LivePreflight, update: (LivePreflight.Result) -> Void)?
    private var lastPreflightSample = -Double.infinity
    private var lowLoad = false

    func setLowLoad(_ on: Bool) { q.async { self.lowLoad = on } }

    func beginPreflight(_ update: @escaping (LivePreflight.Result) -> Void) {
        q.async {
            self.preflight = (LivePreflight(), update)
            self.lastPreflightSample = -.infinity
        }
    }

    func cancelPreflight() { q.async { self.preflight = nil } }

    private static func makeSlate(_ title: String) -> CVPixelBuffer? {
        let w = MixGeometry.outputWidth, h = MixGeometry.outputHeight
        guard let p = MixerSelfTest.solidOrNil(w, h, .init(r: 38, g: 40, b: 46)) else { return nil }
        guard CVPixelBufferLockBaseAddress(p, []) == kCVReturnSuccess else { return p }
        defer { CVPixelBufferUnlockBaseAddress(p, []) }
        guard let base = CVPixelBufferGetBaseAddress(p),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(p), space: colorSpace,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else { return p }
        let text = NSAttributedString(string: title, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue-Medium" as CFString, 40, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.94, alpha: 1.0)
        ])
        let line = CTLineCreateWithAttributedString(text)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: (Double(w) - width) / 2, y: Double(h) / 2 - 12)
        CTLineDraw(line, ctx)
        return p
    }
    /// C23: rehearsal sends the plain card (or nothing), never the practice picture.
    private var rehearsal = false
    func setRehearsal(_ on: Bool) { q.async { self.rehearsal = on; self.lastTruthTime = 0 } }

    // MARK: M03 auto framing (render queue owns `framing`; detection runs on its own queue)
    private struct Follow { var tracker: FramingTracker; var paused = false; var busy = false; var subject: (x: Double, y: Double, w: Double, h: Double)?; var seenAt: CFTimeInterval = 0 }
    private var framing: [String: Follow] = [:]
    private let visionQ = DispatchQueue(label: "dexcast.framing", qos: .utility)
    private var lastFramingReport: CFTimeInterval = 0
    /// Status line per source id, for the preview badge (main thread).
    var onFraming: (([String: String]) -> Void)?
    /// nil turns it off at once (the tile snaps back to the user's own framing).
    func setAutoFraming(_ id: String, _ s: FramingTracker.Sensitivity?) {
        q.async {
            if let s = s {
                var f = self.framing[id] ?? Follow(tracker: FramingTracker(sensitivity: s))
                f.tracker.sensitivity = s; f.paused = false
                self.framing[id] = f
            } else { self.framing[id] = nil }
            self.lastFramingReport = 0
        }
    }
    /// Manual override: keep the current framing and stop following until resumed.
    func pauseAutoFraming(_ id: String, _ paused: Bool) { q.async { self.framing[id]?.paused = paused; self.lastFramingReport = 0 } }

    private func stepFraming(now: CFTimeInterval, scene s: MixScene, detectionEnabled: Bool) {
        guard !framing.isEmpty else { engine.autoFraming = [:]; draftEngine?.autoFraming = [:]; return }
        for (id, var f) in framing {
            if detectionEnabled && !f.paused {
                let fresh = now - f.seenAt < 0.6 ? f.subject : nil
                f.tracker.update(subject: fresh, now: now)
            }
            // Detect about 6 times a second per followed camera, never more than one request at a time.
            if detectionEnabled, !f.busy, frameNo % 5 == 0, let g = lastGood[id] {
                f.busy = true
                let buffer = g.buffer
                visionQ.async { [weak self] in
                    let box = Self.detectPerson(buffer)
                    self?.q.async {
                        guard var cur = self?.framing[id] else { return }
                        cur.busy = false
                        if let b = box { cur.subject = b; cur.seenAt = CACurrentMediaTime() }
                        self?.framing[id] = cur
                    }
                }
            }
            framing[id] = f
        }
        var bySlot: [Int: FramingTracker] = [:]
        for (slot, id) in s.slots.enumerated() { if let id = id, let f = framing[id] { bySlot[slot] = f.tracker } }
        engine.autoFraming = bySlot
        draftEngine?.autoFraming = bySlot
        if now - lastFramingReport > 0.5 {
            lastFramingReport = now
            var labels: [String: String] = [:]
            for (id, f) in framing { labels[id] = f.paused ? "Auto framing · paused (your framing kept)" : f.tracker.label }
            DispatchQueue.main.async { self.onFraming?(labels) }
        }
    }

    /// On-device body detection (Vision). Returns the largest upper body, top-left normalized, or nil.
    static func detectPerson(_ pb: CVPixelBuffer) -> (x: Double, y: Double, w: Double, h: Double)? {
        let r = VNDetectHumanRectanglesRequest()
        r.upperBodyOnly = true
        let h = VNImageRequestHandler(cvPixelBuffer: pb, options: [:])
        guard (try? h.perform([r])) != nil, let best = (r.results ?? []).max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height }),
              best.confidence > 0.3 else { return nil }
        let b = best.boundingBox
        return (Double(b.minX), Double(1 - b.maxY), Double(b.width), Double(b.height))
    }

    // MARK: M09 studio recording (render queue owns `recording`)
    private var recording: StudioRecording?
    private var lastDiskCheck: CFTimeInterval = 0
    var onRecordingStopped: ((String) -> Void)?
    func startRecording(_ r: StudioRecording) { q.async { self.recording = r } }
    func stopRecording(_ done: @escaping (String) -> Void) {
        q.async {
            guard let r = self.recording else { return }
            self.recording = nil
            r.finish { _, msg in DispatchQueue.main.async { done(msg) } }
        }
    }
    func setInspect(_ id: String?) { q.async { self.inspectID = id } }

    func setPrivacy(_ on: Bool) {
        q.async {
            self.privacy = on
            self.lastTruthTime = 0                                   // report the change at once
        }
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(MixGeometry.fps), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    func stop() {
        timer?.cancel(); timer = nil
        sources.values.forEach { $0.stop() }
        sources = [:]
        q.sync { self.sink.disconnect() }
    }

    func ensure(_ s: MixerSource) {
        guard sources[s.id] == nil else { return }
        sources[s.id] = s
        s.start()
        sync()
    }

    /// Q18: replace one input in place. Its last good frame is kept (held, marked stale) until the new one delivers.
    func restart(_ s: MixerSource) {
        sources[s.id]?.stop()
        sources[s.id] = s
        s.start()
        sync()
    }

    func drop(_ id: String) {
        sources[id]?.stop()
        sources[id] = nil
        sync()
    }

    func setOutputEnabled(_ enabled: Bool) {
        q.async {
            guard self.outputEnabled != enabled else { return }
            self.outputEnabled = enabled
            self.lastSceneEnqueue = nil
            self.lastSinkTry = .distantPast
            if !enabled {
                self.sink.disconnect()
                let message = "Zoom output is paused"
                Status.emit(["event": "mixer-output", "connected": false, "error": message])
                DispatchQueue.main.async { self.onOutput?(nil, message) }
            }
        }
    }

    func setStudio(_ state: StudioModeState, take: Bool = false) {
        q.async {
            let now = CACurrentMediaTime()
            let ids = state.liveScene.visibleSlots().compactMap { slot in
                state.liveScene.look(slot).hidden ? nil : state.liveScene.slots[slot]
            }
            if ids != self.liveIDs { self.lastSceneEnqueue = nil }
            self.liveIDs = ids
            self.liveBRB = state.liveScene.overlays?.brbCard?.enabled == true
            self.lastTruthTime = 0
            self.engine.setScene(state.liveScene, now: now, take: take)
            self.lastStudio = state
            self.updatePreviewEngine(now: now)
        }
    }

    /// The preview shows: a compare override, else the Studio draft, else the live picture (no second render).
    private func updatePreviewEngine(now: CFTimeInterval) {
        let wanted: MixScene? = previewOverride ?? ((lastStudio?.enabled ?? false) ? lastStudio?.draftScene : nil)
        if var scene = wanted {
            let draftEngine = self.draftEngine ?? MixerEngine()
            scene.transition = .cut
            draftEngine.setScene(scene, now: now)
            self.draftEngine = draftEngine
        } else {
            self.draftEngine = nil
        }
    }

    func matchColor(target: CVPixelBuffer, look: TileLook, reference: CVPixelBuffer, referenceLook: TileLook,
                    completion: @escaping (TileLook?) -> Void) {
        q.async {
            let result = self.engine.matchColor(target: target, look: look, reference: reference, referenceLook: referenceLook)
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func sync() {
        let snap = sources.mapValues { ($0.frame, $0.fills) }
        q.async {
            self.snapshot = snap
            self.lastGood = self.lastGood.filter { snap[$0.key] != nil }
        }
    }

    private func reportTruth(now: CFTimeInterval) {
        lastTruthTime = now
        var i = OutputInputs()
        i.outputEnabled = outputEnabled
        i.sinkConnected = sink.isConnected
        i.sinkError = sink.lastError
        i.deviceName = sink.deviceName
        i.privacy = privacy
        i.breakCard = liveBRB
        i.liveSources = liveIDs
        i.needsCameraPermission = liveIDs.contains { $0.hasPrefix("mac-cam:") }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: i.cameraPermission = .granted
        case .denied, .restricted: i.cameraPermission = .denied
        case .notDetermined: i.cameraPermission = .notDetermined
        @unknown default: i.cameraPermission = .unknown
        }
        var ages: [String: Double] = [:]
        for (id, g) in lastGood { ages[id] = max(0, now - g.time) }
        i.sourceAges = ages
        i.lastSentAge = lastSentTime.map { now - $0 }
        i.fallbackCard = coveringStopped
        i.rehearsal = rehearsal
        let truth = OutputTruth.evaluate(i)
        if truth != lastTruth {
            lastTruth = truth
            Status.emit(["event": "mixer-truth", "state": truth.state.rawValue, "kind": truth.kind.rawValue, "text": truth.text,
                         "stale": truth.staleSources, "privacy": privacy])
        }
        DispatchQueue.main.async { self.onTruth?(truth, ages) }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        var holding: Set<String> = []
        var frames: [String: (CVPixelBuffer, Bool)] = [:]
        for (id, entry) in snapshot {
            if let sample = entry.0.latest() {
                lastGood[id] = (sample.buffer, id == "screen" ? now : sample.time)
            }
            guard let last = lastGood[id] else { continue }
            let health = SourceHealth.at(now, lastFrame: last.time)
            if health == .offline {
                lastGood[id] = nil
                continue
            }
            if health != .live { holding.insert(id) }
            frames[id] = (last.buffer, entry.1)
        }
        // In Low Load, keep the current crop but do not run additional Vision detections.
        stepFraming(now: now, scene: engine.scene, detectionEnabled: !lowLoad)
        if outputEnabled && !sink.isConnected && Date().timeIntervalSince(lastSinkTry) > 3 {
            lastSinkTry = Date()
            let ok = sink.connect()
            let name = sink.deviceName, err = sink.lastError
            Status.emit(["event": "mixer-output", "connected": ok, "device": name ?? "", "error": err])
            DispatchQueue.main.async { self.onOutput?(name, err) }
        }
        var ages: [String: Double] = [:]
        for (id, g) in lastGood { ages[id] = max(0, now - g.time) }
        let decision = safety.update(now: now, live: liveIDs, ages: ages, privacy: privacy,
                                     rehearsal: rehearsal, breakCard: liveBRB)
        coveringStopped = decision.picture == .reconnecting
        // A privacy or reconnecting frame must never degrade to camera pixels on allocation failure.
        // A failed camera composition also gets a slate if one can be allocated.
        let program: CVPixelBuffer?
        var programIsScene = false
        switch decision.picture {
        case .privacy: program = privacyCard
        case .noCamera: program = noCameraCard ?? privacyCard
        case .reconnecting: program = reconnectingCard ?? privacyCard
        case .scene, .breakCard:
            let image = engine.render(engine.compose(now: now, holding: holding) { frames[$0] })
            program = image ?? reconnectingCard ?? privacyCard
            programIsScene = decision.picture == .scene && image != nil
        }
        if outputEnabled {
            let sentBefore = sink.framesSent
            if let program { sink.send(program) }
            else if sink.isConnected { sink.disconnect() }
            if sink.framesSent != sentBefore {
                lastSentTime = now
                if programIsScene { lastSceneEnqueue = now }
            }
        }
        if !programIsScene || !sink.isConnected { lastSceneEnqueue = nil }
        if now - lastTruthTime >= 0.5 { reportTruth(now: now) }
        if var sample = preflight, now - lastPreflightSample >= 0.23 {
            lastPreflightSample = now
            // Require real incoming frames in preflight, even when ScreenCaptureKit is holding a static screen.
            let fresh = liveIDs.filter { id in
                guard let time = snapshot[id]?.0.latest()?.time else { return false }
                return time <= now && now - time <= OutputTruth.freshSeconds
            }
            let observation = LivePreflight.Observation(route: liveIDs, fresh: fresh,
                                                        connected: outputEnabled && sink.isConnected,
                                                        hasRecentProgramEnqueue: lastSceneEnqueue.map { now - $0 <= 0.5 } ?? false)
            if let result = sample.model.sample(at: now, observation) {
                preflight = nil
                let complete = sample.update
                DispatchQueue.main.async { complete(result) }
            } else {
                preflight = sample
            }
        }
        if let rec = recording {
            // Mirror the exact selected picture role into the program recording.
            if let program { rec.program(program, now: now) }
            for id in rec.feeds { if let g = lastGood[id] { rec.feed(id, g.buffer, frameTime: g.time, now: now) } }
            if now - lastDiskCheck > 5 {
                lastDiskCheck = now
                if DiskAdmission.shouldStop(freeBytes: ClipRecorder.freeBytes()) {
                    recording = nil
                    rec.finish { _, msg in DispatchQueue.main.async { self.onRecordingStopped?("The disk is almost full, so recording stopped. " + msg) } }
                }
            }
        }
        frameNo += 1
        let auxiliaryEvery = lowLoad ? 6 : 2
        if frameNo % auxiliaryEvery == 1 {
            if programWanted, let program {
                DispatchQueue.main.async { self.onProgram?(program) }
            }
            if let id = inspectID, let g = lastGood[id] {
                let b = g.buffer
                DispatchQueue.main.async { self.onInspect?(b) }
            }
        }
        if frameNo % auxiliaryEvery == 0 {
            let preview: CVPixelBuffer
            if let draftEngine {
                guard let draft = draftEngine.render(draftEngine.compose(now: now, holding: holding) { frames[$0] }) else { return }
                preview = draft
            } else {
                if programIsScene, let program { preview = program }
                else {
                    guard let editing = engine.render(engine.compose(now: now, holding: holding) { frames[$0] }) else { return }
                    preview = editing
                }
            }
            let heldSources = holding
            DispatchQueue.main.async { self.onPreview?(preview, heldSources) }
        }
    }
}

/// What can go in a slot (started only while a slot uses it).
struct MixerChoice {
    let id: String
    let label: String
    let make: () -> MixerSource
}

final class MixerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow?
    private let mixer = MixerController()
    private var studio = StudioModeState()
    private var zoomOutput = true
    private var bridge: MixerBridge?
    private var scene: MixScene {
        get { studio.draftScene }
        set { studio.edit(newValue) }
    }
    private let studioBadge = NSTextField(labelWithString: "LIVE")
    private let studioToggle = NSButton(checkboxWithTitle: "Studio Mode", target: nil, action: nil)
    private let goLiveButton = NSButton(title: "Go Live", target: nil, action: nil)
    private let draftPreviewButton = NSButton(title: "Start Draft Preview", target: nil, action: nil)
    private var explicitlyStartedDraftSources = Set<String>()

    private let discardButton = NSButton(title: "Discard Draft", target: nil, action: nil)
    private let preview = MixerPreviewView()
    private let pictureClip = CALayer()
    private let pictureLayer = CALayer()
    /// C05 / Q30: sources under the preview.
    private let tray = SourceTray(frame: .zero)
    /// Named placeholders. Only the selected draft is rendered; cards never start parallel previews.
    private let sceneStrip = NSStackView()
    private let sceneShelf = NSScrollView()
    private let emptyShelf = NSTextField(labelWithString: "No saved scenes yet. Use Scenes › Save Current Scene As.")
    private var shelfSelection: String?
    private let controlsGrip = MixerControlsGrip(frame: .zero)
    private var desiredControlsHeight: NSLayoutConstraint?
    private static let controlsHeightKey = "mixerControlsHeightV1"
    /// M02: program view beside the draft preview in the Director workspace.
    private let programView = NSView()
    private let programLabel = NSTextField(labelWithString: "PROGRAM · what the call sees")
    private var fullWidthPreview: NSLayoutConstraint?
    private var directorConstraints: [NSLayoutConstraint] = []
    private let overlay = MixerEditOverlay()
    private let flipButton = NSButton(title: "Flip diagonal ⇄", target: nil, action: nil)
    private let resetButton = NSButton(title: "Reset layout", target: nil, action: nil)
    private let receivingLabel = NSTextField(wrappingLabelWithString: "")
    /// v8.5: started by DexCast without a window; a preset ("single:NAME") overrides the scene until the window opens.
    var headless = false
    var preset: String?
    private var presetActive = false
    private let layoutPicker = NSPopUpButton(frame: .zero, pullsDown: false)     // v8.4: ten layouts
    private let cornerPicker = NSSegmentedControl(labels: PipCorner.allCases.map { $0.label }, trackingMode: .selectOne, target: nil, action: nil)
    private var framingPopups: [NSPopUpButton] = []
    private let transitionPicker = NSSegmentedControl(labels: ["Cut", "Fade"], trackingMode: .selectOne, target: nil, action: nil)
    private static let slotNames = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
    private let programPicker = NSSegmentedControl(labels: MixerAppDelegate.slotNames, trackingMode: .selectOne, target: nil, action: nil)
    private var slotPopups: [NSPopUpButton] = []
    /// v8.9: rows of slot pickers; rows a layout can't use are hidden.
    private var slotRows: [NSStackView] = []
    private let outputLabel = NSTextField(wrappingLabelWithString: "Looking for the virtual camera…")
    private let sourcesLabel = NSTextField(wrappingLabelWithString: "")
    private var choices: [MixerChoice] = []
    private var androids: [String: AndroidCameraSource] = [:]
    private var discovered: Set<String> = []
    private var browser: NWBrowser?
    private var statusTimer: Timer?
    /// v8.8: "Adjust this feed" panel (colour + transform), opened from a tile's ⋯ menu.
    let lookPanel = LookPanelController()
    /// Q03: separate undo for the live scene and the Studio Mode draft. The Edit menu's Undo / Redo reach these
    /// through windowWillReturnUndoManager, so undo in a draft never changes what is on air.
    let liveUndo = UndoManager(), draftUndo = UndoManager()
    private var committedScene = MixScene()
    private var undoReady = false
    private var restoringUndo = false
    private var lastNudge: (slot: Int, at: Date)?
    /// Q08: a compact toolbar beside the selected tile (an editor control, never part of the output picture).
    private let tileToolbar = NSStackView()
    private let sizeControl = NSSegmentedControl(labels: ["Small", "Medium", "Large"], trackingMode: .momentary, target: nil, action: nil)
    private let lockButton = NSButton(title: "Lock", target: nil, action: nil)
    private let hideButton = NSButton(title: "Hide", target: nil, action: nil)
    private let positionButton = NSButton(title: "Position…", target: nil, action: nil)
    private let moreButton = NSButton(title: "More…", target: nil, action: nil)

    /// Q19: privacy card on air. Survives a relaunch (no surprise resume); only an explicit action turns it off.
    private var privacyOn = UserDefaults.standard.bool(forKey: "mixerPrivacy")
    private let privacyButton = NSButton(title: "Privacy", target: nil, action: nil)
    private var privacyItem: NSMenuItem?
    /// C04: what the call can actually receive right now (fresh frames, stale, paused…).
    private let truthLabel = NSTextField(wrappingLabelWithString: "Checking the output…")
    /// C21: one targeted fix for the current problem (hidden when there is nothing to fix).
    private let fixButton = NSButton(title: "Fix", target: nil, action: nil)
    private var currentFix: RecoveryAdvice.Fix?
    private var lastTruth: OutputTruth?
    private var lastAges: [String: Double] = [:]
    private let readinessButton = NSButton(title: "5-second preflight", target: nil, action: nil)
    /// C15: atomic, versioned scene snapshot with the previous good copy kept; UserDefaults stays as a legacy copy.
    private let sceneStore = SnapshotStore<MixScene>(url: MixerAppDelegate.supportURL("mixer-scene.json"), schema: 1)
    private let runMarker = RunMarker(url: MixerAppDelegate.supportURL("mixer-running"))
    /// M01 / Q31: named scenes, kept atomically with a previous good copy.
    private let libraryStore = SnapshotStore<SceneLibrary>(url: MixerAppDelegate.supportURL("scene-library.json"), schema: 1)
    private lazy var library: SceneLibrary = libraryStore.load().value ?? SceneLibrary()
    /// Q28: reusable looks.
    private let lookPresetStore = SnapshotStore<LookPresetLibrary>(url: MixerAppDelegate.supportURL("look-presets.json"), schema: 1)
    private lazy var lookPresets: LookPresetLibrary = lookPresetStore.load().value ?? LookPresetLibrary()
    /// M04 / Q11 / Q12: nicknames and favorites by stable source id (the Bonjour name, never the IP).
    private let deviceStore = SnapshotStore<DeviceRegistry>(url: MixerAppDelegate.supportURL("devices.json"), schema: 1)
    private lazy var devices: DeviceRegistry = deviceStore.load().value ?? DeviceRegistry()
    /// Q13: controls collapsed, preview maximized.
    private var controlsScroll: NSScrollView?
    private var scrollConstraints: [NSLayoutConstraint] = []
    private lazy var compactConstraint: NSLayoutConstraint? = controlsScroll?.heightAnchor.constraint(equalToConstant: 0)
    private var palette: CommandPalette?
    private var directorOn = false
    private var rehearsing: (scene: MixScene, studioWasOn: Bool)?
    private var simulated: [SimulatedSource] = []
    private var comparing: (slot: Int, after: TileLook, before: TileLook, showingBefore: Bool, label: String)?
    private var comparePanel: NSPanel?
    private var shortcuts = ShortcutMap()
    private var shortcutDefaults: [String: KeyCombo?] = [:]
    private var shortcutEditor: ShortcutEditor?
    private var studioRecording: StudioRecording?
    private var lastDeckAck: String?
    private var autoFraming: [String: (FramingTracker.Sensitivity, Bool)] = [:]
    /// M07: adaptive quality for network cameras. Pins are the user's manual override per camera.
    private var feedPlanner: FeedPlanner = {
        var p = FeedPlanner()
        for (k, v) in UserDefaults.standard.dictionary(forKey: "feedPins") as? [String: Int] ?? [:] { p.pinned[k] = FeedTier(rawValue: v) }
        return p
    }()
    private var framingLabels: [String: String] = [:]
    private var recordingTimer: Timer?
    private var programMonitor: FrameWindow?
    private var inspector: FrameWindow?
    /// Q10: copied look (this session only).
    private var lookClip: LookClipboard?
    /// Q33: the live scene before the last scene switch.
    private var recall = SceneRecall()
    private var wasInterrupted = false
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")

    static func supportURL(_ name: String) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("DexCast", isDirectory: true).appendingPathComponent(name)
    }

    /// The last committed scene: the snapshot file first, then the previous good copy, then the 0.9 UserDefaults copy.
    private func loadSavedScene() -> MixScene? {
        let r = sceneStore.load()
        if let v = r.value {
            if r.source == .previous { Status.emit(["event": "mixer-scene-recovered", "from": "previous", "moved": r.movedCorrupt?.lastPathComponent ?? ""]) }
            return v.forFacadePersistence()
        }
        if let d = UserDefaults.standard.data(forKey: Self.sceneKey), let s = try? JSONDecoder().decode(MixScene.self, from: d) { return s.forFacadePersistence() }
        return nil
    }

    private func saveScene(_ scene: MixScene) {
        let s = scene.forFacadePersistence()
        do { try sceneStore.save(s) } catch { Status.emit(["event": "mixer-scene-save-failed", "error": error.localizedDescription]) }
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.sceneKey) }   // older builds still read it
    }

    private static let sceneKey = "mixerScene"
    private static let androidKey = "mixerAndroidCameras"

    func applicationDidFinishLaunching(_ notification: Notification) {
        wasInterrupted = runMarker.wasInterrupted
        runMarker.started()
        if let s = loadSavedScene() { scene = s }
        if let p = preset, p.hasPrefix("single:") {
            let name = String(p.dropFirst("single:".count))
            var list = savedAndroid()
            if !list.contains(name) { list.append(name); UserDefaults.standard.set(list, forKey: Self.androidKey) }
        }
        restoreSafeGuides()
        shortcuts = loadShortcuts()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.recoverAfterWake()
        }
        mixer.setLowLoad(UserDefaults.standard.bool(forKey: "mixerLowLoad"))
        NSApp.mainMenu = makeMainMenu()
        applyShortcuts()
        refreshScenesMenu()
        watchMenuTracking()
        if !headless { buildWindow() }
        browseAndroid()
        rebuildChoices()
        if scene.usedSources.isEmpty { defaultScene() }
        // v8.4: every phone/tablet added to the mixer gets a slot (0.8.3.2 and older dropped the first one
        // when a second was added); two or more cameras on Single switch to Side by side.
        if !UserDefaults.standard.bool(forKey: "mixerSlotsFixed084") {
            for ch in choices where ch.id.hasPrefix("android:") { scene.add(ch.id) }
            UserDefaults.standard.set(true, forKey: "mixerSlotsFixed084")
        }
        if let p = preset, p.hasPrefix("single:") {
            let name = String(p.dropFirst("single:".count))
            var s = MixScene(); s.layout = .single; s.transition = scene.transition
            s.slots[0] = (androids[name] ?? makeAndroid(name)).id
            scene = s
            presetActive = true
        }
        applyScene(save: false)
        mixer.onPreview = { [weak self] pb, holding in
            guard let self = self, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            self.pictureLayer.contents = surface
            CATransaction.commit()
            self.overlay.holdingSources = holding
        }
        mixer.onProgram = { [weak self] pb in
            self?.programMonitor?.show(pb)
            if let self = self, self.directorOn, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() { self.programView.layer?.contents = surface }
        }
        mixer.onInspect = { [weak self] pb in self?.inspector?.show(pb) }
        mixer.onOutput = { [weak self] name, err in self?.showOutput(name, err) }
        mixer.onRecordingStopped = { [weak self] msg in self?.recordingEnded(msg) }
        mixer.onFraming = { [weak self] labels in self?.framingLabels = labels; self?.updateFramingBadges() }
        mixer.onTruth = { [weak self] truth, ages in self?.showTruth(truth, ages: ages) }
        mixer.setPrivacy(privacyOn)
        mixer.start()
        if wasInterrupted {
            Status.emit(["event": "mixer-recovered-after-interruption"])
            showNotice("The mixer stopped unexpectedly last time. Your last saved scene is back.")
        }
        if privacyOn { showNotice("Privacy is still on from last time. The call sees a plain card until you turn it off.") }
        bridge = try? MixerBridge { [weak self] command in
            guard let self else { return MixerState(available: false) }
            if let command { self.handleMixerCommand(command) }
            return self.currentMixerState()
        }
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshSources()
            self?.planFeeds()
            self?.refreshMic()
            // Started by DexCast and DexCast is gone: stop (unless the user is working in the window).
            if self?.headless == true, getppid() == 1, self?.window?.isVisible != true { NSApp.terminate(nil) }
        }
        Status.emit(["event": "mixer-window", "open": !headless])
        if !headless { NSApp.activate(ignoringOtherApps: true) }
    }

    /// v8.5: closing the window keeps the mix running for Zoom; DexCast reopens it (SIGUSR1) with "Open Webcam Mixer".
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func windowWillClose(_ notification: Notification) {
        cancelPrivateClapTest()
        NSApp.setActivationPolicy(.accessory)
        Status.emit(["event": "mixer-window", "open": false])
    }

    /// Opens (or brings back) the window. A one-camera preset gives way to the saved mix the user arranges here.
    func showWindow() {
        guard UIGuard.check("showWindow") else { return }
        if presetActive {
            presetActive = false
            scene = MixScene()
            if let s = loadSavedScene() { scene = s }
            if scene.usedSources.isEmpty { defaultScene() }
        }
        NSApp.setActivationPolicy(.regular)
        if window == nil { buildWindow(); rebuildChoices() }
        applyScene(save: false)
        fitWindowToScreen()
        window?.makeKeyAndOrderFront(nil)
        layoutPicture()
        DispatchQueue.main.async { [weak self] in self?.layoutPicture() }
        NSApp.activate(ignoringOtherApps: true)
        Status.emit(["event": "mixer-window", "open": true])
    }
    func applicationWillTerminate(_ notification: Notification) {
        bridge = nil
        mixer.stop()
        browser?.cancel()
        runMarker.stoppedCleanly()
    }

    private func currentMixerState() -> MixerState {
        let slots = scene.slots.indices.compactMap { slot -> MixerState.Slot? in
            guard let id = scene.slots[slot] else { return nil }
            let name = sourceTitle(id, choices.first { $0.id == id }?.label ?? id)
            return MixerState.Slot(index: slot, name: name, hidden: scene.look(slot).hidden)
        }
        // M06: pinned scenes first, then the rest, so the deck's buttons stay in a stable order.
        let ordered = library.scenes.filter { $0.pinned == true } + library.scenes.filter { $0.pinned != true }
        let refs = ordered.prefix(MixerState.maxScenes).map { MixerState.SceneRef(id: $0.id, name: $0.name) }
        let live = library.scenes.first { $0.scene == studio.liveScene }?.id
        return MixerState(available: true, layout: scene.layout.rawValue, program: scene.program,
                          slots: slots, zoomOutput: zoomOutput, preview: studio.enabled,
                          privacy: privacyOn, output: lastTruth?.text, outputKind: lastTruth?.kind.rawValue,
                          scenes: Array(refs), liveScene: live, recording: studioRecording != nil, ack: lastDeckAck)
    }

    private func handleMixerCommand(_ command: MixerCommand) {
        defer { if let id = command.id, id.count <= 64 { lastDeckAck = id } }
        if command.action == "recallScene", command.isValid, let id = command.scene {
            guard let sc = library.scenes.first(where: { $0.id == id }) else { return }
            library.markApplied(id); saveLibrary()
            switchScene(to: sc.scene, name: sc.name)      // in Studio Mode this changes the draft only
            Status.emit(["event": "deck-scene", "scene": sc.name])
            return
        }
        if command.action == "addMarker", command.isValid {
            placeStudioMarker(command.name)
            return
        }
        if command.action == "setPrivacy", let enabled = command.enabled {
            setPrivacy(enabled)
            return
        }
        if command.action == "setZoomOutput", let enabled = command.enabled {
            setZoomOutput(enabled)
            return
        }
        var next = scene
        guard command.apply(to: &next) else { return }
        scene = next
        applyScene()
        lookPanel.refreshIfShowing()
    }

    private func setZoomOutput(_ enabled: Bool) {
        zoomOutput = enabled
        mixer.setOutputEnabled(enabled)
        zoomOutputItem?.title = enabled ? "Pause Zoom output" : "Resume Zoom output"
        updateStudioControls()
    }

    private var zoomOutputItem: NSMenuItem?
    private var brbItem: NSMenuItem?

    @objc private func editOverlays() {
        guard let window else { return }
        OverlaySheet().show(in: window, overlays: scene.overlays) { [weak self] value in
            guard let self else { return }
            var overlays = value
            overlays.brbCard?.enabled = self.scene.overlays?.brbCard?.enabled
            overlays.facade = self.scene.overlays?.facade
            self.scene.overlays = overlays
            self.applyScene()
        }
    }

    @objc private func editFacade() {
        guard let window else { return }
        FacadeSheet().show(in: window, settings: scene.overlays?.facade, isDraft: studio.enabled) { [weak self] settings in
            guard let self else { return }
            var overlays = self.scene.overlays ?? MixOverlays()
            overlays.facade = settings
            self.scene.overlays = overlays
            self.applyScene()
        }
    }

    @objc private func advanceFacade() {
        guard var overlays = scene.overlays, var facade = overlays.facade, facade.enabled else { return }
        facade.advance()
        overlays.facade = facade
        scene.overlays = overlays
        applyScene()
    }

    @objc private func pauseFacade() {
        guard var overlays = scene.overlays, var facade = overlays.facade, facade.enabled else { return }
        facade.paused.toggle()
        overlays.facade = facade
        scene.overlays = overlays
        applyScene()
    }

    @objc private func hideFacadeNow() {
        studio.hideFacade()
        applyScene(recordUndo: false)
        showNotice("Dex Facade hidden from live output and draft.")
    }

    @objc private func toggleBRB() {
        studio.setBRB(studio.liveScene.overlays?.brbCard?.enabled != true)
        applyScene()
    }
    @objc private func toggleZoomOutput() { setZoomOutput(!zoomOutput) }

    // MARK: window

    /// v8.6: a normal resizable window. The preview scales (aspect-fit) to whatever room the window has, the controls
    /// sit in a scroll view under it, and nothing has a fixed size that could pin the window (0.8.5 forced a 960 px
    /// preview plus a stack of controls, so the window couldn't shrink or be dragged to fit the screen).
    private func buildWindow() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        self.window = window
        window.isReleasedWhenClosed = false
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        window.title = ver.map { "DexCast Webcam Mixer \($0)" } ?? "DexCast Webcam Mixer"
        window.delegate = self
        window.minSize = NSSize(width: MixWindowFit.minW, height: MixWindowFit.minH)
        window.collectionBehavior.insert(.moveToActiveSpace)

        let container = NSView()
        window.contentView = container

        // The controls (scrollable, so every one stays reachable at small sizes).
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 10, left: 14, bottom: 14, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        flipButton.target = self; flipButton.action = #selector(flipDiagonal)
        resetButton.target = self; resetButton.action = #selector(resetLayout)
        // v8.9: three short lines instead of one 64-word paragraph (easier to scan; same facts).
        let hint = NSTextField(wrappingLabelWithString: """
        • Drag the grip to move the tile. Drag the picture to frame it.
        • Drag a tile's edges to resize it. Scroll or pinch to zoom. Double-click to reset.
        • Click a tile for its toolbar. Arrow keys nudge it. Click ⋯ or right-click for its menu.
        • Keyboard: ⌘1 … ⌘0 pick a layout, ⌘] picks the next tile, ⌘Z undoes, ⇧⌘K finds any command.
        """)
        hint.font = .systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 700
        hint.setAccessibilityLabel("How to use the preview")

        layoutPicker.addItems(withTitles: MixLayout.allCases.map { $0.label })
        layoutPicker.target = self; layoutPicker.action = #selector(layoutChanged)
        cornerPicker.target = self; cornerPicker.action = #selector(cornerChanged)
        transitionPicker.target = self; transitionPicker.action = #selector(transitionChanged)
        programPicker.target = self; programPicker.action = #selector(programChanged)
        // v8.9: the layout row comes first (the main choice); the layout's own buttons sit right under it.
        root.addArrangedSubview(row([label("Layout"), layoutPicker, label("Corner (PiP)"), cornerPicker, label("Switch"), transitionPicker]))
        root.addArrangedSubview(row([flipButton, resetButton]))
        root.addArrangedSubview(row([label("Main / on air"), programPicker]))
        root.addArrangedSubview(hint)
        layoutPicker.setAccessibilityLabel("Layout"); layoutPicker.toolTip = "Pick one of the ten layouts (⌘1 … ⌘9, ⌘0)"
        cornerPicker.setAccessibilityLabel("Picture-in-picture corner")
        for (k, name) in ["top left", "top right", "bottom left", "bottom right"].enumerated() where k < cornerPicker.segmentCount {
            cornerPicker.setToolTip("Small windows in the \(name) corner", forSegment: k)
        }
        transitionPicker.setAccessibilityLabel("Switch style"); transitionPicker.toolTip = "Cut switches at once; Fade blends"
        programPicker.setAccessibilityLabel("Main tile, on air"); programPicker.toolTip = "Which tile is the big one"
        flipButton.toolTip = "Turn the diagonal line the other way (/ or \\)"
        resetButton.toolTip = "Put the split lines and small windows back where they started"

        // Nine slots (A–I) in three rows; each has Auto / Fill / Fit framing (Fit = whole picture, bars if needed).
        for rowStart in stride(from: 0, to: MixScene.slotCount, by: 3) {
            var slotViews: [NSView] = []
            for i in rowStart..<(rowStart + 3) {
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                p.tag = i
                p.target = self; p.action = #selector(slotChanged(_:))
                p.widthAnchor.constraint(equalToConstant: 170).isActive = true
                p.setAccessibilityLabel("Tile \(Self.slotNames[i]) camera"); p.toolTip = "Camera in tile \(Self.slotNames[i])"
                slotPopups.append(p)
                let f = NSPopUpButton(frame: .zero, pullsDown: false)
                f.addItems(withTitles: ["Auto", "Fill", "Fit"])
                f.tag = i
                f.setAccessibilityLabel("Tile \(Self.slotNames[i]) framing")
                f.toolTip = "Auto picks for you · Fill crops the edges · Fit shows the whole picture"
                f.target = self; f.action = #selector(framingChanged(_:))
                framingPopups.append(f)
                slotViews += [label(Self.slotNames[i]), p, f]
            }
            let r = row(slotViews)
            slotRows.append(r)
            root.addArrangedSubview(r)
        }

        let add = NSButton(title: "Add Android camera…", target: self, action: #selector(addAndroid(_:)))
        let flip = NSButton(title: "Flip Android camera (front/back)", target: self, action: #selector(flipAndroid(_:)))
        let refresh = NSButton(title: "Refresh cameras", target: self, action: #selector(refreshChoices))
        add.toolTip = "Add a phone or tablet that has DexCast → Camera running"
        flip.toolTip = "Switch the phone or tablet between its front and back camera"
        refresh.toolTip = "Look again for cameras plugged in or turned on"
        root.addArrangedSubview(row([add, flip, refresh]))

        outputLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        outputLabel.preferredMaxLayoutWidth = 700
        // v8.10: per-camera status sits right under the preview (one line, colored dots), not at the bottom of the scroll.
        sourcesLabel.font = .systemFont(ofSize: 12)
        sourcesLabel.textColor = .secondaryLabelColor
        sourcesLabel.lineBreakMode = .byTruncatingTail
        sourcesLabel.maximumNumberOfLines = 1
        sourcesLabel.cell?.wraps = false
        sourcesLabel.translatesAutoresizingMaskIntoConstraints = false
        sourcesLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourcesLabel.setAccessibilityLabel("Camera status")
        root.addArrangedSubview(outputLabel)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentView = FlippedClipView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.documentView = root
        root.topAnchor.constraint(equalTo: scroll.contentView.topAnchor).isActive = true
        root.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor).isActive = true

        // "What Zoom gets" bar (always visible) and the preview.
        receivingLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        receivingLabel.lineBreakMode = .byTruncatingTail
        receivingLabel.maximumNumberOfLines = 1
        receivingLabel.translatesAutoresizingMaskIntoConstraints = false
        receivingLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.layer?.contentsGravity = .resizeAspect          // same fit MixViewMap uses for mouse positions
        // Q21: the picture sits in a clipped sublayer so the editor can magnify it; geometry follows MixViewMap.
        pictureClip.masksToBounds = true
        pictureLayer.contentsGravity = .resize
        // 0.9.2: these are plain CALayers (not view-backing layers), so Core Animation animates every change by
        // default: each new frame cross-faded for 0.25 s and the first real layout swooped out of a 1-point box.
        pictureClip.actions = MixerPreviewView.noAnimations
        pictureLayer.actions = MixerPreviewView.noAnimations
        pictureClip.addSublayer(pictureLayer)
        preview.layer?.addSublayer(pictureClip)
        // 0.9.2: lay the picture out after the preview AND its subviews have their final size (layout()), not from
        // the frame-change notification alone, which fires before Auto Layout sizes the overlay.
        preview.onLayout = { [weak self] in self?.layoutPictureLayers() }   // layers only: no view frames inside layout()
        preview.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: preview, queue: .main) { [weak self] _ in
            DispatchQueue.main.async { self?.layoutPicture() }
        }
        overlay.onEditorZoom = { [weak self] _ in self?.layoutPicture() }
        preview.translatesAutoresizingMaskIntoConstraints = false
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.setAccessibilityElement(true)
        overlay.setAccessibilityRole(.group)
        overlay.setAccessibilityLabel("Mixer preview. Drag the grip to move a tile. Right-click a tile for its menu.")
        overlay.scene = { [weak self] in self?.scene ?? MixScene() }
        overlay.onChange = { [weak self] s, done in self?.dragged(s, done: done) }
        overlay.onMenu = { [weak self] slot, point in self?.showTileMenu(slot: slot, at: point) }
        overlay.onZoom = { [weak self] slot, f, x, y, done in self?.zoomTile(slot: slot, factor: f, x: x, y: y, done: done) }
        overlay.onResetZoom = { [weak self] slot in self?.resetZoom(slot: slot) }
        overlay.sourceSize = { [weak self] slot in self?.sourceSize(slot: slot) }
        overlay.snapPoints = { UserDefaults.standard.object(forKey: MixSnap.tolerancePointsKey) as? Double ?? MixSnap.defaultPoints }
        overlay.onSelect = { [weak self] _ in self?.positionToolbar() }
        overlay.onNudge = { [weak self] slot, dx, dy in self?.nudge(slot: slot, dx: dx, dy: dy) ?? false }
        lookPanel.matchColor = { [weak self] slot in self?.matchColor(slot: slot) }
        lookPanel.canMatchColor = { [weak self] slot in self?.colorReference(for: slot) != nil }
        lookPanel.look = { [weak self] slot in self?.scene.look(slot) ?? TileLook() }
        lookPanel.apply = { [weak self] slot, l in self?.scene.setLook(slot, l); self?.applyScene() }
        lookPanel.onHueAnimation = { [weak self] slot, motion in
            guard let self, self.scene.slots.indices.contains(slot) else { return }
            if !self.studio.enabled { self.toggleStudio() }
            guard self.studio.enabled else { return }
            self.editLook(slot) { $0.hueMotion = motion }
        }
        lookPanel.framing = { [weak self] slot in self?.scene.framing[slot] }
        lookPanel.setFraming = { [weak self] slot, c in
            guard let self = self else { return }
            c.apply(to: &self.scene, slot: slot)
            self.applyScene()
        }
        lookPanel.title = { [weak self] slot in
            guard let self = self else { return "Tile" }
            let id = self.scene.slots[safe: slot] ?? nil
            return "Tile \(Self.slotNames[safe: slot] ?? "?"): " + (id.map { sid in self.sourceTitle(sid, self.choices.first { $0.id == sid }?.label ?? sid) } ?? "empty")
        }
        preview.addSubview(overlay)
        buildTileToolbar()
        preview.addSubview(tileToolbar)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: preview.leadingAnchor), overlay.trailingAnchor.constraint(equalTo: preview.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: preview.topAnchor), overlay.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
        ])

        for (button, action, help) in [
            (studioToggle, #selector(toggleStudio), "Edit a separate preview before putting it on air"),
            (goLiveButton, #selector(goLive), "Send the preview to Zoom using Cut or Fade"),
            (draftPreviewButton, #selector(startDraftPreview), "Start only the selected draft cameras; keep Program unchanged"),
            (discardButton, #selector(discardDraft), "Restore the preview from the live scene"),
        ] {
            button.target = self
            button.action = action
            button.toolTip = help
            button.setAccessibilityLabel(button.title)
            button.font = .systemFont(ofSize: 12)
        }
        goLiveButton.bezelColor = .controlAccentColor
        studioBadge.font = .systemFont(ofSize: 12, weight: .semibold)
        privacyButton.target = self; privacyButton.action = #selector(togglePrivacy)
        privacyButton.font = .systemFont(ofSize: 12, weight: .semibold)
        privacyButton.toolTip = "Hide all cameras from the call at once (⇧⌘P). Shows a plain card."
        readinessButton.target = self; readinessButton.action = #selector(runPreflight)
        readinessButton.font = .systemFont(ofSize: 12)
        readinessButton.toolTip = "Observe fresh feeds and real virtual-camera output for five seconds without changing the scene."
        readinessButton.setAccessibilityLabel("Run five-second video preflight")
        updatePrivacyControls()
        let studioBar = NSStackView(views: [studioBadge, studioToggle, draftPreviewButton, goLiveButton, discardButton, privacyButton, readinessButton])
        studioBar.spacing = 12
        studioBar.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(studioBar)
        container.addSubview(receivingLabel)
        truthLabel.translatesAutoresizingMaskIntoConstraints = false
        truthLabel.setAccessibilityLabel("Output status")
        truthLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noticeLabel.translatesAutoresizingMaskIntoConstraints = false
        noticeLabel.isHidden = noticeLabel.stringValue.isEmpty
        noticeLabel.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(dismissNotice)))
        noticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        container.addSubview(truthLabel)
        fixButton.translatesAutoresizingMaskIntoConstraints = false
        fixButton.bezelStyle = .rounded; fixButton.controlSize = .small
        fixButton.target = self; fixButton.action = #selector(applyFix)
        fixButton.isHidden = true
        container.addSubview(fixButton)
        container.addSubview(noticeLabel)
        micLabel.translatesAutoresizingMaskIntoConstraints = false
        micLabel.isHidden = true
        micLabel.setAccessibilityLabel("Phone or tablet microphone")
        micLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        container.addSubview(micLabel)
        micLevel.translatesAutoresizingMaskIntoConstraints = false
        micLevel.levelIndicatorStyle = .continuousCapacity
        micLevel.minValue = 0
        micLevel.maxValue = 1
        micLevel.warningValue = 0.87
        micLevel.criticalValue = 0.99
        micLevel.isHidden = true
        micLevel.setAccessibilityLabel("Local microphone input level")
        container.addSubview(micLevel)
        container.addSubview(preview)
        container.addSubview(sourcesLabel)
        sceneStrip.orientation = .horizontal
        sceneStrip.alignment = .centerY
        sceneStrip.spacing = 6
        sceneStrip.edgeInsets = NSEdgeInsets(top: 4, left: 3, bottom: 4, right: 5)
        sceneStrip.translatesAutoresizingMaskIntoConstraints = false
        sceneShelf.translatesAutoresizingMaskIntoConstraints = false
        sceneShelf.hasHorizontalScroller = true
        sceneShelf.autohidesScrollers = true
        sceneShelf.drawsBackground = false
        sceneShelf.borderType = .noBorder
        sceneShelf.documentView = sceneStrip
        sceneStrip.leadingAnchor.constraint(equalTo: sceneShelf.contentView.leadingAnchor).isActive = true
        sceneStrip.centerYAnchor.constraint(equalTo: sceneShelf.contentView.centerYAnchor).isActive = true
        sceneShelf.setAccessibilityLabel("Saved scene previews")
        emptyShelf.font = .systemFont(ofSize: 12)
        emptyShelf.textColor = .secondaryLabelColor
        emptyShelf.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sceneShelf)
        container.addSubview(emptyShelf)
        tray.translatesAutoresizingMaskIntoConstraints = false
        tray.onPress = { [weak self] id, view in self?.showTrayMenu(id: id, from: view) }
        container.addSubview(tray)
        programView.wantsLayer = true
        programView.layer?.backgroundColor = NSColor.black.cgColor
        programView.layer?.contentsGravity = .resizeAspect
        programView.translatesAutoresizingMaskIntoConstraints = false
        programView.isHidden = true
        programView.setAccessibilityLabel("Program: what the call sees")
        programLabel.font = .systemFont(ofSize: 12, weight: .bold)
        programLabel.textColor = .systemRed
        programLabel.translatesAutoresizingMaskIntoConstraints = false
        programLabel.isHidden = true
        container.addSubview(programView)
        container.addSubview(programLabel)
        controlsGrip.translatesAutoresizingMaskIntoConstraints = false
        controlsGrip.setAccessibilityElement(true)
        controlsGrip.setAccessibilityRole(.splitter)
        controlsGrip.setAccessibilityLabel("Preview and controls divider")
        controlsGrip.setAccessibilityHelp("Up arrow makes controls larger. Down arrow makes preview larger.")
        controlsGrip.toolTip = "Drag up for larger controls. Drag down for a larger preview."
        controlsGrip.onResize = { [weak self] dy in self?.adjustControlsHeight(dy) }
        container.addSubview(controlsGrip)
        container.addSubview(scroll)
        controlsScroll = scroll
        let v = UserDefaults.standard.object(forKey: Self.controlsHeightKey) as? Double ?? 165
        let prefer = scroll.heightAnchor.constraint(equalToConstant: min(max(v, 90), 410))
        prefer.priority = NSLayoutConstraint.Priority(700)
        desiredControlsHeight = prefer
        let minScroll = scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 90)
        minScroll.priority = NSLayoutConstraint.Priority(850)
        let minPreview = preview.heightAnchor.constraint(greaterThanOrEqualToConstant: 150)
        minPreview.priority = NSLayoutConstraint.Priority(900)
        let minPreviewW = preview.widthAnchor.constraint(greaterThanOrEqualToConstant: 200)
        NSLayoutConstraint.activate([
            receivingLabel.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            receivingLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            receivingLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),
            truthLabel.topAnchor.constraint(equalTo: receivingLabel.bottomAnchor, constant: 3),
            truthLabel.leadingAnchor.constraint(equalTo: receivingLabel.leadingAnchor),
            truthLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -170),
            fixButton.leadingAnchor.constraint(equalTo: truthLabel.trailingAnchor, constant: 8),
            fixButton.firstBaselineAnchor.constraint(equalTo: truthLabel.firstBaselineAnchor),
            noticeLabel.topAnchor.constraint(equalTo: truthLabel.bottomAnchor, constant: 3),
            noticeLabel.leadingAnchor.constraint(equalTo: receivingLabel.leadingAnchor),
            noticeLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),
            micLabel.topAnchor.constraint(equalTo: noticeLabel.bottomAnchor, constant: 2),
            micLabel.leadingAnchor.constraint(equalTo: receivingLabel.leadingAnchor),
            micLabel.trailingAnchor.constraint(lessThanOrEqualTo: micLevel.leadingAnchor, constant: -8),
            micLevel.centerYAnchor.constraint(equalTo: micLabel.centerYAnchor),
            micLevel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            micLevel.widthAnchor.constraint(equalToConstant: 64),
            studioBar.topAnchor.constraint(equalTo: micLabel.bottomAnchor, constant: 6),
            studioBar.leadingAnchor.constraint(equalTo: receivingLabel.leadingAnchor),
            studioBar.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),
            sceneShelf.topAnchor.constraint(equalTo: studioBar.bottomAnchor, constant: 4),
            sceneShelf.leadingAnchor.constraint(equalTo: receivingLabel.leadingAnchor),
            sceneShelf.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            sceneShelf.heightAnchor.constraint(equalToConstant: 50),
            emptyShelf.centerYAnchor.constraint(equalTo: sceneShelf.centerYAnchor),
            emptyShelf.leadingAnchor.constraint(equalTo: sceneShelf.leadingAnchor, constant: 3),
            emptyShelf.trailingAnchor.constraint(lessThanOrEqualTo: sceneShelf.trailingAnchor, constant: -3),
            preview.topAnchor.constraint(equalTo: sceneShelf.bottomAnchor, constant: 4),
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            sourcesLabel.topAnchor.constraint(equalTo: preview.bottomAnchor, constant: 5),
            sourcesLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            sourcesLabel.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -14),
            tray.topAnchor.constraint(equalTo: sourcesLabel.bottomAnchor, constant: 3),
            tray.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            tray.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            controlsGrip.topAnchor.constraint(equalTo: tray.bottomAnchor, constant: 2),
            controlsGrip.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            controlsGrip.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            controlsGrip.heightAnchor.constraint(equalToConstant: 22),
            scroll.topAnchor.constraint(equalTo: controlsGrip.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            prefer, minScroll, minPreview, minPreviewW,
        ])
        scrollConstraints = [prefer, minScroll]
        let full = preview.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10)
        full.isActive = true
        fullWidthPreview = full
        directorConstraints = [
            preview.trailingAnchor.constraint(equalTo: container.centerXAnchor, constant: -4),
            programView.leadingAnchor.constraint(equalTo: container.centerXAnchor, constant: 4),
            programView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            programView.topAnchor.constraint(equalTo: preview.topAnchor),
            programView.bottomAnchor.constraint(equalTo: preview.bottomAnchor),
            programLabel.leadingAnchor.constraint(equalTo: programView.leadingAnchor, constant: 6),
            programLabel.topAnchor.constraint(equalTo: programView.topAnchor, constant: 4),
        ]
        overlay.registerForDraggedTypes([MixerEditOverlay.sourceType])
        overlay.onDropSource = { [weak self] slot, id in self?.dropSource(id, on: slot) }
        overlay.describeDrop = { [weak self] slot, id in self?.describeDrop(id, on: slot) }
        if UserDefaults.standard.bool(forKey: "mixerCompact") { setCompact(true) }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        fitWindowToScreen(first: true)
        if UserDefaults.standard.bool(forKey: "mixerDirector") { directorOn = true; applyDirector() }
        refreshSceneStrip()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in self?.layoutPicture() }
    }

    // MARK: Confidence release — privacy, output truth, readiness, notices (Q19, Q20, C04, C13, C15)

    @objc private func togglePrivacy() { setPrivacy(!privacyOn) }

    /// Acts on the live output at once, in or out of Studio Mode (privacy never waits for Go Live).
    private func setPrivacy(_ on: Bool) {
        guard UIGuard.check("setPrivacy") else { return }
        privacyOn = on
        UserDefaults.standard.set(on, forKey: "mixerPrivacy")
        mixer.setPrivacy(on)
        overlay.cancelGesture()
        updatePrivacyControls()
        Status.emit(["event": "mixer-privacy", "on": on])
        MicRoute.shared.setBlocked(privacy: on, rehearsal: rehearsing != nil)
        let text = on ? "Privacy on. The call sees a plain card and any phone/tablet microphone used here is silenced. Mute your call app's own microphone too."
                      : "Privacy off. Cameras are back on air."
        NSAccessibility.post(element: privacyButton, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        if on { showNotice(text) } else { noticeLabel.isHidden = true }
    }

    private func updatePrivacyControls() {
        privacyButton.title = privacyOn ? "Privacy on — click to show cameras" : "Privacy"
        privacyButton.state = privacyOn ? .on : .off
        privacyButton.contentTintColor = privacyOn ? .white : nil
        privacyButton.bezelColor = privacyOn ? .systemRed : nil
        privacyButton.setAccessibilityLabel(privacyOn ? "Privacy is on. Show cameras" : "Privacy: hide all cameras")
        privacyItem?.state = privacyOn ? .on : .off
    }

    private func showTruth(_ truth: OutputTruth, ages: [String: Double]) {
        lastAges = ages
        updateTallies()
        guard truth != lastTruth else { return }
        lastTruth = truth
        let (symbol, color): (String, NSColor) = {
            switch truth.kind {
            case .live: return ("checkmark.circle.fill", .systemGreen)
            case .waiting: return ("clock.fill", .systemYellow)
            case .paused: return ("pause.circle.fill", .systemOrange)
            case .problem: return ("exclamationmark.triangle.fill", .systemOrange)
            case .off: return ("stop.circle.fill", .secondaryLabelColor)
            }
        }()
        let label = truth.staleSources.reduce(truth.text) { text, id in
            text.replacingOccurrences(of: id, with: sourceTitle(id, choices.first { $0.id == id }?.label ?? id))
        }
        truthLabel.attributedStringValue = Symbols.line(symbol, color, label, font: .systemFont(ofSize: 13, weight: .semibold))
        let advice = RecoveryAdvice.for(truth)
        truthLabel.toolTip = advice.callSees.isEmpty ? nil : advice.callSees
        truthLabel.setAccessibilityValue(advice.callSees.isEmpty ? label : label + ". " + advice.callSees)
        currentFix = advice.fix
        fixButton.title = advice.fixTitle ?? "Fix"
        fixButton.isHidden = advice.fix == nil
        fixButton.toolTip = advice.callSees
    }

    /// C21: fixes only the failed part; healthy cameras and the call keep running.
    @objc private func applyFix() {
        guard let fix = currentFix else { return }
        Status.emit(["event": "mixer-fix", "fix": String(describing: fix)])
        switch fix {
        case .openCameraPrivacySettings:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") { NSWorkspace.shared.open(url) }
        case .reconnect(let ids):
            var done: [String] = []
            for id in ids { if let ch = choices.first(where: { $0.id == id }) { mixer.restart(ch.make()); done.append(sourceTitle(id, ch.label)) } }
            showNotice(done.isEmpty ? "That camera isn't available to reconnect. Check that it's on and nearby." :
                       "Reconnecting \(done.joined(separator: ", ")). The other cameras and the call are not interrupted.")
        case .pickCamera:
            showTileMenu(slot: scene.program, at: NSPoint(x: overlay.bounds.midX, y: overlay.bounds.midY))
        case .resumeOutput:
            setZoomOutput(true)
        case .openVirtualCameraHelp:
            showNotice("One-time setup: install OBS Studio, click Start Virtual Camera once, allow it in System Settings ▸ General ▸ Login Items & Extensions ▸ Camera Extensions, then quit OBS.")
        }
    }

    private var preflightRun: UUID?

    @objc private func runPreflight() {
        guard let window, preflightRun == nil else { return }
        let identity = UUID()
        preflightRun = identity
        readinessButton.isEnabled = false
        showNotice("Checking camera feeds for five seconds. This won’t change what’s on air.")
        mixer.beginPreflight { [weak self, weak window] result in
            guard let self, self.preflightRun == identity else { return }
            self.preflightRun = nil
            self.readinessButton.isEnabled = true
            guard let window, window.isVisible else { return }
            let line: [String] = [
                result.camerasVerified ? "Verified: the selected feeds supplied live frames." :
                    (result.changedRoute ? "Not verified: the selected feeds changed. Run preflight again." :
                     "Not verified: a selected feed was missing or stale. Open Check Readiness for recovery steps."),
                result.outputVerified ? "Verified: the virtual camera accepted live frames from DexCast." :
                    "Not verified: the virtual camera didn’t consistently accept live frames.",
                "Not checked: which camera and microphone your call app is using. Check the call app’s preview and mic meter."
            ]
            Status.emit(["event": "mixer-preflight", "feeds": result.camerasVerified, "output": result.outputVerified, "callApp": "unknown"])
            let alert = NSAlert()
            alert.messageText = result.camerasVerified && result.outputVerified ? "DexCast video verified" : "DexCast needs a check"
            alert.informativeText = line.joined(separator: "\n\n")
            alert.addButton(withTitle: "Done")
            alert.addButton(withTitle: "Check Readiness")
            guard window.attachedSheet == nil else { self.showNotice(line.joined(separator: " ")); return }
            alert.beginSheetModal(for: window) { response in
                if response == .alertSecondButtonReturn {
                    DispatchQueue.main.async { self.checkReadiness() }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 7) { [weak self] in
            guard let self, self.preflightRun == identity else { return }
            self.preflightRun = nil
            self.mixer.cancelPreflight()
            self.readinessButton.isEnabled = true
            self.showNotice("Preflight timed out. No output was verified. Try again.")
        }
    }

    /// Q20 / C13: only what is unresolved, each with its next step. Unknown is shown as unknown, never as ready.
    @objc private func checkReadiness() {
        guard let window = window else { return }
        var i = ReadinessInputs()
        let live = studio.liveScene
        let ids = live.visibleSlots().compactMap { live.look($0).hidden ? nil : live.slots[$0] }
        i.needsCamera = ids.contains { $0.hasPrefix("mac-cam:") }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: i.cameraPermission = .granted
        case .denied, .restricted: i.cameraPermission = .denied
        case .notDetermined: i.cameraPermission = .notDetermined
        @unknown default: i.cameraPermission = .unknown
        }
        i.virtualCameraNames = VirtualCameraSink.deviceNames()
        i.outputEnabled = zoomOutput
        i.sinkConnected = mixer.sink.isConnected
        i.privacy = privacyOn
        i.sceneName = receiving()
        i.sources = ids.map { id in .init(id: id, label: sourceTitle(id, choices.first { $0.id == id }?.label ?? id), age: lastAges[id]) }
        var items = Readiness.evaluate(i)
        // A connected sink is not proof of a successfully enqueued live picture.
        if lastTruth?.state != .sendingFresh,
           let output = items.firstIndex(where: { $0.id == "output" && $0.ok == true }) {
            items[output] = .init(id: "output", title: "Output", ok: false,
                                  detail: "Fresh program frames aren't verified",
                                  fix: "Read the output status, then run 5-second preflight again")
        }
        for idx in items.indices where items[idx].id.hasPrefix("frames:") && items[idx].ok != true {
            let id = String(items[idx].id.dropFirst("frames:".count))
            if let source = mixer.sources[id] {
                let status = source.status
                if status.contains("permission") {
                    items[idx].detail = status
                    items[idx].fix = "Allow the requested permission in System Settings, then reconnect this source"
                } else if status.hasPrefix("couldn't open ") {
                    items[idx].detail = "The Mac couldn't open this camera"
                    items[idx].fix = "Close other apps using this camera, check it is connected, then reconnect it"
                } else if id.hasPrefix("android:") && status == "connected" {
                    items[idx].detail = "Device connected, but no current camera frames"
                    items[idx].fix = "Open DexCast Camera on this device; check its camera permission, then reconnect"
                }
            }
        }
        let open = Readiness.unresolved(items)
        Status.emit(["event": "mixer-readiness", "ready": open.isEmpty, "open": open.map(\.id)])
        let alert = NSAlert()
        if open.isEmpty {
            alert.messageText = "Ready"
            alert.informativeText = "Fresh frames are going to the virtual camera.\nCheck the call app’s camera and microphone before joining."
        } else {
            alert.messageText = open.count == 1 ? "1 thing to fix" : "\(open.count) things to fix"
            alert.informativeText = open.map { item in
                "• \(item.title): \(item.detail)" + (item.fix.map { "\n   \($0)" } ?? "")
            }.joined(separator: "\n")
            if open.contains(where: { $0.id == "camera-permission" }) { alert.addButton(withTitle: "Open Camera Settings") }
        }
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn, open.contains(where: { $0.id == "camera-permission" }),
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// One inline, dismissible notice (no modal alerts during a call).
    private func showNotice(_ text: String) {
        noticeLabel.attributedStringValue = Symbols.line("info.circle.fill", .controlAccentColor, text, font: .systemFont(ofSize: 12, weight: .medium))
        noticeLabel.isHidden = false
        noticeLabel.toolTip = "Click to dismiss"
    }

    @objc private func dismissNotice() { noticeLabel.isHidden = true }

    // MARK: Confidence release — undo, nudge, tile toolbar, exact position (Q03–Q08)

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { studio.enabled ? draftUndo : liveUndo }

    /// Focus loss mid-drag cancels the drag (the scene goes back to how it was before the pointer went down).
    func windowDidResignKey(_ notification: Notification) { overlay.cancelGesture() }

    private func recordUndo(before: MixScene) {
        guard !restoringUndo, before != scene else { return }
        let um = studio.enabled ? draftUndo : liveUndo, draft = studio.enabled
        um.registerUndo(withTarget: self) { $0.restoreForUndo(before, um: um, draft: draft) }
        um.setActionName("Mixer Edit")
    }

    private func restoreForUndo(_ s: MixScene, um: UndoManager, draft: Bool) {
        guard studio.enabled == draft else { return }       // Studio Mode changed since: never touch the other scene
        let current = scene
        um.registerUndo(withTarget: self) { $0.restoreForUndo(current, um: um, draft: draft) }
        um.setActionName("Mixer Edit")
        restoringUndo = true
        // An ordinary scene undo must not re-arm a session the operator has hidden.
        scene = current.overlays?.facade?.enabled == true ? s : s.forFacadePersistence()
        applyScene()
        restoringUndo = false
    }

    /// Arrow keys: 1 px (⇧ 10 px). A burst of presses on one tile is one undo step.
    private func nudge(slot: Int, dx: Double, dy: Double) -> Bool {
        guard !overlay.showsBRB, let i = PipEditor.inset(ofSlot: slot, in: scene) else { return false }
        var s = scene
        guard PipEditor.nudge(&s, inset: i, dxPx: dx, dyPx: dy) else { return false }
        let burst = lastNudge.map { $0.slot == slot && Date().timeIntervalSince($0.at) < 1.0 } ?? false
        lastNudge = (slot, Date())
        scene = s
        applyScene(recordUndo: !burst)
        return true
    }

    private func buildTileToolbar() {
        for (b, action, tip) in [(lockButton, #selector(toolbarLock), "Lock this tile so it can't be moved or reframed"),
                                 (hideButton, #selector(toolbarHide), "Hide or show this feed"),
                                 (positionButton, #selector(toolbarPosition), "Type an exact position and size"),
                                 (moreButton, #selector(toolbarMore), "Camera, color, framing and more for this tile")] {
            b.target = self; b.action = action; b.toolTip = tip; b.font = .systemFont(ofSize: 12)
            b.setAccessibilityHelp(tip)
        }
        sizeControl.target = self
        sizeControl.action = #selector(toolbarSize(_:))
        sizeControl.font = .systemFont(ofSize: 12)
        sizeControl.toolTip = "Picture-in-picture size"
        sizeControl.setAccessibilityLabel("Picture-in-picture size")
        tileToolbar.setViews([sizeControl, lockButton, hideButton, positionButton, moreButton], in: .leading)
        tileToolbar.orientation = .horizontal
        tileToolbar.spacing = 6
        tileToolbar.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        tileToolbar.wantsLayer = true
        tileToolbar.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.94).cgColor
        tileToolbar.layer?.cornerRadius = 8
        tileToolbar.translatesAutoresizingMaskIntoConstraints = true
        tileToolbar.isHidden = true
        tileToolbar.setAccessibilityLabel("Tile toolbar")
    }

    /// Shows the toolbar under the selected tile (above it, or inside its bottom edge, when there is no room).
    private func positionToolbar() {
        guard let slot = overlay.selectedSlot, !overlay.showsBRB,
              let ref = TileAssign.tiles(scene).first(where: { $0.slot == slot }) else { tileToolbar.isHidden = true; return }
        let isInset = PipEditor.inset(ofSlot: slot, in: scene) != nil, locked = scene.isLocked(slot)
        sizeControl.isHidden = !isInset
        positionButton.isHidden = !isInset
        sizeControl.isEnabled = !locked
        positionButton.isEnabled = !locked
        lockButton.title = locked ? "Unlock" : "Lock"
        lockButton.setAccessibilityLabel(locked ? "Unlock tile" : "Lock tile")
        hideButton.title = scene.look(slot).hidden ? "Show" : "Hide"
        hideButton.isEnabled = scene.slots[safe: slot] ?? nil != nil
        tileToolbar.isHidden = false
        tileToolbar.layoutSubtreeIfNeeded()
        let size = tileToolbar.fittingSize
        let r = overlay.viewRect(ref.rect), b = overlay.bounds
        var y = r.maxY + 6
        if y + size.height > b.height - 2 { y = r.minY - 6 - size.height }
        if y < 2 { y = max(2, r.maxY - size.height - 6) }
        let x = min(max(r.midX - size.width / 2, 2), max(2, b.width - size.width - 2))
        tileToolbar.frame = preview.convert(NSRect(x: x, y: y, width: size.width, height: size.height), from: overlay)
    }

    @objc private func toolbarSize(_ sender: NSSegmentedControl) {
        guard let slot = overlay.selectedSlot, let i = PipEditor.inset(ofSlot: slot, in: scene),
              let preset = PipEditor.SizePreset.allCases[safe: sender.selectedSegment] else { return }
        setPreset(preset, inset: i)
    }

    private func setPreset(_ preset: PipEditor.SizePreset, inset i: Int) {
        var s = scene
        guard PipEditor.applyPreset(&s, inset: i, preset) else { NSSound.beep(); return }
        scene = s
        applyScene()
    }

    private func toggleLock(_ slot: Int) {
        scene.setLocked(slot, !scene.isLocked(slot))
        applyScene()
    }

    @objc private func toolbarLock() { if let slot = overlay.selectedSlot { toggleLock(slot) } }
    @objc private func toolbarHide() {
        guard let slot = overlay.selectedSlot, scene.slots[safe: slot] ?? nil != nil else { return }
        editLook(slot) { $0.hidden.toggle() }
    }
    @objc private func toolbarPosition() { if let slot = overlay.selectedSlot { showPositionSheet(slot: slot) } }
    @objc private func toolbarMore() { openTileMenuFromKeyboard() }
    @objc private func lockSelectedTile() { if let slot = activeSlot { toggleLock(slot) } else { NSSound.beep() } }
    @objc private func positionSelectedTile() { if let slot = activeSlot { showPositionSheet(slot: slot) } else { NSSound.beep() } }

    /// Q06: exact X / Y / width / height in output pixels, validated, with a 16:9 lock and a reset.
    private func showPositionSheet(slot: Int, error: String? = nil, typed: [String]? = nil, keepTyped: Bool? = nil) {
        guard let window = window, let i = PipEditor.inset(ofSlot: slot, in: scene), let px = PipEditor.framePx(scene, inset: i) else {
            NSSound.beep(); return
        }
        let alert = NSAlert()
        alert.messageText = "Position tile \(Self.slotNames[safe: slot] ?? "?")"
        alert.informativeText = error ?? "Pixels in the 1920 × 1080 picture.\nSize: 192 × 108 up to 1536 × 864."
        if error != nil { alert.alertStyle = .warning }
        let values = typed ?? [String(px.x), String(px.y), String(px.w), String(px.h)]
        let names = ["X", "Y", "Width", "Height"]
        let fields = (0..<4).map { k -> NSTextField in
            let f = NSTextField(string: values[safe: k] ?? "")
            f.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            f.setAccessibilityLabel(names[k])
            f.widthAnchor.constraint(equalToConstant: 80).isActive = true
            return f
        }
        let keep = NSButton(checkboxWithTitle: "Keep 16:9 shape", target: nil, action: nil)
        keep.state = (keepTyped ?? (abs(Double(px.h) - Double(px.w) * 9 / 16) <= 1)) ? .on : .off
        keep.font = .systemFont(ofSize: 12)
        func caption(_ t: String) -> NSTextField { let l = NSTextField(labelWithString: t); l.font = .systemFont(ofSize: 12); return l }
        let grid = NSGridView(views: [[caption("X"), fields[0], caption("Y"), fields[1]],
                                      [caption("Width"), fields[2], caption("Height"), fields[3]]])
        grid.rowSpacing = 8; grid.columnSpacing = 8
        let stack = NSStackView(views: [grid, keep])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.frame = NSRect(x: 0, y: 0, width: 300, height: 90)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Reset to corner")
        alert.window.initialFirstResponder = fields[0]
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self else { return }
            let texts = fields.map { $0.stringValue.trimmingCharacters(in: .whitespaces) }
            let keepOn = keep.state == .on
            switch response {
            case .alertFirstButtonReturn:
                let nums = texts.map { Double($0) }
                guard nums.allSatisfy({ $0 != nil }) else {
                    DispatchQueue.main.async { self.showPositionSheet(slot: slot, error: "Type numbers only, like 1280.", typed: texts, keepTyped: keepOn) }
                    return
                }
                var s = self.scene
                switch PipEditor.setFrame(&s, inset: i, x: nums[0]!, y: nums[1]!, w: nums[2]!, h: nums[3]!, keepAspect: keepOn) {
                case .success:
                    self.scene = s
                    self.applyScene()
                case let .failure(e):
                    let msg: String
                    switch e {
                    case .locked: msg = "This tile is locked. Unlock it first."
                    case .tooSmall: msg = "Too small. Width and height must be at least 192 and 108."
                    case .tooLarge: msg = "Too big. Width and height can be at most 1536 and 864."
                    case .outside: msg = "The tile must stay inside the 1920 × 1080 picture."
                    case .notInset: msg = "Only picture-in-picture windows can be placed exactly."
                    }
                    DispatchQueue.main.async { self.showPositionSheet(slot: slot, error: msg, typed: texts, keepTyped: keepOn) }
                }
            case .alertThirdButtonReturn:
                var s = self.scene
                if PipEditor.resetInset(&s, inset: i) { self.scene = s; self.applyScene() } else { NSSound.beep() }
            default:
                break
            }
        }
    }

    // MARK: window frame (remembered, always on a screen)

    private static let frameKey = "mixerWindowFrame085"
    private var restoringFrame = false

    private static func rect(_ r: NSRect) -> MixRect { MixRect(x: r.origin.x, y: r.origin.y, w: r.size.width, h: r.size.height) }

    /// Puts the window on the screen the user is on (or where it was), clamped inside that screen's visible area.
    private func fitWindowToScreen(first: Bool = false) {
        guard UIGuard.check("fitWindow"), let window = window else { return }
        let screens = NSScreen.screens
        let mouse = NSEvent.mouseLocation
        let preferred = screens.firstIndex { NSMouseInRect(mouse, $0.frame, false) } ?? 0
        var saved: MixRect?
        if first, let s = UserDefaults.standard.string(forKey: Self.frameKey) { saved = Self.rect(NSRectFromString(s)) }
        else if !first { saved = Self.rect(window.frame) }
        let f = MixWindowFit.frame(saved: saved, screens: screens.map { Self.rect($0.visibleFrame) }, preferred: preferred)
        restoringFrame = true
        window.setFrame(NSRect(x: f.x, y: f.y, width: f.w, height: f.h), display: true)
        restoringFrame = false
        Status.emit(["event": "mixer-window-frame", "x": f.x, "y": f.y, "w": f.w, "h": f.h, "screens": screens.count])
    }

    @objc private func screensChanged() { if window?.isVisible == true { fitWindowToScreen() } }

    @objc private func fitMixerToDisplay() {
        guard let w = window else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = w.screen ?? NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
                             ?? NSScreen.main else { return }
        w.setFrame(screen.visibleFrame.insetBy(dx: 4, dy: 4), display: true)
        saveFrame()
        layoutPicture()
    }

    private func adjustControlsHeight(_ delta: CGFloat) {
        guard let scroll = controlsScroll, !scroll.isHidden, let preference = desiredControlsHeight else { return }
        // Start from ACTUAL layout height, not a pre-clamp preference. A small monitor still responds both ways.
        let height = min(max(scroll.frame.height + delta, 90), 410)
        preference.constant = height
        scroll.superview?.layoutSubtreeIfNeeded()
        UserDefaults.standard.set(Double(preference.constant), forKey: Self.controlsHeightKey)
        controlsGrip.setAccessibilityValue("Controls \(Int(scroll.frame.height.rounded())) points high")
        layoutPicture()
    }

    func windowDidResize(_ notification: Notification) { saveFrame(); positionToolbar() }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    private func saveFrame() {
        guard !restoringFrame, let w = window, w.isVisible else { return }
        UserDefaults.standard.set(NSStringFromRect(w.frame), forKey: Self.frameKey)
    }

    private func row(_ views: [NSView]) -> NSStackView {
        let r = NSStackView(views: views)
        r.orientation = .horizontal
        r.spacing = 8
        return r
    }

    private func label(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s)
        l.font = .systemFont(ofSize: 12, weight: .medium)
        return l
    }

    // MARK: choices and scene

    private func savedAndroid() -> [String] { UserDefaults.standard.stringArray(forKey: Self.androidKey) ?? [] }

    /// C06: a slot picker or menu that is open is never rebuilt under the pointer; the refresh runs when it closes.
    private var menuGate = MenuTrackingGate()
    private var menuGateObservers: [NSObjectProtocol] = []

    private func watchMenuTracking() {
        guard menuGateObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        menuGateObservers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.menuGate.began()
        })
        menuGateObservers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.menuGate.ended() else { return }
            self.rebuildChoicesNow()
            self.applyScene(save: false)
        })
    }

    private func rebuildChoices() {
        guard menuGate.request() else { return }        // a menu is open: refresh once it closes
        rebuildChoicesNow()
    }

    private func rebuildChoicesNow() {
        var c: [MixerChoice] = []
        for name in savedAndroid() {
            let src = androids[name] ?? makeAndroid(name)
            c.append(MixerChoice(id: src.id, label: "Android: \(src.name)", make: { src }))
        }
        for d in MacCameraSource.devices() {
            c.append(MixerChoice(id: "mac-cam:" + d.uniqueID, label: "Mac: \(d.localizedName)", make: { MacCameraSource(device: d) }))
        }
        c.append(MixerChoice(id: "screen", label: "Mac screen", make: { ScreenSource() }))
        for sim in simulated { c.append(MixerChoice(id: sim.id, label: sim.name + " (rehearsal)", make: { sim })) }
        choices = c
        for p in slotPopups {
            p.removeAllItems()
            p.addItem(withTitle: "— empty —")
            p.lastItem?.representedObject = nil
            for ch in c { p.addItem(withTitle: ch.label); p.lastItem?.representedObject = ch.id }
        }
        syncControls()
    }

    private func makeAndroid(_ bonjour: String) -> AndroidCameraSource {
        let s = AndroidCameraSource(bonjour: bonjour)
        // v8.3.1: runs on main (AndroidCameraSource guarantees it); the alert is shown asynchronously, so the
        // network queue that asked is never blocked, and the session restarts with the code afterwards.
        s.onNeedsCode = { [weak self] name in UIGuard.main { self?.requestCode(for: s, name: name) } }
        androids[bonjour] = s
        return s
    }

    private func defaultScene() {
        var s = MixScene()
        for ch in choices where ch.id.hasPrefix("android:") { s.add(ch.id) }
        if s.usedSources.isEmpty, let m = choices.first(where: { $0.id.hasPrefix("mac-cam:") })?.id { s.add(m) }
        scene = s
    }

    private func updateStudioControls() {
        let label = studio.enabled ? "PREVIEW — not live yet" : (zoomOutput ? "LIVE" : "OUTPUT PAUSED")
        studioBadge.stringValue = label
        studioBadge.toolTip = zoomOutput ? (studio.enabled ? "The live scene is on air" : "The preview shows what Zoom receives") : "Zoom output is paused"
        studioBadge.setAccessibilityLabel(label)
        studioToggle.state = studio.enabled ? .on : .off
        goLiveButton.isEnabled = studio.hasPendingChanges
        discardButton.isEnabled = studio.hasPendingChanges
        draftPreviewButton.isHidden = !studio.enabled
        draftPreviewButton.isEnabled = studio.enabled && !privacyOn &&
            !draftCameraIDs.subtracting(Set(studio.liveScene.visible().compactMap { $0 })).isSubset(of: explicitlyStartedDraftSources)

    }

    private var draftCameraIDs: Set<String> {
        Set(studio.draftScene.visible().compactMap { $0 })
    }

    @objc private func startDraftPreview() {
        guard studio.enabled, !privacyOn else { return }
        let available = Set(choices.map(\.id))
        explicitlyStartedDraftSources = draftCameraIDs.intersection(available)
        applyScene(save: false)
        if !draftCameraIDs.isSubset(of: available) {
            showNotice("Some draft sources are unavailable. Reconnect the named device; no camera was substituted.")
        }
    }

    @objc private func toggleStudio() {
        overlay.cancelGesture()
        draftUndo.removeAllActions()
        explicitlyStartedDraftSources.removeAll()
        studio.setEnabled(!studio.enabled)
        applyScene(save: false)
    }

    @objc private func goLive() {
        overlay.cancelGesture()
        let before = studio.liveScene
        let liveIDs = Set(before.visible().compactMap { $0 })
        let newIDs = draftCameraIDs.subtracting(liveIDs)
        let now = CACurrentMediaTime()
        guard newIDs.isSubset(of: explicitlyStartedDraftSources),
              newIDs.allSatisfy({ id in
                  guard let at = mixer.sources[id]?.frame.latest()?.time else { return false }
                  return at <= now && now - at <= OutputTruth.freshSeconds
              }) else {
            showNotice("Start Draft Preview and wait for the selected new cameras. Program is unchanged.")
            return
        }
        guard studio.goLive() else { return }
        explicitlyStartedDraftSources.removeAll()
        // A saved desire never implicitly arms a capture or reuses a previously live route.
        // Wire a generation-aware armed transport before enabling automatic per-take routing.
        if studio.liveScene.audioSource != nil {
            MicRoute.shared.setSource(nil)
            for (_, device) in androids { device.micOn = false }
            cancelPrivateClapTest()
            refreshMic()
            if studio.liveScene.audioSource != DexSceneAudioSource.off {
                showNotice("Scene microphone saved but not armed. Use the paired camera’s microphone control to enable it explicitly.")
            }
        }
        recall.applied(old: before, new: studio.liveScene)
        draftUndo.removeAllActions()
        applyScene(take: true)
    }

    @objc private func discardDraft() {
        overlay.cancelGesture()
        explicitlyStartedDraftSources.removeAll()
        studio.discardDraft()
        draftUndo.removeAllActions()
        applyScene(save: false)
    }

    private func syncControls() {
        updateStudioControls()
        brbItem?.state = studio.liveScene.overlays?.brbCard?.enabled == true ? .on : .off
        overlay.showsBRB = scene.overlays?.brbCard?.enabled == true
        layoutPicker.selectItem(at: MixLayout.allCases.firstIndex(of: scene.layout) ?? 0)
        cornerPicker.selectedSegment = PipCorner.allCases.firstIndex(of: scene.corner) ?? 3
        cornerPicker.isEnabled = scene.layout == .pip
        for (i, f) in framingPopups.enumerated() { f.selectItem(at: MixFraming.allCases.firstIndex(of: scene.framing[i] ?? .auto) ?? 0) }
        transitionPicker.selectedSegment = scene.transition == .cut ? 0 : 1
        programPicker.selectedSegment = scene.program
        programPicker.isEnabled = scene.layout.hasMain
        // v8.9: an empty slot can't be "on air" (picking one used to show black); unused rows of pickers hide.
        for k in 0..<programPicker.segmentCount { programPicker.setEnabled(scene.slots[safe: k].flatMap { $0 } != nil, forSegment: k) }
        let rows = MixPanel.visibleRows(scene.slots)
        for (r, rowView) in slotRows.enumerated() { rowView.isHidden = r >= rows }
        for (k, f) in framingPopups.enumerated() { f.isEnabled = scene.slots[safe: k].flatMap { $0 } != nil }
        flipButton.isEnabled = scene.layout == .diagonal
        resetButton.isEnabled = !scene.currentParams.isEmpty
        overlay.needsDisplay = true
        receivingLabel.attributedStringValue = Symbols.line("video.fill", .controlAccentColor, "Zoom receives: " + receiving(),
                                                            font: .systemFont(ofSize: 13, weight: .semibold))
        overlay.emptySlots = Set(TileAssign.tiles(scene).filter { scene.slots[$0.slot] == nil }.map { $0.slot })
        if let sel = overlay.selectedSlot, !TileAssign.tiles(scene).contains(where: { $0.slot == sel }) { overlay.selectedSlot = nil }
        positionToolbar()
        updateStudioExtras()
        overlay.needsDisplay = true
        for (i, p) in slotPopups.enumerated() {
            let want = i < scene.slots.count ? scene.slots[i] : nil
            let idx = p.itemArray.firstIndex { ($0.representedObject as? String) == want } ?? 0
            p.selectItem(at: idx)
        }
    }

    /// Starts the inputs the visible slots need, stops the rest (camera lights go off when unused).
    private func applyScene(save: Bool = true, take: Bool = false, recordUndo record: Bool = true) {
        guard UIGuard.check("applyScene") else { return }
        // One undo step per committed change (a drag commits once, on release). The first apply only sets the baseline.
        if undoReady, save, record { recordUndo(before: committedScene) }
        committedScene = scene
        undoReady = true
        let live = Set(studio.liveScene.visible().compactMap { $0 })
        explicitlyStartedDraftSources.formIntersection(draftCameraIDs)
        let needed = studio.enabled ? live.union(explicitlyStartedDraftSources) : live
        for id in needed where mixer.sources[id] == nil {
            if let ch = choices.first(where: { $0.id == id }) { mixer.ensure(ch.make()) }
        }
        mixer.setStudio(studio, take: take)
        for id in Array(mixer.sources.keys) where !needed.contains(id) { mixer.drop(id) }
        syncControls()
        if save, !presetActive, rehearsing == nil { saveScene(studio.liveScene) }
        let liveScene = studio.liveScene
        Status.emit(["event": "mixer-scene", "layout": liveScene.layout.rawValue, "program": liveScene.program])
        Status.emit(["event": "mixer-receiving", "text": receiving(), "preset": presetActive,
                     "sources": liveScene.visible().compactMap { $0 }, "activeSources": needed.sorted()])
    }

    /// v8.5: plain words for what Zoom gets right now, e.g. "Picture-in-picture — SM-G996U, SM-X910".
    private func receiving() -> String {
        let scene = studio.liveScene
        if scene.overlays?.brbCard?.enabled == true { return "Be right back" }
        let names = scene.visible().compactMap { $0 }.map { id -> String in
            let l = choices.first { $0.id == id }?.label ?? id
            return l.replacingOccurrences(of: "Android: ", with: "").replacingOccurrences(of: "Mac: ", with: "")
        }
        let layout = scene.layout.label.split(separator: " ", maxSplits: 1).last.map(String.init) ?? scene.layout.label
        return names.isEmpty ? "black (no camera picked)" : "\(layout) — \(names.joined(separator: ", "))"
    }

    /// Live while dragging (no save, no fade); saved when the mouse is released.
    private func dragged(_ s: MixScene, done: Bool) {
        scene = s
        if done { applyScene() } else {
            tileToolbar.isHidden = true
            mixer.setStudio(studio); updateStudioControls(); overlay.needsDisplay = true
        }
    }

    // MARK: v8.7 assign a camera to a tile

    /// "Phone (SM-G996U)" / "Tablet (SM-X910)" / "Mac: …" / "Mac screen".
    private func sourceTitle(_ id: String, _ label: String) -> String {
        if let nick = devices.record(id)?.nickname { return nick }
        guard id.hasPrefix("android:") else { return label }
        let model = String(id.dropFirst("android:".count)).replacingOccurrences(of: "DexCast ", with: "")
        let kind = model.hasPrefix("SM-X") ? "Tablet" : (model.hasPrefix("SM-G") || model.hasPrefix("SM-S") ? "Phone" : "Android")
        return "\(kind) (\(model))"
    }

    private func addCameraControls(to menu: NSMenu, slot: Int, id: String) {
        let heading = NSMenuItem(title: "Camera controls", action: nil, keyEquivalent: "")
        let controls = NSMenu()
        controls.autoenablesItems = false
        let camera = mixer.sources[id] as? AndroidCameraSource
        let state = camera?.cameraState ?? CameraSettings()
        let caps = camera?.cameraCapabilities
        let canChange = canChangeCamera(id)
        func choice(_ title: String, _ settings: CameraSettings, checked: Bool, enabled: Bool = true) {
            guard let data = try? JSONEncoder().encode(settings) else { return }
            addMenuItem(controls, title, #selector(adjustAndroidCamera(_:)),
                        info: ["slot": slot, "id": id, "settings": data], checked: checked, enabled: enabled && canChange)
            controls.items.last?.toolTip = "Set " + title.lowercased() + " on this Android camera"
        }
        if let caps {
            for lens in caps.lenses ?? [] {
                choice(lens == .front ? "Front camera" : "Back camera",
                       CameraSettings(lens: lens), checked: state.lens == lens)
            }
            choice("Lock exposure and focus", CameraSettings(aeAfLock: state.aeAfLock != true),
                   checked: state.aeAfLock == true, enabled: caps.aeAfLock == true)
            choice("Torch", CameraSettings(torch: state.torch != true),
                   checked: state.torch == true, enabled: caps.torch == true)
            for preset in caps.presets ?? [] {
                choice(preset.rawValue, CameraSettings(preset: preset), checked: state.preset == preset)
            }
        } else {
            let fallback = NSMenuItem(title: "Flip camera", action: #selector(flipAndroidCamera(_:)), keyEquivalent: "")
            fallback.target = self
            fallback.representedObject = id
            fallback.isEnabled = camera != nil && canChange
            fallback.toolTip = "Switch between the front and back cameras"
            controls.addItem(fallback)
        }
        if !canChange { heading.toolTip = "This camera is on air. Turn off Studio Mode to change its camera settings." }
        heading.submenu = controls
        menu.addItem(heading)
    }

    private func canChangeCamera(_ id: String) -> Bool {
        !studio.enabled || !studio.liveScene.visible().contains(id)
    }

    @objc private func flipAndroidCamera(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, canChangeCamera(id) else { return }
        (mixer.sources[id] as? AndroidCameraSource)?.camera("flip")
    }

    @objc private func adjustAndroidCamera(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any],
              let slot = info["slot"] as? Int, let id = info["id"] as? String,
              scene.slots[safe: slot] == id, canChangeCamera(id), let data = info["settings"] as? Data,
              let settings = try? JSONDecoder().decode(CameraSettings.self, from: data) else { return }
        (mixer.sources[id] as? AndroidCameraSource)?.adjustCamera(settings)
    }

    private func addMenuItem(_ menu: NSMenu, _ title: String, _ action: Selector, info: [String: Any], checked: Bool = false, enabled: Bool = true) {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.representedObject = info
        i.state = checked ? .on : .off
        i.isEnabled = enabled
        menu.addItem(i)
    }

    private func showTileMenu(slot: Int, at point: NSPoint) {
        guard UIGuard.check("showTileMenu") else { return }
        let menu = tileMenu(slot: slot)
        menu.popUp(positioning: nil, at: NSPoint(x: point.x, y: point.y), in: overlay)
    }

    /// The menu for one tile: every available source (✓ = the one in this tile), "Add Android camera…",
    /// "Empty / remove", and optionally "Make main / on air" and Auto / Fill / Fit.
    func tileMenu(slot: Int) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let current = scene.slots[safe: slot] ?? nil
        let names = Self.slotNames
        let head = NSMenuItem(title: "Tile \(names[safe: slot] ?? "?"): " + (current.map { id in sourceTitle(id, choices.first { $0.id == id }?.label ?? id) } ?? "empty"),
                              action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        menu.addItem(.separator())
        var seen = Set<String>()
        var list: [(String, String)] = []
        for ch in choices { list.append((ch.id, ch.label)); seen.insert(ch.id) }
        for n in discovered.sorted() where !seen.contains("android:" + n) { list.append(("android:" + n, "Android: " + n)) }
        let order = devices.sorted(list.map { $0.0 })
        list.sort { (order.firstIndex(of: $0.0) ?? 0) < (order.firstIndex(of: $1.0) ?? 0) }
        for (id, label) in list {
            let fav = devices.record(id)?.favorite == true
            let elsewhere = scene.slots.indices.contains { $0 != slot && scene.slots[$0] == id }
            let title = (fav ? "★ " : "") + sourceTitle(id, label) + (elsewhere ? "  (swap with its tile)" : "")
            addMenuItem(menu, title, #selector(assignSource(_:)), info: ["slot": slot, "id": id], checked: id == current)
        }
        menu.addItem(.separator())
        addMenuItem(menu, "Add Android camera…", #selector(addAndroidForTile(_:)), info: ["slot": slot])
        addMenuItem(menu, "Empty / remove", #selector(assignSource(_:)), info: ["slot": slot], checked: current == nil, enabled: current != nil)
        if let id = current {
            addMenuItem(menu, "Inspect This Camera (local only)", #selector(inspectCameraItem(_:)), info: ["slot": slot, "id": id])
            addMenuItem(menu, "Reconnect This Camera", #selector(reconnectCameraItem(_:)), info: ["id": id],
                        enabled: choices.contains { $0.id == id })
            addMenuItem(menu, "Rename This Camera…", #selector(renameCameraItem(_:)), info: ["id": id])
            addMenuItem(menu, "Favorite Camera (listed first)", #selector(favoriteCameraItem(_:)), info: ["id": id], checked: devices.record(id)?.favorite == true)
            if id != "screen" && !id.hasPrefix("sim:") {
                let root = NSMenuItem(title: "Auto Framing (follow a person)", action: nil, keyEquivalent: "")
                let sub = NSMenu(title: "Auto Framing")
                let on = autoFraming[id]
                addMenuItem(sub, "Off", #selector(autoFramingItem(_:)), info: ["id": id], checked: on == nil)
                for sens in FramingTracker.Sensitivity.allCases {
                    addMenuItem(sub, sens.label, #selector(autoFramingItem(_:)), info: ["id": id, "s": sens.rawValue], checked: on?.0 == sens)
                }
                sub.addItem(.separator())
                addMenuItem(sub, "Pause (keep current framing)", #selector(pauseFramingItem(_:)), info: ["id": id], checked: on?.1 == true, enabled: on != nil)
                let note = NSMenuItem(title: "Detects people on this Mac only; no faces are identified or stored.", action: nil, keyEquivalent: "")
                note.isEnabled = false; sub.addItem(note)
                root.submenu = sub; menu.addItem(root)
            }
        }
        if let id = current, id.hasPrefix("android:") {
            let root = NSMenuItem(title: "Stream Quality", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Stream Quality")
            let pin = feedPlanner.pinned[id]
            let now = feedPlanner.current[id].map { " (now \($0.label))" } ?? ""
            addMenuItem(sub, "Automatic" + now, #selector(feedPinItem(_:)), info: ["id": id], checked: pin == nil)
            for t in FeedTier.allCases.reversed() {
                addMenuItem(sub, "Always " + t.label, #selector(feedPinItem(_:)), info: ["id": id, "t": t.rawValue], checked: pin == t)
            }
            let note = NSMenuItem(title: "Automatic sends less for small or hidden tiles and restores full quality at once when needed.", action: nil, keyEquivalent: "")
            note.isEnabled = false; sub.addItem(note)
            root.submenu = sub; menu.addItem(root)
            addMicItems(to: menu, id: id)
            addCameraControls(to: menu, slot: slot, id: id)
        }
        menu.addItem(.separator())
        let locked = scene.isLocked(slot)
        addMenuItem(menu, locked ? "Unlock tile" : "Lock tile (no moving or reframing)", #selector(lockTileItem(_:)), info: ["slot": slot], checked: locked)
        if let inset = PipEditor.inset(ofSlot: slot, in: scene) {
            let sizeMenu = NSMenu()
            sizeMenu.autoenablesItems = false
            for p in PipEditor.SizePreset.allCases {
                addMenuItem(sizeMenu, p.label, #selector(sizePresetItem(_:)), info: ["slot": slot, "inset": inset, "preset": p.rawValue], enabled: !locked)
            }
            let sizeItem = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
            sizeItem.submenu = sizeMenu
            sizeItem.isEnabled = !locked
            menu.addItem(sizeItem)
            addMenuItem(menu, "Position and size…", #selector(positionItem(_:)), info: ["slot": slot], enabled: !locked)
        }
        if scene.layout.hasMain, scene.layout != .single {
            menu.addItem(.separator())
            addMenuItem(menu, "Make main / on air", #selector(makeMainTile(_:)), info: ["slot": slot], checked: scene.program == slot, enabled: current != nil)
        }
        menu.addItem(.separator())
        // v8.9: one Framing list (0.8.8 had Framing: … here and a second Fit: … list under Transform).
        let nowFraming = TileFramingChoice.current(look: scene.look(slot), framing: scene.framing[slot])
        let framingMenu = NSMenu()
        framingMenu.autoenablesItems = false
        for c in TileFramingChoice.allCases {
            addMenuItem(framingMenu, c.title, #selector(frameTile(_:)), info: ["slot": slot, "choice": c.rawValue], checked: nowFraming == c, enabled: current != nil && !locked)
        }
        let framingItem = NSMenuItem(title: "Framing (\(nowFraming.title.components(separatedBy: " (").first ?? ""))", action: nil, keyEquivalent: "")
        framingItem.submenu = framingMenu
        framingItem.isEnabled = current != nil
        menu.addItem(framingItem)
        // v8.8: zoom, colour and transform for this feed.
        let look = scene.look(slot)
        menu.addItem(.separator())
        let zoomMenu = NSMenu()
        zoomMenu.autoenablesItems = false
        for (name, f) in [("Zoom in (+25 %)", 1.25), ("Zoom out / pull out (−20 %)", 0.8)] {
            addMenuItem(zoomMenu, name, #selector(zoomStep(_:)), info: ["slot": slot, "factor": f], enabled: current != nil && !locked)
        }
        for pct in [50, 100, 150, 200, 300] {
            addMenuItem(zoomMenu, "Set zoom \(pct) %", #selector(setZoom(_:)), info: ["slot": slot, "zoom": Double(pct) / 100],
                        checked: abs(look.zoom - Double(pct) / 100) < 0.005, enabled: current != nil && !locked)
        }
        zoomMenu.addItem(.separator())
        addMenuItem(zoomMenu, "Reset zoom and position", #selector(resetZoomItem(_:)), info: ["slot": slot], enabled: look.zoom != 1 || look.panX != 0 || look.panY != 0)
        let zoomItem = NSMenuItem(title: "Zoom (now \(Int((look.zoom * 100).rounded())) %)", action: nil, keyEquivalent: "")
        zoomItem.submenu = zoomMenu
        menu.addItem(zoomItem)
        addMenuItem(menu, "Color, mixing and transform… (sliders)", #selector(openLookPanel(_:)), info: ["slot": slot], checked: look.hasColor || look.opacity < 1, enabled: current != nil)
        let colorMenu = NSMenu()
        colorMenu.autoenablesItems = false
        for (name, key, v) in [("Brighter", "brightness", 0.15), ("Darker", "brightness", -0.15), ("More contrast", "contrast", 0.2),
                               ("Less contrast", "contrast", -0.2), ("More color", "saturation", 0.25), ("Less color", "saturation", -0.25),
                               ("Black and white", "saturation", -1.0), ("Warmer", "warmth", 0.3), ("Cooler", "warmth", -0.3)] {
            addMenuItem(colorMenu, name, #selector(colorStep(_:)), info: ["slot": slot, "key": key, "delta": v, "absolute": name == "Black and white"], enabled: current != nil)
        }
        colorMenu.addItem(.separator())
        addMenuItem(colorMenu, "Reset color", #selector(resetColorItem(_:)), info: ["slot": slot], enabled: look.hasColor || look.opacity < 1)
        let colorItem = NSMenuItem(title: "Quick color", action: nil, keyEquivalent: "")
        colorItem.submenu = colorMenu
        menu.addItem(colorItem)
        addMenuItem(menu, "Match color to main", #selector(matchColorFromMenu(_:)), info: ["slot": slot],
                    enabled: colorReference(for: slot) != nil)
        menu.items.last?.toolTip = "Match brightness, contrast, and warmth to the main camera"

        let tMenu = NSMenu()
        tMenu.autoenablesItems = false
        addMenuItem(tMenu, "Rotate 90° right", #selector(rotateTile(_:)), info: ["slot": slot, "by": 90], enabled: current != nil && !locked)
        addMenuItem(tMenu, "Rotate 90° left", #selector(rotateTile(_:)), info: ["slot": slot, "by": 270], enabled: current != nil && !locked)
        addMenuItem(tMenu, "Flip horizontal (mirror)", #selector(flipTile(_:)), info: ["slot": slot, "h": true], checked: look.flipH, enabled: current != nil && !locked)
        addMenuItem(tMenu, "Flip vertical", #selector(flipTile(_:)), info: ["slot": slot, "h": false], checked: look.flipV, enabled: current != nil && !locked)
        tMenu.addItem(.separator())
        let cropMenu = NSMenu()
        cropMenu.autoenablesItems = false
        for (name, side, d) in [("Crop left +5 %", "l", 0.05), ("Crop right +5 %", "r", 0.05), ("Crop top +5 %", "t", 0.05), ("Crop bottom +5 %", "b", 0.05),
                                ("Uncrop left −5 %", "l", -0.05), ("Uncrop right −5 %", "r", -0.05), ("Uncrop top −5 %", "t", -0.05), ("Uncrop bottom −5 %", "b", -0.05)] {
            addMenuItem(cropMenu, name, #selector(cropTile(_:)), info: ["slot": slot, "side": side, "delta": d], enabled: current != nil && !locked)
        }
        cropMenu.addItem(.separator())
        addMenuItem(cropMenu, "Remove crop", #selector(cropTile(_:)), info: ["slot": slot, "side": "none", "delta": 0.0], enabled: look.hasCrop)
        let cropItem = NSMenuItem(title: "Crop" + (look.hasCrop ? " (cropped)" : ""), action: nil, keyEquivalent: "")
        cropItem.submenu = cropMenu
        tMenu.addItem(cropItem)
        tMenu.addItem(.separator())
        addMenuItem(tMenu, "Reset transform", #selector(resetTransformItem(_:)), info: ["slot": slot], enabled: look.hasTransform)
        let tItem = NSMenuItem(title: "Transform" + (look.rotation != 0 ? " (rotated \(look.rotation)°)" : ""), action: nil, keyEquivalent: "")
        tItem.submenu = tMenu
        menu.addItem(tItem)
        addMenuItem(menu, look.hidden ? "Show this feed" : "Hide this feed", #selector(hideTile(_:)), info: ["slot": slot], checked: look.hidden, enabled: current != nil)
        addMenuItem(menu, "Reset this feed (zoom, color, transform)", #selector(resetLookItem(_:)), info: ["slot": slot], enabled: !look.isDefault)
        addArrangeItems(to: menu, slot: slot)
        let shown = TileAssign.tiles(scene).count
        if scene.layout != .single, shown < scene.layout.slots, shown < MixScene.slotCount {
            menu.addItem(.separator())
            addMenuItem(menu, "Add an empty tile", #selector(addEmptyTileAction(_:)), info: [:])
        }
        return menu
    }

    /// C14: putting the Mac screen straight into the live call (not a Studio draft) asks first.
    private var screenAskSuppressed = false
    /// M04: created on first use.
    private var deviceManagerWindow: DeviceManagerWindow?
    private func needsExposureConfirm(_ id: String?) -> Bool {
        id == "screen" && !studio.enabled && !screenAskSuppressed && !privacyOn && window != nil
            && !studio.liveScene.usedSources.contains("screen")
    }
    private func confirmExposure(then go: @escaping () -> Void) {
        guard let w = window else { return }
        let a = NSAlert()
        a.messageText = "Show your Mac screen in the call now?"
        a.informativeText = "Everyone in the call will see it at once, including any notifications that pop up. To check it first, turn on Studio Mode (⇧⌘S) and use Go Live."
        a.addButton(withTitle: "Show Screen"); a.addButton(withTitle: "Cancel")
        a.showsSuppressionButton = true
        a.suppressionButton?.title = "Don't ask again until the mixer restarts"
        a.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            if a.suppressionButton?.state == .on { self?.screenAskSuppressed = true }
            go()
        }
    }

    @objc private func assignSource(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int else { return }
        let id = info["id"] as? String
        if needsExposureConfirm(id) {
            confirmExposure { [weak self] in
                guard let self, let id else { return }
                TileAssign.assign(&self.scene, slot: slot, source: id)
                self.devices.used(id); self.saveDevices()
                self.applyScene()
            }
            return
        }
        if let id = id, id.hasPrefix("android:") {
            let bonjour = String(id.dropFirst("android:".count))
            let src = androids[bonjour] ?? makeAndroid(bonjour)
            if !AndroidCameraSource.isPaired(bonjour) && !askCode(for: src, name: src.name) { return }
            var list = savedAndroid()
            if !list.contains(bonjour) { list.append(bonjour); UserDefaults.standard.set(list, forKey: Self.androidKey) }
            rebuildChoices()
        }
        TileAssign.assign(&scene, slot: slot, source: id)
        if let id = id { devices.used(id); saveDevices() }
        applyScene()
    }

    @objc private func addAndroidForTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int else { return }
        let menu = NSMenu()
        let names = discovered.sorted()
        if names.isEmpty {
            let i = NSMenuItem(title: "No camera found. On the phone/tablet: DexCast → Camera → Start.", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        for n in names {
            let i = NSMenuItem(title: n, action: #selector(assignSource(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = ["slot": slot, "id": "android:" + n]
            menu.addItem(i)
        }
        menu.popUp(positioning: menu.item(at: 0), at: NSPoint(x: overlay.bounds.midX, y: overlay.bounds.midY), in: overlay)
    }

    @objc private func makeMainTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int else { return }
        TileAssign.makeMain(&scene, slot: slot)
        applyScene()
    }

    @objc private func frameTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int else { return }
        if let raw = info["choice"] as? String, let c = TileFramingChoice(rawValue: raw) {
            c.apply(to: &scene, slot: slot)
        } else if let raw = info["framing"] as? String {
            let v = MixFraming(rawValue: raw) ?? .auto
            scene.framing[slot] = v == .auto ? nil : v
        } else { return }
        applyScene()
        lookPanel.refreshIfShowing()
    }

    // MARK: v8.8 per-feed zoom / colour / transform

    private func colorReference(for slot: Int) -> (target: String, reference: String, look: TileLook)? {
        let live = studio.liveScene
        let visible = live.visibleSlots()
        let main = live.layout.hasMain ? live.program : visible.first
        guard let target = scene.slots[safe: slot] ?? nil, let main,
              let source = live.slots[safe: main] ?? nil, target != source,
              !live.look(main).hidden else { return nil }
        return (target, source, live.look(main))
    }

    @objc private func matchColorFromMenu(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int else { return }
        matchColor(slot: slot)
    }

    private func matchColor(slot: Int) {
        let now = CACurrentMediaTime()
        guard let ids = colorReference(for: slot),
              let source = mixer.sources[ids.target]?.frame.latest(),
              let reference = mixer.sources[ids.reference]?.frame.latest(),
              (ids.target == "screen" || SourceHealth.at(now, lastFrame: source.time) == .live),
              (ids.reference == "screen" || SourceHealth.at(now, lastFrame: reference.time) == .live) else {
            let alert = NSAlert()
            alert.messageText = "Both cameras need a picture"
            alert.informativeText = "Wait for the tile and the main camera to show a live picture, then try again."
            if let window { alert.beginSheetModal(for: window) }
            return
        }
        let original = scene.look(slot)
        mixer.matchColor(target: source.buffer, look: original, reference: reference.buffer, referenceLook: ids.look) { [weak self] result in
            guard let self, let result, let current = self.colorReference(for: slot),
                  current.target == ids.target, current.reference == ids.reference, current.look == ids.look,
                  self.scene.look(slot) == original else { return }
            self.scene.setLook(slot, result)
            self.applyScene()
            self.lookPanel.refreshIfShowing()
        }
    }

    private func sourceSize(slot: Int) -> (Double, Double)? {
        guard let id = scene.slots[safe: slot] ?? nil, let pb = mixer.sources[id]?.frame.get() else { return nil }
        return (Double(CVPixelBufferGetWidth(pb)), Double(CVPixelBufferGetHeight(pb)))
    }

    private func tileRect(slot: Int) -> MixRect? {
        guard let ref = TileAssign.tiles(scene).first(where: { $0.slot == slot }) else { return nil }
        let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)
        return MixRect(x: ref.rect.x * W, y: ref.rect.y * H, w: ref.rect.w * W, h: ref.rect.h * H)
    }

    private func editLook(_ slot: Int, save: Bool = true, _ f: (inout TileLook) -> Void) {
        var l = scene.look(slot)
        f(&l)
        scene.setLook(slot, l)
        if save { applyScene() } else { mixer.setStudio(studio); updateStudioControls() }
        lookPanel.refreshIfShowing()
    }

    /// Scroll / pinch / menu zoom around (x, y) in output pixels.
    func zoomTile(slot: Int, factor: Double, x: Double, y: Double, done: Bool) {
        guard !scene.isLocked(slot) else { if done { NSSound.beep() }; return }
        guard let r = tileRect(slot: slot) else { return }
        let src = sourceSize(slot: slot) ?? (16, 9)
        editLook(slot, save: done) { l in
            let mode = LookGeometry.mode(l, framing: self.scene.framing[slot], sourcePrefersFill: true)
            LookGeometry.zoom(&l, factor: factor, at: x, y, sourceW: src.0, sourceH: src.1, in: r, mode: mode)
        }
        overlay.showZoomBadge(slot: slot, zoom: scene.look(slot).zoom)
    }

    func resetZoom(slot: Int) {
        guard !scene.isLocked(slot) else { NSSound.beep(); return }
        editLook(slot) { $0.resetZoomPan() }
    }

    private func slotOf(_ item: NSMenuItem) -> Int? { (item.representedObject as? [String: Any])?["slot"] as? Int }

    @objc private func zoomStep(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int, let f = info["factor"] as? Double,
              let r = tileRect(slot: slot) else { return }
        zoomTile(slot: slot, factor: f, x: r.midX, y: r.midY, done: true)
    }
    @objc private func setZoom(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int, let z = info["zoom"] as? Double else { return }
        let cur = scene.look(slot).zoom
        guard let r = tileRect(slot: slot), cur > 0 else { return }
        zoomTile(slot: slot, factor: z / cur, x: r.midX, y: r.midY, done: true)
    }
    @objc private func resetZoomItem(_ item: NSMenuItem) { if let s = slotOf(item) { resetZoom(slot: s) } }
    @objc private func openLookPanel(_ item: NSMenuItem) { if let s = slotOf(item) { lookPanel.show(slot: s, near: window) } }
    @objc private func colorStep(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int,
              let key = info["key"] as? String, let d = info["delta"] as? Double else { return }
        let absolute = info["absolute"] as? Bool ?? false
        editLook(slot) { l in
            switch key {
            case "brightness": l.brightness += d
            case "contrast": l.contrast += d
            case "saturation": l.saturation = absolute ? 0 : l.saturation + d
            case "warmth": l.warmth += d
            default: break
            }
        }
    }
    @objc private func resetColorItem(_ item: NSMenuItem) { if let s = slotOf(item) { editLook(s) { $0.resetColor() } } }
    @objc private func rotateTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int, let by = info["by"] as? Int else { return }
        editLook(slot) { $0.rotation = ($0.rotation + by) % 360 }
    }
    @objc private func flipTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int, let h = info["h"] as? Bool else { return }
        editLook(slot) { if h { $0.flipH.toggle() } else { $0.flipV.toggle() } }
    }
    @objc private func cropTile(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let slot = info["slot"] as? Int,
              let side = info["side"] as? String, let d = info["delta"] as? Double else { return }
        editLook(slot) { l in
            switch side {
            case "l": l.cropLeft += d
            case "r": l.cropRight += d
            case "t": l.cropTop += d
            case "b": l.cropBottom += d
            default: l.cropLeft = 0; l.cropRight = 0; l.cropTop = 0; l.cropBottom = 0
            }
        }
    }
    @objc private func resetTransformItem(_ item: NSMenuItem) { if let s = slotOf(item) { editLook(s) { $0.resetTransform() } } }
    @objc private func hideTile(_ item: NSMenuItem) { if let s = slotOf(item) { editLook(s) { $0.hidden.toggle() } } }
    @objc private func resetLookItem(_ item: NSMenuItem) { if let s = slotOf(item) { editLook(s) { $0 = TileLook() } } }

    @objc private func lockTileItem(_ item: NSMenuItem) { if let s = slotOf(item) { toggleLock(s) } }
    @objc private func positionItem(_ item: NSMenuItem) { if let s = slotOf(item) { showPositionSheet(slot: s) } }
    @objc private func sizePresetItem(_ item: NSMenuItem) {
        guard let info = item.representedObject as? [String: Any], let i = info["inset"] as? Int,
              let p = (info["preset"] as? String).flatMap(PipEditor.SizePreset.init(rawValue:)) else { return }
        setPreset(p, inset: i)
    }
    @objc private func addEmptyTileAction(_ item: NSMenuItem) { TileAssign.addEmptyTile(&scene); applyScene() }

    // MARK: v8.10 keyboard: menu bar with layout shortcuts and tile commands

    /// The menu bar. ⌘1…⌘9 and ⌘0 pick the ten layouts; ⌘] / ⌘[ pick a tile; ⌘K opens its ⋯ menu.
    /// There is an Edit menu so ⌘V works in the pairing-code box. No ⌘Q: quitting would turn the Zoom camera off.
    func makeMainMenu() -> NSMenu {
        let bar = NSMenu()
        func top(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = m; bar.addItem(i)
        }
        func item(_ t: String, _ a: Selector?, _ k: String = "", _ mods: NSEvent.ModifierFlags = [.command], target: AnyObject? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: k); i.keyEquivalentModifierMask = mods; i.target = target; return i
        }
        top("Webcam Mixer", [
            item("Hide Webcam Mixer", #selector(NSApplication.hide(_:)), "h"),
            .separator(),
            item("Close Window (the mix keeps running)", #selector(NSWindow.performClose(_:)), "w"),
            item("Quit Mixer (turns the Zoom camera off)", #selector(quitFromMenu), "", target: self),
        ])
        top("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        var layoutItems: [NSMenuItem] = []
        for (n, l) in MixLayout.allCases.enumerated() {
            let i = item(l.label, #selector(pickLayout(_:)), MixPanel.layoutKey(n) ?? "", target: self); i.tag = n; layoutItems.append(i)
        }
        layoutItems += [.separator(), item("Flip Diagonal", #selector(flipDiagonal), "f", [.command, .option], target: self),
                        item("Reset Layout", #selector(resetLayout), "r", [.command, .option], target: self)]
        top("Layout", layoutItems)
        let outputItem = item("Pause Zoom output", #selector(toggleZoomOutput), target: self)
        outputItem.toolTip = "Pause or resume sending the mixer picture to Zoom"
        zoomOutputItem = outputItem
        let editOverlaysItem = item("Effects & Overlays: Static & BRB…", #selector(editOverlays), target: self)
        editOverlaysItem.toolTip = "Edit the lower third, watermark, and Be Right Back card"
        let brb = item("Be Right Back", #selector(toggleBRB), "b", [.command, .option], target: self)
        brb.toolTip = "Cover or restore the live picture while cameras stay connected"
        brbItem = brb
        let privacy = item("Privacy (hide all cameras)", #selector(togglePrivacy), "p", [.command, .shift], target: self)
        privacy.toolTip = "The call sees a plain card until you turn this off"
        privacyItem = privacy
        top("Studio", [
            privacy,
            item("5-Second Preflight…", #selector(runPreflight), "r", [.command, .shift], target: self),
            item("Check Readiness…", #selector(checkReadiness), target: self),
            item("Private Clap Test…", #selector(runPrivateClapTest), target: self),
            .separator(),
            item("Studio Mode", #selector(toggleStudio), "s", [.command, .shift], target: self),
            item("Go Live", #selector(goLive), "\r", [.command, .shift], target: self),
            item("Discard Draft", #selector(discardDraft), target: self),
            item("Review Draft Changes…", #selector(reviewDraft), target: self),
            item("Recall Previous Scene", #selector(recallPrevious), "z", [.command, .option], target: self),
            .separator(),
            lowLoadMenuItem(),
            item("Rehearsal Mode (simulated cameras)…", #selector(toggleRehearsal(_:)), "", [], target: self),
            item("Simulate Camera Dropout", #selector(simulateDropout), "", [], target: self),
            .separator(),
            item("Record…", #selector(toggleStudioRecording), "r", [.command, .control], target: self),
            item("Add Marker", #selector(addStudioMarker), "m", [.command, .control], target: self),
            item("Add Named Marker…", #selector(addNamedStudioMarker), "m", [.command, .control, .shift], target: self),
            item("Recordings…", #selector(showRecordingBrowser), target: self),
            .separator(), editOverlaysItem,
            item("Dex Facade…", #selector(editFacade), target: self),
            item("Advance Facade stage", #selector(advanceFacade), target: self),
            item("Pause / resume Facade", #selector(pauseFacade), target: self),
            item("Hide Facade now", #selector(hideFacadeNow), "e", [.command, .option], target: self),
            brb, outputItem,
        ])
        let scenesRoot = NSMenuItem(title: "Scenes", action: nil, keyEquivalent: "")
        let scenesMenu = NSMenu(title: "Scenes")
        scenesMenu.delegate = self
        scenesMenu.autoenablesItems = false
        scenesRoot.submenu = scenesMenu
        bar.addItem(scenesRoot)
        let guidesRoot = NSMenuItem(title: "Guides", action: nil, keyEquivalent: "")
        let guidesMenu = NSMenu(title: "Guides")
        for g in SafeGuide.allCases {
            let i = item(g.label, #selector(toggleSafeGuide(_:)), "", [], target: self); i.representedObject = g.rawValue
            i.state = overlay.safeGuides.contains(g) ? .on : .off
            guidesMenu.addItem(i)
        }
        guidesMenu.addItem(.separator())
        guidesMenu.addItem(item("Hide All Guides", #selector(clearSafeGuides), "", [], target: self))
        guidesRoot.submenu = guidesMenu
        bar.addItem(guidesRoot)
        top("Tile", [
            item("Select Next Tile", #selector(selectNextTile), "]", target: self),
            item("Select Previous Tile", #selector(selectPreviousTile), "[", target: self),
            item("Add Next Tile to Selection", #selector(extendSelectionNext), "]", [.command, .shift], target: self),
            .separator(),
            item("Open Tile Menu (⋯)", #selector(openTileMenuFromKeyboard), "k", target: self),
            item("Adjust This Feed… (sliders)", #selector(adjustSelectedFeed), "e", target: self),
            item("Make Main / On Air", #selector(makeSelectedMain), "m", [.command, .option], target: self),
            item("Lock or Unlock Tile", #selector(lockSelectedTile), "l", [.command, .option], target: self),
            item("Position and Size…", #selector(positionSelectedTile), "p", [.command, .option], target: self),
            .separator(),
            item("Zoom In", #selector(zoomSelectedIn), "=", target: self),
            item("Zoom Out", #selector(zoomSelectedOut), "-", target: self),
            item("Reset Zoom and Position", #selector(resetSelectedZoom), "0", [.command, .option], target: self),
        ])
        let win = NSMenu(title: "Window")
        win.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        win.addItem(.separator())
        win.addItem(item("Command Palette…", #selector(showPalette), "k", [.command, .shift], target: self))
        let compact = item("Compact Mode (preview and live controls only)", #selector(toggleCompact(_:)), "c", [.command, .option], target: self)
        compact.state = UserDefaults.standard.bool(forKey: "mixerCompact") ? .on : .off
        win.addItem(compact)
        win.addItem(item("Fit Mixer to Display", #selector(fitMixerToDisplay), "f", [.command, .control], target: self))
        win.addItem(item("Reset Window Position", #selector(resetWindowPosition), "", [], target: self))
        let director = item("Director Workspace (draft and program side by side)", #selector(toggleDirector(_:)), "d", [.command, .control], target: self)
        director.state = UserDefaults.standard.bool(forKey: "mixerDirector") ? .on : .off
        win.addItem(director)
        win.addItem(.separator())
        win.addItem(item("Magnify Editor", #selector(editorZoomIn), "=", [.command, .control], target: self))
        win.addItem(item("Reduce Editor Magnification", #selector(editorZoomOut), "-", [.command, .control], target: self))
        win.addItem(item("Fit Editor", #selector(editorZoomFit), "0", [.command, .control], target: self))
        win.addItem(.separator())
        win.addItem(item("Keyboard Shortcuts…", #selector(showShortcutEditor), "k", [.command, .option], target: self))
        win.addItem(item("Devices…", #selector(showDeviceManager), "", [], target: self))
        win.addItem(.separator())
        win.addItem(item("Program Monitor (what the call sees)", #selector(toggleProgramMonitor), "p", [.command, .control], target: self))
        win.addItem(item("Inspect Selected Camera", #selector(inspectSelected), "i", [.command, .option], target: self))
        let help = NSMenu(title: "Help")
        help.addItem(item("Test Microphone…", #selector(testMicrophone), "", [], target: self))
        help.addItem(.separator())
        help.addItem(item("Reset Some Settings…", #selector(resetSomeSettings), "", [], target: self))
        help.addItem(.separator())
        help.addItem(item("Save Diagnostic Report…", #selector(saveDiagnostics), "", [], target: self))
        help.addItem(item("Copy Diagnostic Report", #selector(copyDiagnostics), "", [], target: self))
        let hi = NSMenuItem(title: "Help", action: nil, keyEquivalent: ""); hi.submenu = help; bar.addItem(hi)
        NSApp.helpMenu = help
        let wi = NSMenuItem(title: "Window", action: nil, keyEquivalent: ""); wi.submenu = win; bar.addItem(wi)
        NSApp.windowsMenu = win
        return bar
    }

    /// The tile keyboard commands act on: the one picked with ⌘] / ⌘[, else the main tile, else the first.
    private var activeSlot: Int? {
        let shown = TileAssign.tiles(scene).map { $0.slot }
        if let s = overlay.selectedSlot, shown.contains(s) { return s }
        if shown.contains(scene.program) { return scene.program }
        return shown.first
    }

    private func announce(_ slot: Int) {
        var name = "empty"
        if let id = scene.slots[safe: slot] ?? nil { name = sourceTitle(id, choices.first(where: { $0.id == id })?.label ?? id) }
        let text = "Tile \(Self.slotNames[safe: slot] ?? "?"): " + name
        overlay.showBadge(slot: slot, text: text)
        overlay.setAccessibilityValue(text)
        NSAccessibility.post(element: overlay, notification: .valueChanged)
    }

    @objc private func pickLayout(_ item: NSMenuItem) {
        guard MixLayout.allCases.indices.contains(item.tag) else { return }
        scene.layout = MixLayout.allCases[item.tag]
        applyScene()
    }
    private func stepTile(_ by: Int) {
        guard let s = MixPanel.step(from: overlay.selectedSlot, through: TileAssign.tiles(scene).map { $0.slot }, by: by) else { NSSound.beep(); return }
        overlay.selectedSlot = s
        window?.makeFirstResponder(overlay)                  // arrow keys nudge the picked tile
        positionToolbar()
        announce(s)
    }
    @objc private func selectNextTile() { stepTile(1) }
    @objc private func selectPreviousTile() { stepTile(-1) }
    @objc private func openTileMenuFromKeyboard() {
        guard let slot = activeSlot, let ref = TileAssign.tiles(scene).first(where: { $0.slot == slot }) else { NSSound.beep(); return }
        overlay.selectedSlot = slot
        let b = TileAssign.button(ref, in: scene), c = overlay.map.point(x: b.x, y: b.y)
        showTileMenu(slot: slot, at: NSPoint(x: c.x, y: c.y))
    }
    @objc private func adjustSelectedFeed() {
        guard let slot = activeSlot, scene.slots[safe: slot] ?? nil != nil else { NSSound.beep(); return }
        lookPanel.show(slot: slot, near: window)
    }
    @objc private func makeSelectedMain() {
        guard let slot = activeSlot else { return }
        TileAssign.makeMain(&scene, slot: slot)
        applyScene()
    }
    private func zoomSelected(_ f: Double) {
        guard let slot = activeSlot, scene.slots[safe: slot] ?? nil != nil, let r = tileRect(slot: slot) else { NSSound.beep(); return }
        zoomTile(slot: slot, factor: f, x: r.midX, y: r.midY, done: true)
    }
    @objc private func zoomSelectedIn() { zoomSelected(1.25) }
    @objc private func zoomSelectedOut() { zoomSelected(0.8) }
    @objc private func resetSelectedZoom() { if let s = activeSlot { resetZoom(slot: s) } }

    @objc private func flipDiagonal() { MixEdit.flipDiagonal(&scene); applyScene() }
    @objc private func resetLayout() { scene.resetLayout(); applyScene() }

    @objc private func layoutChanged() {
        scene.layout = MixLayout.allCases[max(0, layoutPicker.indexOfSelectedItem)]
        applyScene()
    }

    @objc private func cornerChanged() {
        scene.corner = PipCorner.allCases[max(0, cornerPicker.selectedSegment)]
        MixEdit.clearPip(&scene)      // dragged PiP windows go back to the picked corner
        applyScene()
    }

    @objc private func framingChanged(_ sender: NSPopUpButton) {
        let f = MixFraming.allCases[max(0, sender.indexOfSelectedItem)]
        scene.framing[sender.tag] = f == .auto ? nil : f
        applyScene()
    }

    @objc private func transitionChanged() {
        scene.transition = transitionPicker.selectedSegment == 0 ? .cut : .fade
        applyScene()
    }

    @objc private func programChanged() {
        scene.program = max(0, programPicker.selectedSegment)
        applyScene()
    }

    @objc private func slotChanged(_ sender: NSPopUpButton) {
        scene.slots[sender.tag] = sender.selectedItem?.representedObject as? String
        applyScene()
    }

    @objc private func refreshChoices() { rebuildChoices(); applyScene(save: false) }

    // MARK: Android cameras

    private func browseAndroid() {
        let b = NWBrowser(for: .bonjour(type: ShareDefaults.serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint { return name }
                return nil
            }
            DispatchQueue.main.async { self?.discovered = Set(names) }
        }
        b.start(queue: .main)
        browser = b
    }

    @objc private func addAndroid(_ sender: NSButton) {
        let menu = NSMenu()
        let names = discovered.sorted()
        if names.isEmpty {
            let i = NSMenuItem(title: "No camera found. On the phone/tablet: DexCast → Camera → Start.", action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        for n in names {
            let i = NSMenuItem(title: n + (savedAndroid().contains(n) ? "  ✓" : ""), action: #selector(pickAndroid(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = n
            menu.addItem(i)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func pickAndroid(_ item: NSMenuItem) {
        guard let bonjour = item.representedObject as? String else { return }
        let src = androids[bonjour] ?? makeAndroid(bonjour)
        if !AndroidCameraSource.isPaired(bonjour) && !askCode(for: src, name: src.name) { return }
        var list = savedAndroid()
        if !list.contains(bonjour) { list.append(bonjour); UserDefaults.standard.set(list, forKey: Self.androidKey) }
        rebuildChoices()
        // v8.4: the new camera takes the first EMPTY slot (it used to replace slot A, so adding the tablet
        // after the phone dropped the phone), and two cameras on Single switch to Side by side.
        if scene.add(src.id) == nil { scene.slots[scene.slots.count - 1] = src.id }
        mixer.drop(src.id)   // restart with the code if it was waiting
        applyScene()
    }

    private var askingCode = Set<String>()

    /// Asks once at a time per camera; on a valid code the source restarts with it.
    private func requestCode(for src: AndroidCameraSource, name: String) {
        guard UIGuard.check("requestCode"), !askingCode.contains(src.id) else { return }
        askingCode.insert(src.id)
        defer { askingCode.remove(src.id) }
        _ = askCode(for: src, name: name)
    }

    @discardableResult
    private func askCode(for src: AndroidCameraSource, name: String) -> Bool {
        guard UIGuard.check("askCode") else { return false }
        let a = NSAlert()
        a.messageText = "Pair \(name)"
        a.informativeText = "Type the 6-digit code shown on \(name) (DexCast → Camera). Only needed the first time."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 160, height: 24))
        field.placeholderString = "123456"
        field.setAccessibilityLabel("6-digit pairing code")
        a.accessoryView = field
        a.addButton(withTitle: "Pair")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        // v8.9: a wrong code used to close the box silently; now it says what's wrong and asks again.
        var code: String?
        while code == nil {
            guard a.runModal() == .alertFirstButtonReturn else { return false }
            code = MixPanel.pairCode(field.stringValue)
            if code == nil {
                a.informativeText = "That code needs exactly 6 numbers (for example 123456). Check \(name) (DexCast → Camera) and type it again."
                field.stringValue = ""
            }
        }
        src.pairCode = code!
        if mixer.sources[src.id] != nil { src.start() }
        return true
    }

    @objc private func flipAndroid(_ sender: NSButton) {
        let live = mixer.sources.values.compactMap { $0 as? AndroidCameraSource }.filter { canChangeCamera($0.id) }
        if live.count == 1 { live[0].camera("flip"); return }
        let menu = NSMenu()
        for s in live {
            let i = NSMenuItem(title: "Flip \(s.name)", action: #selector(flipOne(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = s.id
            menu.addItem(i)
        }
        if live.isEmpty { menu.addItem(withTitle: "No Android camera is in use", action: nil, keyEquivalent: "") }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func flipOne(_ item: NSMenuItem) {
        guard let id = item.representedObject as? String, canChangeCamera(id) else { return }
        (mixer.sources[id] as? AndroidCameraSource)?.camera("flip")
    }

    // MARK: status

    private func showOutput(_ name: String?, _ err: String) {
        guard UIGuard.check("showOutput") else { return }
        let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        if let n = name {
            outputLabel.attributedStringValue = Symbols.line("checkmark.circle.fill", .systemGreen,
                "Output camera: “\(n)”. In Zoom, Brave Talk or Jitsi choose “\(n)” as the camera.", font: font, textColor: .systemGreen)
        } else if err == "no-virtual-camera" {
            outputLabel.attributedStringValue = Symbols.line("exclamationmark.triangle.fill", .systemOrange, """
            No virtual camera on this Mac yet, so only this preview shows the mix. One-time setup (free): \
            install OBS Studio, open it, click “Start Virtual Camera”, allow it in System Settings → General → \
            Login Items & Extensions → Camera Extensions, then stop it and quit OBS. DexCast finds it by itself (OBS doesn't need to run).
            """, font: font, textColor: .systemOrange)
        } else {
            outputLabel.attributedStringValue = Symbols.line("exclamationmark.triangle.fill", .systemOrange, "Output: \(err)", font: font, textColor: .systemOrange)
        }
    }

    /// M07: once a second, match each network camera's quality to where it appears (live and, in Studio Mode,
    /// the draft being prepared, so a camera is already sharp before Go Live). Hysteresis lives in FeedPlanner.
    private func planFeeds() {
        let android = mixer.sources.compactMap { $0.value as? AndroidCameraSource }
        let ids = android.map { $0.id }
        let demand = FeedDemand.from(live: studio.liveScene, draft: studio.enabled ? studio.draftScene : nil)
        let changes = feedPlanner.update(demand: demand, sources: ids, now: CACurrentMediaTime())
        for src in android { if let t = changes[src.id] { src.setFeedPreset(t.preset) } }
    }

    // MARK: Phone/tablet microphone

    private let micLabel = NSTextField(wrappingLabelWithString: "")
    private let micLevel = NSLevelIndicator()
    private var clapTimer: Timer?

    /// Keeps the router's Privacy/Rehearsal state in step (fails closed) and shows one honest status line.
    private func refreshMic() {
        let mic = MicRoute.shared
        mic.setBlocked(privacy: privacyOn, rehearsal: rehearsing != nil)
        let src = mic.routing.source
        let name = src.map { id in sourceTitle(id, choices.first { $0.id == id }?.label ?? String(id.dropFirst("android:".count))) }
        let status = mic.status(sourceName: name)
        let meter = mic.inputMeter()
        micLevel.isHidden = meter == nil
        micLevel.doubleValue = meter?.level ?? 0
        micLevel.setAccessibilityHelp(meter?.text)
        micLabel.isHidden = status == nil
        if let status {
            let t = meter.map { status + " · " + $0.text } ?? status
            let live = t.contains(" → ") && !t.contains("no sound") && !t.contains("silenced")
            micLabel.attributedStringValue = Symbols.line(live ? "mic.fill" : "mic.slash", live ? .systemRed : .secondaryLabelColor, t,
                                                          font: .systemFont(ofSize: 12, weight: .medium))
            micLabel.setAccessibilityValue(t)
        }
    }

    @objc private func runPrivateClapTest() {
        guard let w = window, w.isVisible, studioRecording == nil, rehearsing == nil,
              privacyOn, clapTimer == nil, let source = MicRoute.shared.routing.source,
              let camera = mixer.sources[source] as? AndroidCameraSource,
              let frame = camera.frame.latest(), CACurrentMediaTime() - frame.time < 0.8 else {
            showNotice("Clap test: turn on Privacy, stop recording, and select a live phone or tablet camera and its microphone.")
            return
        }
        let alert = NSAlert()
        alert.messageText = "Private clap test"
        alert.informativeText = "Keep Privacy on. Hold the device still. When the test starts, clap once in the center of its camera view, then stay still. DexCast saves nothing and reports only the Mac’s estimated audio and picture arrival difference, not the call’s timing."
        alert.addButton(withTitle: "Start five-second test")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: w) { [weak self] answer in
            guard let self, answer == .alertFirstButtonReturn, self.privacyOn, self.studioRecording == nil,
                  self.rehearsing == nil, self.clapTimer == nil else { return }
            guard MicRoute.shared.beginPrivateClap(source: source) else {
                self.showNotice("No incoming microphone packets. On the paired device, enable Send microphone to the Mac and try again.")
                return
            }
            self.showNotice("Testing for five seconds. Clap once, then hold still.")
            self.clapTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); MicRoute.shared.cancelPrivateClap(); return }
                let mic = MicRoute.shared
                if let result = mic.takePrivateClap() {
                    timer.invalidate(); self.clapTimer = nil
                    switch result {
                    case .unclear:
                        self.showNotice("Clap test was inconclusive. Keep the camera still, then try one clear clap in the center.")
                    case .estimate(let ms):
                        let detail = ms == 0 ? "Audio and picture arrived together at this resolution."
                            : "Audio arrived about \(abs(ms)) ms \(ms > 0 ? "after" : "before") the picture."
                        self.showNotice(detail + " Mac arrival estimate only; the call was not measured.")
                    }
                } else if !mic.privateClapInProgress {
                    timer.invalidate(); self.clapTimer = nil
                    self.showNotice("Clap test canceled because the microphone or Privacy changed.")
                }
            }
        }
    }

    private func cancelPrivateClapTest() {
        clapTimer?.invalidate(); clapTimer = nil
        MicRoute.shared.cancelPrivateClap()
    }

    @objc private func useMicItem(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? [String: Any])?["id"] as? String else { return }
        let turnOn = MicRoute.shared.routing.source != id
        for (b, src) in androids { src.micOn = turnOn && "android:" + b == id }
        MicRoute.shared.setSource(turnOn ? id : nil)
        Status.emit(["event": "mixer-mic", "source": turnOn ? id : ""])
        if turnOn {
            let name = sourceTitle(id, choices.first { $0.id == id }?.label ?? id)
            showNotice(MicRoute.shared.routing.outputUID == nil
                ? "Using \(name)'s microphone. Choose where to send it: tile menu ▸ Send Microphone To. On \(name), turn on “Send microphone to the Mac”."
                : "Using \(name)'s microphone. On \(name), turn on “Send microphone to the Mac” if it's off.")
        }
        refreshMic()
    }

    @objc private func micOutputItem(_ sender: NSMenuItem) {
        guard let uid = (sender.representedObject as? [String: Any])?["uid"] as? String,
              let dev = MicRoute.outputDevices().first(where: { $0.uid == uid }) else { NSSound.beep(); return }
        MicRoute.shared.setOutput(dev)
        refreshMic()
    }

    @objc private func chooseDraftMicrophone(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? [String: Any])?["id"] as? String else { return }
        if !studio.enabled { toggleStudio() }
        guard studio.enabled else { return }
        let chosen = id == "" ? DexSceneAudioSource.off : DexSceneAudioSource.remote(deviceID: id).normalized
        scene.audioSource = chosen
        applyScene(save: false)
        showNotice(chosen == .off ? "Draft microphone: Off." : "Draft microphone saved. No microphone was started.")
    }

    private func addMicItems(to menu: NSMenu, id: String) {
        let route = MicRoute.shared.routing
        addMenuItem(menu, "Use This Device's Microphone", #selector(useMicItem(_:)), info: ["id": id], checked: route.source == id)
        addMenuItem(menu, "Choose This Mic for Draft", #selector(chooseDraftMicrophone(_:)),
                    info: ["id": id], checked: scene.audioSource == .remote(deviceID: id))
        addMenuItem(menu, "Turn Draft Microphone Off", #selector(chooseDraftMicrophone(_:)),
                    info: ["id": ""], checked: scene.audioSource == DexSceneAudioSource.off)
        let root = NSMenuItem(title: "Send Microphone To", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "Send Microphone To")
        sub.autoenablesItems = false
        let devices = MicRoute.outputDevices().sorted { MicRouting.looksLikeLoopback($0.name) && !MicRouting.looksLikeLoopback($1.name) }
        for d in devices {
            let tag = MicRouting.looksLikeLoopback(d.name) ? "  (call apps can use it as a microphone)" : "  (speaker: you'd hear it, the call wouldn't)"
            addMenuItem(sub, d.name + tag, #selector(micOutputItem(_:)), info: ["uid": d.uid], checked: route.outputUID == d.uid)
        }
        if !devices.contains(where: { MicRouting.looksLikeLoopback($0.name) }) {
            let n = NSMenuItem(title: "No loopback device found. Install one once (for example the free BlackHole 2ch), then pick it here and as the call app's microphone.", action: nil, keyEquivalent: "")
            n.isEnabled = false; sub.addItem(n)
        }
        root.submenu = sub; menu.addItem(root)
    }

    @objc private func feedPinItem(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: Any], let id = info["id"] as? String else { return }
        feedPlanner.pinned[id] = (info["t"] as? Int).flatMap(FeedTier.init(rawValue:))
        var stored: [String: Int] = [:]
        for (k, v) in feedPlanner.pinned { stored[k] = v.rawValue }
        UserDefaults.standard.set(stored, forKey: "feedPins")
        planFeeds()
    }

    private func refreshSources() {
        let list = mixer.sources.values.sorted { $0.name < $1.name }
        guard !list.isEmpty else {
            sourcesLabel.attributedStringValue = Symbols.line("video.slash", .secondaryLabelColor, "No camera in use yet. Click ⋯ on a tile to pick one.",
                                                              font: .systemFont(ofSize: 12), textColor: .secondaryLabelColor)
            sourcesLabel.toolTip = nil
            return
        }
        let out = NSMutableAttributedString()
        for (n, src) in list.enumerated() {
            let color: NSColor
            switch CameraStatusKind.of(src.status) { case .live: color = .systemGreen; case .waiting: color = .systemYellow; case .problem: color = .systemOrange }
            if n > 0 { out.append(NSAttributedString(string: "    ")) }
            out.append(Symbols.line("circle.fill", color, "\(src.name): \(src.status)", font: .systemFont(ofSize: 12), textColor: .secondaryLabelColor, symbolScale: 0.6))
        }
        sourcesLabel.attributedStringValue = out
        sourcesLabel.toolTip = list.map { "\($0.name): \($0.status)" }.joined(separator: "\n")
    }
}

private final class MixerControlsGrip: NSView {
    var onResize: ((CGFloat) -> Void)?
    private var previous: CGFloat?
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        previous = event.locationInWindow.y
    }
    override func mouseDragged(with event: NSEvent) {
        let y = event.locationInWindow.y
        if let p = previous { onResize?(y - p) }
        previous = y
    }
    override func mouseUp(with event: NSEvent) { previous = nil }
    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126: onResize?(24)
        case 125: onResize?(-24)
        default: super.keyDown(with: event)
        }
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    override func accessibilityPerformIncrement() -> Bool { onResize?(24); return true }
    override func accessibilityPerformDecrement() -> Bool { onResize?(-24); return true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let y = bounds.midY
        NSColor.separatorColor.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: y, width: bounds.width, height: 1)).fill()
        let thumb = NSRect(x: bounds.midX - 18, y: y - 2, width: 36, height: 5)
        if window?.firstResponder === self { NSColor.keyboardFocusIndicatorColor.setFill() }
        else { NSColor.secondaryLabelColor.setFill() }
        NSBezierPath(roundedRect: thumb, xRadius: 2.5, yRadius: 2.5).fill()
    }
}

/// NSClipView whose origin is the top-left, so the controls scroll from the top.
// MARK: - Confidence release, everyday studio (Q09/Q10/Q16/Q22–Q25/Q28/Q29/Q31–Q33, M01)

extension MixerAppDelegate: NSMenuDelegate {
    /// The Scenes menu is rebuilt each time it opens, so it always shows the current library.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu.title == "Scenes" else { return }
        menu.removeAllItems()
        func add(_ m: NSMenu, _ t: String, _ a: Selector, _ id: String? = nil, enabled: Bool = true, checked: Bool = false) {
            let i = NSMenuItem(title: t, action: a, keyEquivalent: ""); i.target = self; i.representedObject = id
            i.isEnabled = enabled; i.state = checked ? .on : .off; m.addItem(i)
        }
        func header(_ t: String) -> NSMenuItem {
            if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: t) }
            let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
        }
        add(menu, "Save Current Scene As…", #selector(saveSceneAs))
        let prev = NSMenuItem(title: "Preview Previous Scene", action: #selector(previewPreviousCard), keyEquivalent: "[")
        let next = NSMenuItem(title: "Preview Next Scene", action: #selector(previewNextCard), keyEquivalent: "]")
        for i in [prev, next] {
            i.target = self
            i.keyEquivalentModifierMask = [.command, .control]
            i.isEnabled = !library.scenes.isEmpty
            menu.addItem(i)
        }
        menu.addItem(.separator())
        let pinned = library.pinned
        if !pinned.isEmpty {
            menu.addItem(header("Pinned"))
            for (n, sc) in pinned.enumerated() {
                let i = NSMenuItem(title: sc.name, action: #selector(previewLibraryItem(_:)), keyEquivalent: n < 9 ? String(n + 1) : "")
                i.keyEquivalentModifierMask = [.command, .control]; i.target = self; i.representedObject = sc.id; menu.addItem(i)
            }
        }
        let recent = library.recentScenes.filter { $0.pinned != true }
        if !recent.isEmpty {
            menu.addItem(header("Recent"))
            for sc in recent.prefix(5) { add(menu, sc.name, #selector(previewLibraryItem(_:)), sc.id) }
        }
        let all = NSMenu(); all.autoenablesItems = false
        for sc in library.scenes {
            let sub = NSMenu(); sub.autoenablesItems = false
            add(sub, "Preview", #selector(previewLibraryItem(_:)), sc.id)
            add(sub, "Update to Current Scene", #selector(updateLibraryScene(_:)), sc.id)
            add(sub, sc.pinned == true ? "Unpin" : "Pin", #selector(pinLibraryScene(_:)), sc.id, checked: sc.pinned == true)
            add(sub, "Rename…", #selector(renameLibraryScene(_:)), sc.id)
            add(sub, "Duplicate", #selector(duplicateLibraryScene(_:)), sc.id)
            add(sub, "Move Up", #selector(moveLibrarySceneUp(_:)), sc.id, enabled: library.scenes.first?.id != sc.id)
            add(sub, "Move Down", #selector(moveLibrarySceneDown(_:)), sc.id, enabled: library.scenes.last?.id != sc.id)
            sub.addItem(.separator())
            add(sub, "Delete (can be restored)", #selector(deleteLibraryScene(_:)), sc.id)
            let it = NSMenuItem(title: sc.name + (sc.example == true ? "  (example)" : ""), action: nil, keyEquivalent: ""); it.submenu = sub
            all.addItem(it)
        }
        if library.scenes.isEmpty { let e = NSMenuItem(title: "No saved scenes yet", action: nil, keyEquivalent: ""); e.isEnabled = false; all.addItem(e) }
        let allItem = NSMenuItem(title: "All Scenes", action: nil, keyEquivalent: ""); allItem.submenu = all
        menu.addItem(.separator()); menu.addItem(allItem)
        if !library.trash.isEmpty {
            let tr = NSMenu(); tr.autoenablesItems = false
            for sc in library.trash.reversed() { add(tr, sc.name, #selector(restoreLibraryScene(_:)), sc.id) }
            let ti = NSMenuItem(title: "Restore Deleted Scene", action: nil, keyEquivalent: ""); ti.submenu = tr
            menu.addItem(ti)
        }
        menu.addItem(.separator())
        add(menu, "Add Example Scenes", #selector(addExampleScenes))
        add(menu, "Export Scenes…", #selector(exportScenes), enabled: !library.scenes.isEmpty)
        add(menu, "Import Scenes…", #selector(importScenesAction))
    }

    // MARK: tile menu: arrange, looks

    func addArrangeItems(to menu: NSMenu, slot: Int) {
        let current = scene.slots[safe: slot] ?? nil
        let locked = scene.isLocked(slot)
        let names = Self.slotNames
        menu.addItem(.separator())
        // Q09 swap the cameras of two tiles; positions and looks stay where they are.
        let others = TileAssign.tiles(scene).map { $0.slot }.filter { $0 != slot }
        if !others.isEmpty {
            let sw = NSMenu(); sw.autoenablesItems = false
            for o in others {
                let who = (scene.slots[o]).map { id in sourceTitle(id, choices.first { $0.id == id }?.label ?? id) } ?? "empty"
                addMenuItem(sw, "Tile \(names[safe: o] ?? "?"): \(who)", #selector(swapTilesItem(_:)), info: ["slot": slot, "other": o],
                            enabled: current != nil || scene.slots[o] != nil)
            }
            let i = NSMenuItem(title: "Swap Camera With", action: nil, keyEquivalent: ""); i.submenu = sw; menu.addItem(i)
        }
        // Q22 stacking (PiP windows only).
        if let pos = PipEditor.stackPosition(scene, slot: slot), pos.count > 1 {
            let st = NSMenu(); st.autoenablesItems = false
            for m in StackMove.allCases {
                let can = !locked && ((m == .forward || m == .front) ? pos.index < pos.count : pos.index > 1)
                addMenuItem(st, m.label, #selector(restackItem(_:)), info: ["slot": slot, "move": m.rawValue], enabled: can)
            }
            let i = NSMenuItem(title: "Arrange (layer \(pos.index) of \(pos.count))", action: nil, keyEquivalent: ""); i.submenu = st; menu.addItem(i)
        }
        // Q24 align every other window to this one.
        if scene.layout == .pip, PipEditor.inset(ofSlot: slot, in: scene) != nil {
            let insets = Array(scene.visibleSlots().dropFirst())
            if insets.count >= 2 {
                let al = NSMenu(); al.autoenablesItems = false
                for a in PipEditor.Align.allCases { addMenuItem(al, a.label, #selector(alignItem(_:)), info: ["slot": slot, "align": a.rawValue]) }
                addMenuItem(al, "Match Size to This Window", #selector(matchSizeItem(_:)), info: ["slot": slot])
                if insets.count >= 3 {
                    al.addItem(.separator())
                    addMenuItem(al, "Distribute Horizontally", #selector(distributeItem(_:)), info: ["slot": slot, "h": true])
                    addMenuItem(al, "Distribute Vertically", #selector(distributeItem(_:)), info: ["slot": slot, "h": false])
                }
                let multi = overlay.extraSelection.count >= 1 && overlay.selectedSlot == slot
                let i = NSMenuItem(title: multi ? "Align Selected Windows" : "Align Other Windows", action: nil, keyEquivalent: ""); i.submenu = al; menu.addItem(i)
            }
        }
        // Q23 duplicate.
        addMenuItem(menu, "Duplicate Tile", #selector(duplicateTileItem(_:)), info: ["slot": slot],
                    enabled: current != nil && scene.layout != .single && TileAssign.tiles(scene).count < scene.layout.slots)
        // Q10 copy / paste look.
        addMenuItem(menu, "Compare Look (before / after)…", #selector(compareLookItem(_:)), info: ["slot": slot], enabled: current != nil && comparing == nil)
        addMenuItem(menu, "Copy Look", #selector(copyLookItem(_:)), info: ["slot": slot], enabled: current != nil)
        let pm = NSMenu(); pm.autoenablesItems = false
        addMenuItem(pm, "Everything", #selector(pasteLookItem(_:)), info: ["slot": slot, "parts": LookClipboard.Part.allCases.map(\.rawValue)], enabled: lookClip != nil)
        pm.addItem(.separator())
        for p in LookClipboard.Part.allCases {
            let blocked = locked && (p == .crop || p == .rotation || p == .framing)
            addMenuItem(pm, p.label + " only", #selector(pasteLookItem(_:)), info: ["slot": slot, "parts": [p.rawValue]], enabled: lookClip != nil && !blocked)
        }
        let pi = NSMenuItem(title: "Paste Look", action: nil, keyEquivalent: ""); pi.submenu = pm; pi.isEnabled = lookClip != nil && current != nil
        menu.addItem(pi)
        // Q28 look presets.
        let lp = NSMenu(); lp.autoenablesItems = false
        for p in lookPresets.presets { addMenuItem(lp, p.name, #selector(applyLookPresetItem(_:)), info: ["slot": slot, "name": p.name], enabled: !locked) }
        if !lookPresets.presets.isEmpty { lp.addItem(.separator()) }
        addMenuItem(lp, "Save This Look as Preset…", #selector(saveLookPresetItem(_:)), info: ["slot": slot], enabled: current != nil)
        if !lookPresets.presets.isEmpty {
            let del = NSMenu(); del.autoenablesItems = false
            for p in lookPresets.presets { addMenuItem(del, p.name, #selector(deleteLookPresetItem(_:)), info: ["name": p.name]) }
            let di = NSMenuItem(title: "Delete Preset", action: nil, keyEquivalent: ""); di.submenu = del; lp.addItem(di)
        }
        let li = NSMenuItem(title: "Look Presets", action: nil, keyEquivalent: ""); li.submenu = lp; menu.addItem(li)
    }

    private func info(_ item: NSMenuItem) -> [String: Any] { item.representedObject as? [String: Any] ?? [:] }

    @objc func swapTilesItem(_ item: NSMenuItem) {
        guard let a = info(item)["slot"] as? Int, let b = info(item)["other"] as? Int else { return }
        guard TileAssign.swap(&scene, a, b) else { NSSound.beep(); return }
        applyScene()
    }
    @objc func restackItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int, let m = (info(item)["move"] as? String).flatMap(StackMove.init(rawValue:)) else { return }
        guard PipEditor.restack(&scene, slot: slot, m) else { NSSound.beep(); return }
        applyScene()
    }
    @objc func alignItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int, let a = (info(item)["align"] as? String).flatMap(PipEditor.Align.init(rawValue:)) else { return }
        guard PipEditor.align(&scene, slots: arrangeTargets(reference: slot), a) else { showNotice("Nothing to move: the other windows are already aligned or locked."); return }
        applyScene()
    }
    @objc func matchSizeItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int else { return }
        guard PipEditor.matchSize(&scene, slots: arrangeTargets(reference: slot)) else { showNotice("Nothing to resize: the windows already match or are locked."); return }
        applyScene()
    }
    @objc func distributeItem(_ item: NSMenuItem) {
        guard let h = info(item)["h"] as? Bool, let slot = info(item)["slot"] as? Int else { return }
        guard PipEditor.distribute(&scene, slots: arrangeTargets(reference: slot), horizontal: h) else { NSSound.beep(); return }
        applyScene()
    }
    @objc func duplicateTileItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int else { return }
        guard let n = TileAssign.duplicate(&scene, slot: slot) else { showNotice("No free tile in this layout. Pick a layout with more tiles first."); return }
        overlay.selectedSlot = n
        applyScene()
    }
    @objc func copyLookItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int else { return }
        lookClip = LookClipboard(look: scene.look(slot))
        showNotice("Look copied from tile \(Self.slotNames[safe: slot] ?? "?"). Use Paste Look on another tile.")
    }
    @objc func pasteLookItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int, var clip = lookClip, let parts = info(item)["parts"] as? [String] else { return }
        clip.parts = Set(parts.compactMap(LookClipboard.Part.init(rawValue:)))
        if scene.isLocked(slot) { clip.parts.subtract([.crop, .rotation, .framing]) }
        let out = clip.paste(onto: scene.look(slot))
        guard out != scene.look(slot) else { return }
        scene.setLook(slot, out)
        applyScene()
    }
    @objc func applyLookPresetItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int, let name = info(item)["name"] as? String,
              !scene.isLocked(slot), let l = lookPresets.apply(name, to: scene.look(slot)) else { return }
        scene.setLook(slot, l)
        applyScene()
    }
    @objc func saveLookPresetItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int else { return }
        let look = scene.look(slot)
        askName(title: "Save look as preset", message: "Applies color, crop, rotation and zoom to any tile later.", initial: "") { [weak self] name in
            guard let self = self else { return }
            guard self.lookPresets.save(name, look) else { NSSound.beep(); return }
            self.saveLookPresets()
        }
    }
    @objc func deleteLookPresetItem(_ item: NSMenuItem) {
        guard let name = info(item)["name"] as? String else { return }
        lookPresets.remove(name)
        saveLookPresets()
        showNotice("Deleted the look preset “\(name)”.")
    }
    private func saveLookPresets() {
        do { try lookPresetStore.save(lookPresets) } catch { showNotice("Couldn't save look presets: \(error.localizedDescription)") }
    }

    /// One-line text sheet. Calls back only on OK with a non-empty answer.
    private func askName(title: String, message: String, initial: String, allowEmpty: Bool = false, _ done: @escaping (String) -> Void) {
        guard let window = window else { return }
        let a = NSAlert()
        a.messageText = title; a.informativeText = message
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); f.stringValue = initial
        a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: window) { r in
            let t = f.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if r == .alertFirstButtonReturn, allowEmpty || !t.isEmpty { done(t) }
        }
    }

    // MARK: Q16 tally, Q32 draft summary

    private var availableSources: Set<String> {
        Set(choices.map(\.id)).union(mixer.sources.keys).union(discovered.map { "android:" + $0 })
    }

    func updateTallies() {
        let live = studio.liveScene, draft = scene, avail = availableSources
        var t: [Int: Tally] = [:]
        for ref in TileAssign.tiles(draft) {
            guard let id = draft.slots[ref.slot] else { continue }
            t[ref.slot] = Tally.of(slot: ref.slot, live: live, draft: draft, studio: studio.enabled, age: lastAges[id], available: avail.contains(id))
        }
        overlay.tallies = t
    }

    func updateStudioExtras() {
        updateTallies()
        updateTray()
        refreshSceneStrip()
        let lines = draftSummary()
        goLiveButton.toolTip = lines.isEmpty ? "Nothing to send: the draft matches what the call sees." : "Go Live sends:\n• " + lines.joined(separator: "\n• ")
    }

    private func draftSummary() -> [String] {
        SceneDiff.summary(live: studio.liveScene, draft: studio.draftScene) { [weak self] id in
            self?.sourceTitle(id, self?.choices.first { $0.id == id }?.label ?? id) ?? id
        }
    }

    @objc func reviewDraft() {
        guard let window = window else { return }
        let a = NSAlert()
        if !studio.enabled {
            a.messageText = "Studio Mode is off"
            a.informativeText = "Edits go straight to the call. Turn on Studio Mode (⇧⌘S) to prepare changes first."
            a.addButton(withTitle: "OK")
            a.beginSheetModal(for: window); return
        }
        let lines = draftSummary()
        a.messageText = lines.isEmpty ? "No changes in the draft" : "Go Live will change:"
        a.informativeText = lines.isEmpty ? "The call sees the same scene as the draft." : "• " + lines.joined(separator: "\n• ")
        if lines.isEmpty { a.addButton(withTitle: "OK") } else { a.addButton(withTitle: "Go Live"); a.addButton(withTitle: "Keep Editing") }
        a.beginSheetModal(for: window) { [weak self] r in
            if !lines.isEmpty, r == .alertFirstButtonReturn { self?.goLive() }
        }
    }

    // MARK: Q25 guides

    @objc func toggleSafeGuide(_ item: NSMenuItem) {
        guard let g = (item.representedObject as? String).flatMap(SafeGuide.init(rawValue:)) else { return }
        if overlay.safeGuides.contains(g) { overlay.safeGuides.remove(g) } else { overlay.safeGuides.insert(g) }
        item.state = overlay.safeGuides.contains(g) ? .on : .off
        UserDefaults.standard.set(overlay.safeGuides.map(\.rawValue), forKey: "mixerSafeGuides")
    }
    @objc func clearSafeGuides() {
        overlay.safeGuides = []
        UserDefaults.standard.set([String](), forKey: "mixerSafeGuides")
        if let m = NSApp.mainMenu?.item(withTitle: "Guides")?.submenu { m.items.forEach { if $0.action == #selector(toggleSafeGuide(_:)) { $0.state = .off } } }
    }
    func restoreSafeGuides() {
        overlay.safeGuides = Set((UserDefaults.standard.stringArray(forKey: "mixerSafeGuides") ?? []).compactMap(SafeGuide.init(rawValue:)))
    }

    // MARK: Q33 recall, M01 scenes, Q29 replacement

    /// Puts `target` into the editor (the draft in Studio Mode, else live). Missing sources ask for a replacement first.
    private func switchScene(to target: MixScene, name: String) {
        var t = target.forFacadePersistence()
        // Keep the current break-card state: a scene switch never turns Be Right Back on or off.
        let brbOn = scene.overlays?.brbCard?.enabled == true
        if brbOn {
            var o = t.overlays ?? MixOverlays()
            var card = o.brbCard ?? scene.overlays?.brbCard ?? MixOverlays.BRBCard()
            card.enabled = true; o.brbCard = card; t.overlays = o
        } else { t.overlays?.brbCard?.enabled = nil }
        let missing = SourceReplacement.missing(t, available: availableSources)
        if missing.isEmpty { commitSwitch(t, name: name); return }
        askReplacements(for: t, missing: missing, name: name)
    }

    private func commitSwitch(_ t: MixScene, name: String) {
        overlay.cancelGesture()
        let before = studio.liveScene
        scene = t
        applyScene()
        if !studio.enabled { recall.applied(old: before, new: studio.liveScene) }
        showNotice(studio.enabled ? "“\(name)” is in the draft. Press Go Live to send it." : "Switched to “\(name)”.")
    }

    private func askReplacements(for t: MixScene, missing: [String], name: String) {
        guard let window = window else { return }
        let a = NSAlert()
        a.messageText = "Some cameras in “\(name)” aren't available"
        a.informativeText = "Pick a replacement for each, or leave it empty. The saved scene is not changed."
        let stack = NSStackView(); stack.orientation = .vertical; stack.alignment = .leading
        var pops: [(String, NSPopUpButton)] = []
        for id in missing {
            let label = NSTextField(labelWithString: sourceTitle(id, choices.first { $0.id == id }?.label ?? id) + ":")
            let p = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26), pullsDown: false)
            p.addItem(withTitle: "Leave empty"); p.lastItem?.representedObject = nil
            for c in SourceReplacement.candidates(for: id, in: t, available: Array(availableSources).sorted()) {
                p.addItem(withTitle: sourceTitle(c, choices.first { $0.id == c }?.label ?? c)); p.lastItem?.representedObject = c
            }
            if p.numberOfItems > 1 { p.selectItem(at: 1) }
            stack.addArrangedSubview(label); stack.addArrangedSubview(p)
            pops.append((id, p))
        }
        stack.frame = NSRect(x: 0, y: 0, width: 320, height: CGFloat(pops.count) * 56)
        a.accessoryView = stack
        a.addButton(withTitle: "Use This Scene"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard let self = self, r == .alertFirstButtonReturn else { return }
            var out = t
            for (id, p) in pops {
                if let new = p.selectedItem?.representedObject as? String { out = SourceReplacement.replace(out, id, with: new) }
                else { for i in out.slots.indices where out.slots[i] == id { out.slots[i] = nil } }
            }
            self.commitSwitch(out, name: name)
        }
    }

    // MARK: Q11 / Q12 nicknames, favorites

    private func saveDevices() {
        do { try deviceStore.save(devices) } catch { Status.emit(["event": "mixer-devices-save-failed", "error": error.localizedDescription]) }
    }
    @objc func renameCameraItem(_ item: NSMenuItem) {
        guard let id = info(item)["id"] as? String else { return }
        let current = devices.record(id)?.nickname ?? ""
        askName(title: "Rename camera", message: "A name only this Mac uses. Leave empty to use the device's own name. It stays if the device's address changes.",
                initial: current, allowEmpty: true) { [weak self] name in
            guard let self = self else { return }
            self.devices.setNickname(id, name); self.saveDevices()
            self.rebuildChoices(); self.syncControls()
        }
    }
    @objc func favoriteCameraItem(_ item: NSMenuItem) {
        guard let id = info(item)["id"] as? String else { return }
        devices.toggleFavorite(id); saveDevices()
    }

    // MARK: Q13 compact, Q15 window reset, Q32 quit guard, C19 palette

    @objc func toggleCompact(_ item: NSMenuItem) {
        let on = !UserDefaults.standard.bool(forKey: "mixerCompact")
        UserDefaults.standard.set(on, forKey: "mixerCompact")
        item.state = on ? .on : .off
        setCompact(on)
    }
    func setCompact(_ on: Bool) {
        guard let scroll = controlsScroll, let c = compactConstraint else { return }
        if on { NSLayoutConstraint.deactivate(scrollConstraints); c.isActive = true } else { c.isActive = false; NSLayoutConstraint.activate(scrollConstraints) }
        scroll.isHidden = on
        controlsGrip.isHidden = on
        positionToolbar()
        showNotice(on ? "Compact mode: layout and camera controls are hidden. ⌥⌘C brings them back." : "All controls are shown.")
    }
    @objc func resetWindowPosition() {
        UserDefaults.standard.removeObject(forKey: Self.frameKey)
        fitWindowToScreen(first: true)
        window?.makeKeyAndOrderFront(nil)
    }
    /// Quit from the menu asks first when the Studio draft has changes that would be lost. Quit from DexCast
    /// (SIGTERM / Stop) never waits for this, so Stop always works.
    @objc func quitFromMenu() {
        // Finish a studio recording first so its files are playable.
        if studioRecording != nil {
            showNotice("Finishing the recording before quitting…")
            mixer.stopRecording { [weak self] msg in self?.recordingEnded(msg); self?.quitFromMenu() }
            return
        }
        guard studio.enabled, studio.hasPendingChanges, let window = window, window.isVisible else { NSApp.terminate(nil); return }
        let a = NSAlert()
        a.messageText = "Quit with unsent draft changes?"
        a.informativeText = "The call keeps the live scene until the mixer quits. Draft changes:\n• " + draftSummary().joined(separator: "\n• ")
        a.addButton(withTitle: "Keep Editing"); a.addButton(withTitle: "Quit and Discard Draft")
        a.beginSheetModal(for: window) { r in if r == .alertSecondButtonReturn { NSApp.terminate(nil) } }
    }
    @objc func showPalette() {
        guard let window = window else { return }
        if palette == nil { palette = CommandPalette() }
        palette?.show(over: window, menu: NSApp.mainMenu)
    }

    // MARK: M09 / Q43 studio recording

    @objc func toggleStudioRecording() {
        cancelPrivateClapTest()
        if studioRecording != nil { stopStudioRecording(); return }
        guard rehearsing == nil else { showNotice("Rehearsal sends nothing real — stop it before recording"); return }
        if let why = ClipRecorder.admission() { showNotice("Can't record: \(why)"); return }
        guard let w = window else { return }
        // Only sources on a tile are running; those are the ones that can be recorded individually.
        let s = studio.liveScene
        var seen: Set<String> = [], feeds: [(String, String)] = []
        for t in TileAssign.tiles(s) {
            guard let id = s.slots[safe: t.slot] ?? nil, !seen.contains(id), !id.hasPrefix("sim:") else { continue }
            seen.insert(id); feeds.append((id, sourceTitle(id, choices.first(where: { $0.id == id })?.label ?? id)))
        }
        let a = NSAlert()
        a.messageText = "Record a studio session"
        a.informativeText = "Saved to Movies/DexCast. Recording uses extra processor time; if the call stutters, record only the program. Video only — no sound."
        let name = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24)); name.placeholderString = "Session name (optional)"
        let program = NSButton(checkboxWithTitle: "Program (what the call sees)", target: nil, action: nil); program.state = .on
        let boxes = feeds.map { f -> NSButton in let b = NSButton(checkboxWithTitle: "Camera: \(f.1)", target: nil, action: nil); b.state = .off; return b }
        let stack = NSStackView(views: [name, program] + boxes); stack.orientation = .vertical; stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 330, height: CGFloat(56 + 24 * boxes.count))
        a.accessoryView = stack
        a.addButton(withTitle: "Start Recording"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = name
        a.beginSheetModal(for: w) { [weak self] r in
            guard let self = self, r == .alertFirstButtonReturn else { return }
            self.cancelPrivateClapTest()
            let chosen = zip(feeds, boxes).filter { $0.1.state == .on }.map { $0.0 }
            guard program.state == .on || !chosen.isEmpty else { self.showNotice("Choose at least one thing to record"); return }
            do {
                let rec = try StudioRecording(name: name.stringValue, program: program.state == .on, feeds: chosen)
                self.studioRecording = rec
                self.mixer.startRecording(rec)
                self.recordingTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateRecordingTitle() }
                self.updateRecordingTitle()
                Status.emit(["event": "recording", "on": true, "path": rec.folder.path, "source": "mixer"])
            } catch { self.showNotice("Couldn't start recording: \(error.localizedDescription)") }
        }
    }
    private func stopStudioRecording() {
        guard studioRecording != nil else { return }
        mixer.stopRecording { [weak self] msg in self?.recordingEnded(msg) }
    }
    func recordingEnded(_ msg: String) {
        let path = studioRecording?.folder.path ?? ""
        studioRecording = nil
        recordingTimer?.invalidate(); recordingTimer = nil
        updateRecordingTitle()
        showNotice(msg)
        Status.emit(["event": "recording", "on": false, "path": path, "message": msg, "source": "mixer"])
    }
    private func updateRecordingTitle() {
        func find(_ m: NSMenu?) -> NSMenuItem? {
            for i in m?.items ?? [] { if i.action == #selector(toggleStudioRecording) { return i }; if let f = find(i.submenu) { return f } }
            return nil
        }
        find(NSApp.mainMenu)?.title = studioRecording == nil ? "Record…" : "Stop Recording"
        guard let r = studioRecording else { window?.subtitle = ""; return }
        let n = r.manifest.files.count
        window?.subtitle = "● Recording \(RecordingBrowser.short(r.elapsed)) · \(n) file\(n == 1 ? "" : "s")"
    }
    @objc func addStudioMarker() { placeStudioMarker(nil) }
    @objc func addNamedStudioMarker() {
        guard studioRecording != nil, let w = window else { showNotice("Markers are added while recording"); return }
        let a = NSAlert(); a.messageText = "Name this marker"
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)); f.placeholderString = "Optional"
        a.accessoryView = f; a.addButton(withTitle: "Add Marker"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        a.beginSheetModal(for: w) { [weak self] r in if r == .alertFirstButtonReturn { self?.placeStudioMarker(f.stringValue) } }
    }
    @discardableResult
    func placeStudioMarker(_ name: String?) -> RecordingMarker? {
        guard let r = studioRecording else { showNotice("Markers are added while recording"); return nil }
        guard let m = r.mark(name) else { showNotice("Recording hasn't started yet — try again in a moment"); return nil }
        showNotice("\(m.label) at \(RecordingManifest.timecode(m.seconds))")
        Status.emit(["event": "marker", "ok": true, "number": m.number, "seconds": m.seconds, "source": "mixer"])
        return m
    }
    @objc func showRecordingBrowser() {
        RecordingBrowser.shared.show(active: { [weak self] in
            guard let r = self?.studioRecording else { return [] }
            return Set(r.manifest.files.map { r.folder.appendingPathComponent($0.name).path })
        })
    }

    // MARK: Q34 keyboard shortcuts

    static let globalShortcutPath = "DexCast menu bar (everywhere) ▸ Cast to Tablet"
    private func loadShortcuts() -> ShortcutMap {
        guard let d = UserDefaults.standard.data(forKey: "mixerShortcuts"), let m = try? JSONDecoder().decode(ShortcutMap.self, from: d) else { return ShortcutMap() }
        return m
    }
    private func saveShortcuts() {
        if let d = try? JSONEncoder().encode(shortcuts) { UserDefaults.standard.set(d, forKey: "mixerShortcuts") }
    }
    /// Editable menu items by path. The Scenes menu (rebuilt live) and the palette are left out.
    private func shortcutItems() -> [String: NSMenuItem] {
        var out: [String: NSMenuItem] = [:]
        func walk(_ m: NSMenu, _ prefix: String) {
            for i in m.items where !i.isSeparatorItem {
                let path = prefix.isEmpty ? i.title : prefix + " ▸ " + i.title
                if let sub = i.submenu { if i.title != "Scenes" { walk(sub, prefix.isEmpty ? i.title : path) }; continue }
                if i.action != nil, !i.title.isEmpty, !prefix.hasPrefix("Edit") { out[path] = i }
            }
        }
        if let m = NSApp.mainMenu { walk(m, "") }
        return out
    }
    private static func combo(of i: NSMenuItem) -> KeyCombo? {
        guard !i.keyEquivalent.isEmpty else { return nil }
        let m = i.keyEquivalentModifierMask
        return KeyCombo(key: i.keyEquivalent, command: m.contains(.command), shift: m.contains(.shift), option: m.contains(.option), control: m.contains(.control))
    }
    func applyShortcuts() {
        let items = shortcutItems()
        if shortcutDefaults.isEmpty {
            for (p, i) in items { shortcutDefaults[p] = .some(Self.combo(of: i)) }
            // DexCast's global hotkey (⌥⌘D) works everywhere, so nothing here may use it.
            shortcutDefaults[Self.globalShortcutPath] = .some(KeyCombo(key: "d", option: true))
        }
        let eff = shortcuts.effective(defaults: shortcutDefaults)
        for (p, i) in items {
            let c = eff[p] ?? nil
            i.keyEquivalent = c?.key ?? ""
            var mods: NSEvent.ModifierFlags = []
            if c?.command == true { mods.insert(.command) }; if c?.shift == true { mods.insert(.shift) }
            if c?.option == true { mods.insert(.option) }; if c?.control == true { mods.insert(.control) }
            i.keyEquivalentModifierMask = mods
        }
    }
    @objc func showShortcutEditor() {
        if shortcutEditor == nil {
            shortcutEditor = ShortcutEditor(
                rows: { [weak self] in
                    guard let self = self else { return [] }
                    let eff = self.shortcuts.effective(defaults: self.shortcutDefaults)
                    return self.shortcutDefaults.keys.sorted().map { p in
                        (p, (eff[p] ?? nil)?.display ?? "", p == Self.globalShortcutPath ? ShortcutScope.global.label : ShortcutScope.mixerWindow.label,
                         self.shortcuts.custom[p] != nil)
                    }
                },
                assign: { [weak self] path, combo in
                    guard let self = self else { return "Not available" }
                    guard path != Self.globalShortcutPath else { return "Change this in DexCast, not the mixer." }
                    if let p = self.shortcuts.assign(combo, to: path, defaults: self.shortcutDefaults) { return p.message }
                    self.saveShortcuts(); self.applyShortcuts(); return nil
                },
                reset: { [weak self] path in
                    guard let self = self else { return }
                    if let p = path { self.shortcuts.reset(p) } else { self.shortcuts.resetAll() }
                    self.saveShortcuts(); self.applyShortcuts()
                },
                reference: { [weak self] in
                    guard let self = self else { return "" }
                    return "DexCast Webcam Mixer shortcuts (typing in text fields is never intercepted)\n\n" + self.shortcuts.reference(defaults: self.shortcutDefaults)
                })
        }
        shortcutEditor?.show()
    }

    // MARK: C05 / Q30 source tray

    private func sourceRole(_ id: String) -> String {
        if id.hasPrefix("sim:") { return "Simulated" }
        if id == "screen" { return "Mac screen" }
        if id.hasPrefix("mac-cam:") { return "Mac camera" }
        let model = id.replacingOccurrences(of: "android:", with: "")
        return model.contains("SM-X") ? "Tablet camera" : "Phone camera"
    }

    func updateTray() {
        let live = studio.liveScene, draft = scene
        let onAir = Set(live.visibleSlots().compactMap { live.look($0).hidden ? nil : live.slots[$0] })
        let inDraft = Set(draft.visibleSlots().compactMap { draft.slots[$0] })
        var items: [SourceTray.Item] = []
        for id in devices.sorted(choices.map(\.id)) {
            guard let ch = choices.first(where: { $0.id == id }) else { continue }
            let age = lastAges[id]
            let (state, color): (String, NSColor)
            if onAir.contains(id) {
                (state, color) = age.map { $0 <= OutputTruth.freshSeconds } == true ? ("On air", .systemRed) : ("On air · no fresh frames", .systemOrange)
            } else if studio.enabled, inDraft.contains(id) {
                (state, color) = ("In preview", .systemGreen)
            } else if mixer.sources[id] != nil {
                (state, color) = age == nil ? ("Connecting…", .systemYellow) : ("Ready", .systemGray)
            } else {
                (state, color) = ("Not running", .tertiaryLabelColor)
            }
            items.append(.init(id: id, title: sourceTitle(id, ch.label), role: sourceRole(id), state: state, color: color))
        }
        tray.update(items)
    }

    private func showTrayMenu(id: String, from view: NSView) {
        let menu = NSMenu(); menu.autoenablesItems = false
        let head = NSMenuItem(title: "Put \(sourceTitle(id, choices.first { $0.id == id }?.label ?? id)) in…", action: nil, keyEquivalent: ""); head.isEnabled = false
        menu.addItem(head)
        for ref in TileAssign.tiles(scene) {
            let text = describeDrop(id, on: ref.slot) ?? "Tile \(Self.slotNames[safe: ref.slot] ?? "?")"
            addMenuItem(menu, text, #selector(trayAssignItem(_:)), info: ["slot": ref.slot, "id": id], enabled: !overlay.showsBRB)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.height + 4), in: view)
    }
    @objc func trayAssignItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int, let id = info(item)["id"] as? String else { return }
        dropSource(id, on: slot)
    }

    /// The predicted result of dropping `id` on `slot`, shown while dragging. nil = no change possible.
    func describeDrop(_ id: String, on slot: Int) -> String? {
        let name = Self.slotNames[safe: slot] ?? "?"
        let current = scene.slots[safe: slot] ?? nil
        if current == id { return nil }
        if let other = scene.slots.indices.first(where: { $0 != slot && scene.slots[$0] == id }) {
            return "Swap with tile \(Self.slotNames[safe: other] ?? "?")"
        }
        let target = studio.enabled ? " (draft)" : ""
        return current == nil ? "Put in tile \(name)\(target)" : "Replace tile \(name)\(target)"
    }

    func dropSource(_ id: String, on slot: Int) {
        guard !overlay.showsBRB, describeDrop(id, on: slot) != nil else { NSSound.beep(); return }
        if let ch = choices.first(where: { $0.id == id }), mixer.sources[id] == nil { mixer.ensure(ch.make()) }
        if id.hasPrefix("android:"), !AndroidCameraSource.isPaired(String(id.dropFirst("android:".count))) {
            // Pairing stays deliberate: the tile menu path asks for the code.
            let item = NSMenuItem(); item.representedObject = ["slot": slot, "id": id]
            assignSource(item); return
        }
        if needsExposureConfirm(id) {
            confirmExposure { [weak self] in
                guard let self else { return }
                TileAssign.assign(&self.scene, slot: slot, source: id)
                self.devices.used(id); self.saveDevices()
                self.applyScene()
            }
            return
        }
        TileAssign.assign(&scene, slot: slot, source: id)
        devices.used(id); saveDevices()
        applyScene()
    }

    // MARK: Named scene preview shelf (operator only)

    func refreshSceneStrip() {
        let all = library.scenes
        let want = all.map(\.id)
        let have = sceneStrip.arrangedSubviews.compactMap { ($0 as? NSButton)?.identifier?.rawValue }
        if want != have {
            sceneStrip.arrangedSubviews.forEach { sceneStrip.removeArrangedSubview($0); $0.removeFromSuperview() }
            for sc in all {
                let b = NSButton(title: sc.name, target: self, action: #selector(stripApply(_:)))
                b.identifier = NSUserInterfaceItemIdentifier(sc.id)
                b.bezelStyle = .rounded
                b.font = .systemFont(ofSize: 12, weight: .medium)
                b.lineBreakMode = .byTruncatingTail
                b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                b.widthAnchor.constraint(equalToConstant: 142).isActive = true
                b.heightAnchor.constraint(equalToConstant: 34).isActive = true
                sceneStrip.addArrangedSubview(b)
            }
        }
        let avail = availableSources
        for case let b as NSButton in sceneStrip.arrangedSubviews {
            guard let id = b.identifier?.rawValue, let sc = all.first(where: { $0.id == id }) else { continue }
            var comparison = studio.liveScene.forFacadePersistence()
            comparison.overlays?.brbCard?.enabled = nil
            let isLive = sc.scene == comparison
            comparison = studio.draftScene.forFacadePersistence()
            comparison.overlays?.brbCard?.enabled = nil
            let isDraft = studio.enabled && id == shelfSelection && sc.scene == comparison
            let missing = SourceReplacement.missing(sc.scene, available: avail)
            let status = isLive ? (isDraft ? " · Live & draft" : " · Live") : (isDraft ? " · Draft" : "")
            let availability = missing.isEmpty ? "" : " · Missing feed"
            let title = sc.name + status + availability
            if b.title != title { b.title = title }
            b.toolTip = "Preview " + title + ". Only Go Live changes the call."
            b.setAccessibilityLabel("Preview " + title)
        }
        emptyShelf.isHidden = !all.isEmpty
    }

    /// Stored scene navigation always enters Studio before modifying the draft.
    /// Keep missing source IDs unchanged; this path never substitutes them or promotes to air.
    private func stageSceneCard(_ id: String) {
        guard let saved = library.scenes.first(where: { $0.id == id }) else { return }
        defer {
            if let card = sceneStrip.arrangedSubviews.first(where: { $0.identifier?.rawValue == id }) {
                sceneStrip.scrollToVisible(card.frame)
            }
        }
        if !studio.enabled { toggleStudio() }
        guard studio.enabled else { return }
        var t = saved.scene.forFacadePersistence()
        if studio.liveScene.overlays?.brbCard?.enabled == true {
            var o = t.overlays ?? MixOverlays()
            var card = o.brbCard ?? studio.liveScene.overlays?.brbCard ?? MixOverlays.BRBCard()
            card.enabled = true
            o.brbCard = card
            t.overlays = o
        } else {
            t.overlays?.brbCard?.enabled = nil
        }
        explicitlyStartedDraftSources.removeAll()
        shelfSelection = id
        library.markApplied(id)
        saveLibrary()
        // commitSwitch sees Studio Mode enabled and writes only that model's draft.
        commitSwitch(t, name: saved.name)
        let missing = SourceReplacement.missing(t, available: availableSources)
        if !missing.isEmpty {
            showNotice("“\(saved.name)” is in the draft with \(missing.count) missing feed(s). Choose a camera in its tile or leave it missing.")
        }
    }

    @objc func stripApply(_ b: NSButton) {
        if let id = b.identifier?.rawValue { stageSceneCard(id) }
    }

    @objc private func previewLibraryItem(_ item: NSMenuItem) {
        if let id = item.representedObject as? String { stageSceneCard(id) }
    }

    private func stepSceneCard(_ delta: Int) {
        let ids = library.scenes.map(\.id)
        guard !ids.isEmpty else { return }
        let i = shelfSelection.flatMap { ids.firstIndex(of: $0) } ?? (delta >= 0 ? -1 : 0)
        stageSceneCard(ids[(i + delta + ids.count) % ids.count])
    }

    @objc private func previewPreviousCard() { stepSceneCard(-1) }
    @objc private func previewNextCard() { stepSceneCard(1) }

    // MARK: Q24 multi-selection

    @objc func extendSelectionNext() {
        let shown = TileAssign.tiles(scene).map { $0.slot }
        guard let main = overlay.selectedSlot else { stepTile(1); return }
        let taken = Set([main]).union(overlay.extraSelection)
        guard let next = shown.first(where: { !taken.contains($0) && shown.firstIndex(of: $0)! > (shown.firstIndex(of: main) ?? -1) })
                ?? shown.first(where: { !taken.contains($0) }) else { NSSound.beep(); return }
        overlay.extraSelection.insert(next)
        announce(next)
    }
    /// The windows an align/match/distribute acts on: the selection when it has 2+ windows, else every window.
    func arrangeTargets(reference slot: Int) -> [Int] {
        let insets = Array(scene.visibleSlots().dropFirst())
        let sel = ([overlay.selectedSlot].compactMap { $0 } + overlay.extraSelection.sorted()).filter { insets.contains($0) }
        if sel.count >= 2, sel.contains(slot) { return [slot] + sel.filter { $0 != slot } }
        return [slot] + insets.filter { $0 != slot }
    }

    // MARK: M02 director workspace

    @objc func toggleDirector(_ item: NSMenuItem?) {
        directorOn.toggle()
        item?.state = directorOn ? .on : .off
        UserDefaults.standard.set(directorOn, forKey: "mixerDirector")
        applyDirector()
        if directorOn, !studio.enabled { toggleStudio() }
        showNotice(directorOn ? "Director: edit the preview on the left, Go Live sends it to the program on the right." : "Simple workspace.")
    }
    func applyDirector() {
        guard let full = fullWidthPreview else { return }
        if directorOn { full.isActive = false; NSLayoutConstraint.activate(directorConstraints) }
        else { NSLayoutConstraint.deactivate(directorConstraints); full.isActive = true; programView.layer?.contents = nil }
        programView.isHidden = !directorOn
        programLabel.isHidden = !directorOn
        updateProgramTap()
        DispatchQueue.main.async { self.layoutPicture() }
    }
    func updateProgramTap() {
        mixer.setProgramMonitor(directorOn || programMonitor?.window.isVisible == true)
    }

    // MARK: Q27 before / after

    @objc func compareLookItem(_ item: NSMenuItem) {
        guard let slot = info(item)["slot"] as? Int else { return }
        let after = scene.look(slot)
        var against = TileLook(); against.hidden = after.hidden
        var label = "default"
        if studio.enabled, studio.liveScene.slots[slot] == scene.slots[slot], studio.liveScene.look(slot) != after {
            against = studio.liveScene.look(slot); label = "on-air"
        }
        guard against != after else { showNotice("This tile already uses the \(label) look; nothing to compare."); return }
        comparing = (slot, after, against, true, label)
        showCompare()
    }
    private func showCompare() {
        guard let c = comparing, let window = window else { return }
        var preview = scene; preview.setLook(c.slot, c.showingBefore ? c.before : c.after)
        mixer.setPreviewOverride(preview)
        overlay.banner = "COMPARE · showing \(c.showingBefore ? "BEFORE (" + c.label + " look)" : "AFTER (current look)") · preview only"
        if comparePanel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 90), styleMask: [.titled, .utilityWindow], backing: .buffered, defer: true)
            p.title = "Compare look"
            p.isFloatingPanel = true
            let seg = NSSegmentedControl(labels: ["Before", "After"], trackingMode: .selectOne, target: self, action: #selector(compareToggle(_:)))
            seg.identifier = NSUserInterfaceItemIdentifier("compareSeg")
            let keep = NSButton(title: "Keep Current", target: self, action: #selector(compareKeep))
            let use = NSButton(title: "Use Before", target: self, action: #selector(compareUseBefore))
            keep.keyEquivalent = "\u{1b}"
            let row = NSStackView(views: [seg, keep, use]); row.spacing = 8
            let note = NSTextField(labelWithString: "Only the preview changes. B switches, Escape keeps the current look.")
            note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
            let col = NSStackView(views: [row, note]); col.orientation = .vertical; col.alignment = .leading
            col.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
            p.contentView = col
            comparePanel = p
        }
        if let seg = comparePanel?.contentView?.subviews.first?.subviews.first as? NSSegmentedControl { seg.selectedSegment = c.showingBefore ? 0 : 1 }
        if comparePanel?.isVisible != true {
            let f = window.frame
            comparePanel?.setFrameOrigin(NSPoint(x: f.midX - 180, y: f.minY + 40))
            comparePanel?.orderFront(nil)
        }
    }
    @objc func compareToggle(_ seg: NSSegmentedControl) {
        guard comparing != nil else { return }
        comparing!.showingBefore = seg.selectedSegment == 0
        showCompare()
    }
    @objc func compareKeep() { endCompare(apply: nil) }
    @objc func compareUseBefore() { endCompare(apply: comparing?.before) }
    private func endCompare(apply: TileLook?) {
        guard let c = comparing else { return }
        comparing = nil
        mixer.setPreviewOverride(nil)
        overlay.banner = rehearsing != nil ? rehearsalBanner : nil
        comparePanel?.orderOut(nil)
        if let l = apply { scene.setLook(c.slot, l); applyScene() }
    }

    // MARK: C23 rehearsal

    private var rehearsalBanner: String { "REHEARSAL · simulated cameras · the call sees a plain card" }

    @objc func toggleRehearsal(_ item: NSMenuItem?) {
        if rehearsing != nil { stopRehearsal(); item?.state = .off; return }
        guard let window = window else { return }
        let a = NSAlert()
        a.messageText = "Start rehearsal?"
        a.informativeText = "The call sees a plain card until you stop. Three simulated cameras appear so you can practise switching, moving windows and recovering from a dropout. Your saved scene comes back when you stop."
        a.addButton(withTitle: "Start Rehearsal"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [weak self] r in
            guard let self = self, r == .alertFirstButtonReturn else { return }
            self.startRehearsal(); item?.state = .on
        }
    }
    private func startRehearsal() {
        overlay.cancelGesture()
        rehearsing = (studio.liveScene, studio.enabled)
        mixer.setRehearsal(true)
        MicRoute.shared.setBlocked(privacy: privacyOn, rehearsal: true)
        simulated = (1...3).map { SimulatedSource(index: $0) }
        var practice = MixScene(); practice.layout = .pip; practice.transition = .fade
        practice.slots[0] = simulated[0].id; practice.slots[1] = simulated[1].id; practice.slots[2] = simulated[2].id
        rebuildChoicesNow()
        if studio.enabled { studio.setEnabled(false) }
        scene = practice
        applyScene(save: false, recordUndo: false)
        overlay.banner = rehearsalBanner
        Status.emit(["event": "mixer-rehearsal", "on": true])
    }
    private func stopRehearsal() {
        guard let r = rehearsing else { return }
        overlay.cancelGesture()
        endCompare(apply: nil)
        if studio.enabled { studio.setEnabled(false) }
        scene = r.scene
        rehearsing = nil
        MicRoute.shared.setBlocked(privacy: privacyOn, rehearsal: false)
        simulated.forEach { $0.stop() }
        simulated = []
        rebuildChoicesNow()
        if r.studioWasOn { studio.setEnabled(true) }
        liveUndo.removeAllActions(); draftUndo.removeAllActions()
        applyScene(save: false, recordUndo: false)
        mixer.setRehearsal(false)
        overlay.banner = nil
        Status.emit(["event": "mixer-rehearsal", "on": false])
        showNotice("Rehearsal ended. Your scene is back on air.")
    }
    @objc func simulateDropout() {
        guard rehearsing != nil, let s = simulated.dropFirst().first else { showNotice("Start Rehearsal first (Studio menu)."); return }
        s.dropOut(for: 12)
        showNotice("Simulated camera 2 stopped for 12 seconds. Practise: watch its tile, use Reconnect, or switch scenes.")
    }

    // MARK: Live-output load protection

    func lowLoadMenuItem() -> NSMenuItem {
        let i = NSMenuItem(title: "Low Load Mode", action: #selector(toggleLowLoad(_:)), keyEquivalent: "")
        i.target = self
        i.state = UserDefaults.standard.bool(forKey: "mixerLowLoad") ? .on : .off
        i.toolTip = "Keeps live video cadence. Slows preview refresh and pauses auto-framing detection."
        return i
    }

    @objc func toggleLowLoad(_ item: NSMenuItem) {
        let on = item.state != .on
        item.state = on ? .on : .off
        UserDefaults.standard.set(on, forKey: "mixerLowLoad")
        mixer.setLowLoad(on)
        showNotice(on ? "Low Load on. Previews refresh less often; auto framing holds its current crop." :
                        "Low Load off. Preview updates and auto framing are restored.")
    }

    // MARK: Q21 editor magnifier

    /// Places the picture layer exactly where MixViewMap says the picture is (the overlay uses the same map).
    /// 0.9.2: measures the preview itself. The overlay (whose map the editor uses) is pinned to the preview's edges, but
    /// it is sized after the preview, so reading it here left the picture at about 1 x 0.6 points (a black preview).
    @objc func layoutPicture() {
        layoutPictureLayers()
        positionToolbar()
    }

    private func layoutPictureLayers() {
        let size = preview.bounds.size
        guard size.width >= 2, size.height >= 2 else { return }      // not laid out yet: layout() calls again
        let m = MixViewMap(width: Double(size.width), height: Double(size.height), zoom: overlay.editorZoom)
        let f = m.layerFrames(flipped: preview.isFlipped)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pictureClip.frame = CGRect(x: f.clip.x, y: f.clip.y, width: f.clip.w, height: f.clip.h)
        pictureLayer.frame = CGRect(x: f.picture.x, y: f.picture.y, width: f.picture.w, height: f.picture.h)
        CATransaction.commit()
    }
    @objc func editorZoomIn() { overlay.editorZoom = overlay.editorZoom.stepped(1, around: zoomFocus()) }
    @objc func editorZoomOut() { overlay.editorZoom = overlay.editorZoom.stepped(-1) }
    @objc func editorZoomFit() { overlay.editorZoom = EditorZoom() }
    /// Zooming in centres on the selected tile (else the current centre), so the thing being placed stays in view.
    private func zoomFocus() -> (x: Double, y: Double)? {
        guard overlay.editorZoom.isFit, let slot = overlay.selectedSlot,
              let r = TileAssign.tiles(scene).first(where: { $0.slot == slot })?.rect else { return nil }
        return (r.x + r.w / 2, r.y + r.h / 2)
    }

    // MARK: C12 sleep / wake

    /// After wake, give cameras a few seconds; restart only those still not delivering. Healthy ones are untouched.
    func recoverAfterWake() {
        Status.emit(["event": "mixer-wake"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self = self else { return }
            let used = self.studio.liveScene.usedSources.union(self.studio.draftScene.usedSources)
            let stale = used.filter { id in !id.hasPrefix("sim:") && (self.lastAges[id] ?? .infinity) > 3 }
            var restarted: [String] = []
            for id in stale.sorted() {
                guard let ch = self.choices.first(where: { $0.id == id }) else { continue }
                self.mixer.restart(ch.make())
                restarted.append(self.sourceTitle(id, ch.label))
            }
            if !restarted.isEmpty {
                Status.emit(["event": "mixer-wake-recover", "sources": restarted])
                self.showNotice("After sleep, reconnecting " + restarted.joined(separator: ", ") + ". Cameras that were fine weren't touched.")
            }
        }
    }

    // MARK: M03 auto framing

    @objc func autoFramingItem(_ item: NSMenuItem) {
        guard let id = info(item)["id"] as? String else { return }
        let s = (info(item)["s"] as? String).flatMap(FramingTracker.Sensitivity.init(rawValue:))
        autoFraming[id] = s.map { ($0, false) }
        mixer.setAutoFraming(id, s)
        if s == nil { framingLabels[id] = nil; updateFramingBadges() }
        Status.emit(["event": "auto-framing", "source": id, "sensitivity": s?.rawValue ?? "off"])
    }
    @objc func pauseFramingItem(_ item: NSMenuItem) {
        guard let id = info(item)["id"] as? String, let cur = autoFraming[id] else { return }
        autoFraming[id] = (cur.0, !cur.1)
        mixer.pauseAutoFraming(id, !cur.1)
    }
    func updateFramingBadges() {
        var b: [Int: String] = [:]
        for (slot, id) in scene.slots.enumerated() { if let id = id, let l = framingLabels[id] { b[slot] = l } }
        overlay.framingBadges = b
    }

    // MARK: Q18 per-camera recovery

    // MARK: M04 device manager

    private var deviceManager: DeviceManagerWindow {
        if let d = deviceManagerWindow { return d }
        let d = makeDeviceManager()
        deviceManagerWindow = d
        return d
    }
    private func makeDeviceManager() -> DeviceManagerWindow { DeviceManagerWindow(hooks: .init(
        rows: { [unowned self] in
            let local = self.choices.filter { !$0.id.hasPrefix("android:") }.map { ($0.id, $0.label) }
            let store = DeviceTrustStore()
            let paired = store.all().compactMap { t in t.bonjour.map { DeviceOverview.Paired(bonjour: $0, needsPairing: t.requiresPairing == true) } }
            var extra: [String: [String]] = [:]
            for (id, src) in self.mixer.sources {
                if let a = src as? AndroidCameraSource, a.cameraCapabilities != nil { extra[id] = ["camera controls"] }
            }
            for (id, _) in self.mixer.sources where id.hasPrefix("android:") { extra[id, default: []].append("camera") }
            return DeviceOverview.rows(registry: self.devices, local: local, discovered: self.discovered, paired: paired,
                                       connected: Set(self.mixer.sources.keys), extraRoles: extra)
        },
        rename: { [unowned self] id in
            let m = NSMenuItem(); m.representedObject = ["id": id]; self.renameCameraItem(m)
        },
        toggleFavorite: { [unowned self] id in self.devices.toggleFavorite(id); self.saveDevices() },
        forgetPairing: { [unowned self] bonjour in
            DeviceTrustStore().forget(bonjour)
            Status.emit(["event": "mixer-device-forgotten", "device": bonjour])
            self.showNotice("This Mac no longer trusts \(bonjour). A connection already running keeps going until it stops; next time, enter the code it shows.")
        },
        reconnect: { [unowned self] id in
            let m = NSMenuItem(); m.representedObject = ["id": id]; self.reconnectCameraItem(m)
        },
        pairAgain: { [unowned self] bonjour in
            let src = self.androids[bonjour] ?? self.makeAndroid(bonjour)
            if self.askCode(for: src, name: self.devices.label("android:" + bonjour, fallback: bonjour)) {
                self.showNotice(self.mixer.sources[src.id] != nil
                    ? "Pairing with \(bonjour) using the new code. Other devices keep their pairings."
                    : "Code kept for \(bonjour); it pairs when you put it in a tile. Other devices keep their pairings.")
            }
        })) }

    @objc func showDeviceManager() { deviceManager.show() }

    /// Restarts only this camera's input. Other cameras, the output and the call keep running; while it comes back
    /// its tile holds the last good frame (shown as "No fresh frames"), never another person's camera.

    @objc func reconnectCameraItem(_ item: NSMenuItem) {
        guard let id = info(item)["id"] as? String, let ch = choices.first(where: { $0.id == id }) else { NSSound.beep(); return }
        Status.emit(["event": "mixer-source-reconnect", "source": id])
        mixer.restart(ch.make())
        showNotice("Reconnecting \(sourceTitle(id, ch.label)). The other cameras and the call are not interrupted.")
    }

    // MARK: Q14 program monitor, Q26 inspect, C17 diagnostics

    @objc func toggleProgramMonitor() {
        if let m = programMonitor, m.window.isVisible { m.window.performClose(nil); return }
        let m = programMonitor ?? FrameWindow(title: "Program — what the call sees", note: "Clean output. No editing marks. Closing it doesn't change the call.",
                                              autosave: "mixerProgramMonitor", allowsOnTop: true)
        m.onClose = { [weak self] in DispatchQueue.main.async { self?.updateProgramTap() } }
        programMonitor = m
        m.window.makeKeyAndOrderFront(nil)
        updateProgramTap()
        m.window.makeKeyAndOrderFront(nil)
    }
    @objc func inspectSelected() {
        guard let slot = activeSlot, let id = scene.slots[safe: slot] ?? nil else { NSSound.beep(); return }
        inspect(id)
    }
    @objc func inspectCameraItem(_ item: NSMenuItem) { if let id = info(item)["id"] as? String { inspect(id) } }
    private func inspect(_ id: String) {
        let name = sourceTitle(id, choices.first { $0.id == id }?.label ?? id)
        let w = inspector ?? FrameWindow(title: "", note: "Local only. The call and the other tiles are not changed.", autosave: "mixerInspector", allowsOnTop: false)
        w.window.title = "Inspect: \(name)"
        w.onClose = { [weak self] in self?.mixer.setInspect(nil) }
        inspector = w
        mixer.setInspect(id)
        w.window.makeKeyAndOrderFront(nil)
    }

    private func diagnosticText() -> String {
        let live = studio.liveScene
        var mixerKV: [String: String] = ["layout": live.layout.rawValue, "studioMode": "\(studio.enabled)", "draftPending": "\(studio.hasPendingChanges)",
                                         "privacy": "\(privacyOn)", "breakCard": "\(live.overlays?.brbCard?.enabled == true)",
                                         "output": lastTruth?.text ?? "unknown", "outputState": lastTruth?.state.rawValue ?? "unknown",
                                         "liveSources": live.visible().compactMap { $0 }.joined(separator: ", "),
                                         "locks": (live.locks ?? []).map(String.init).joined(separator: ",")]
        for (id, age) in lastAges { mixerKV["frameAge " + id] = String(format: "%.1f s", age) }
        let perm: String
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: perm = "granted"; case .denied: perm = "denied"; case .restricted: perm = "restricted"
        case .notDetermined: perm = "not asked yet"; @unknown default: perm = "unknown"
        }
        let info = Bundle.main.infoDictionary ?? [:]
        let build = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        return DiagnosticReport.make(build: build, os: ProcessInfo.processInfo.operatingSystemVersionString,
                                     sections: [("Mixer", mixerKV),
                                                ("Permissions", ["camera": perm]),
                                                ("Sources", Dictionary(uniqueKeysWithValues: availableSources.sorted().map { ($0, mixer.sources[$0] == nil ? "not running" : "running") })),
                                                ("Suggested next step", ["next": lastTruth.map { $0.state == .sendingFresh ? "Nothing to fix." : $0.text } ?? "Open Check Readiness (⇧⌘R)."])],
                                     recorder: Status.recorder)
    }
    @objc func copyDiagnostics() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(diagnosticText(), forType: .string)
        showNotice("Diagnostic report copied. It stays on this Mac unless you paste it somewhere.")
    }
    /// C20: reset chosen groups of settings, never everything at once. Scenes, look presets and recordings are
    /// your work and are not offered here; Privacy is never switched off by a reset.
    @objc func resetSomeSettings() {
        guard let w = window else { return }
        let groups: [(String, String)] = [
            ("window", "Window position and size"),
            ("workspace", "Workspace (compact mode, director view, guides)"),
            ("shortcuts", "Keyboard shortcuts"),
            ("quality", "Stream quality choices per camera"),
            ("names", "Camera names and favorites"),
        ]
        let boxes = groups.map { g -> NSButton in let b = NSButton(checkboxWithTitle: g.1, target: nil, action: nil); b.identifier = NSUserInterfaceItemIdentifier(g.0); return b }
        let stack = NSStackView(views: boxes); stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: CGFloat(boxes.count) * 24)
        let a = NSAlert()
        a.messageText = "Reset which settings?"
        a.informativeText = "Only the ticked groups go back to their defaults. Scenes, look presets, pairings and recordings are not touched."
        a.accessoryView = stack
        a.addButton(withTitle: "Reset Ticked Settings"); a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: w) { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            let picked = Set(boxes.filter { $0.state == .on }.compactMap { $0.identifier?.rawValue })
            guard !picked.isEmpty else { return }
            let d = UserDefaults.standard
            if picked.contains("window") {
                d.removeObject(forKey: Self.controlsHeightKey)
                self.desiredControlsHeight?.constant = 165
                self.resetWindowPosition()
            }
            if picked.contains("workspace") {
                if d.bool(forKey: "mixerCompact") { d.set(false, forKey: "mixerCompact"); self.setCompact(false) }
                if self.directorOn {
                    let item = NSApp.mainMenu?.items.compactMap({ $0.submenu?.items.first { $0.action == #selector(self.toggleDirector(_:)) } }).first
                    self.toggleDirector(item)
                }
                d.removeObject(forKey: "mixerDirector")
                self.clearSafeGuides()
            }
            if picked.contains("shortcuts") { self.shortcuts = ShortcutMap(); d.removeObject(forKey: "mixerShortcuts"); self.applyShortcuts() }
            if picked.contains("quality") { self.feedPlanner.pinned = [:]; d.removeObject(forKey: "feedPins"); self.planFeeds() }
            if picked.contains("names") { self.devices = DeviceRegistry(); self.saveDevices(); self.rebuildChoices(); self.syncControls() }
            Status.emit(["event": "mixer-settings-reset", "groups": Array(picked).sorted()])
            self.showNotice("Reset: " + groups.filter { picked.contains($0.0) }.map { $0.1.lowercased() }.joined(separator: "; ") + ".")
        }
    }

    @objc func testMicrophone() { AudioTestWindow.shared.show() }

    @objc func saveDiagnostics() {
        guard let window = window else { return }
        let p = NSSavePanel()
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"
        p.nameFieldStringValue = "DexCast Diagnostic \(f.string(from: Date())).txt"; p.allowedContentTypes = [.plainText]
        let text = diagnosticText()
        p.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let url = p.url else { return }
            do { try text.write(to: url, atomically: true, encoding: .utf8); self?.showNotice("Saved the diagnostic report.") }
            catch { self?.showNotice("Couldn't save: \(error.localizedDescription)") }
        }
    }

    @objc func recallPrevious() {
        guard let p = recall.previous else { showNotice("No previous scene yet. It appears after you switch scenes or go live."); return }
        switchScene(to: p, name: "Previous scene")
    }

    private func saveLibrary() {
        do { try libraryStore.save(library) } catch { showNotice("Couldn't save scenes: \(error.localizedDescription)") }
        refreshScenesMenu()
    }
    /// Filled now as well as on open, so the ⌃⌘1…9 pinned-scene shortcuts work before the menu was ever opened.
    func refreshScenesMenu() {
        if let m = NSApp.mainMenu?.item(withTitle: "Scenes")?.submenu { menuNeedsUpdate(m) }
    }
    private func sceneID(_ item: NSMenuItem) -> String? { item.representedObject as? String }

    @objc func saveSceneAs() {
        let current = scene
        askName(title: "Save scene", message: "Saves the layout, cameras, positions and looks. Be Right Back is never saved as on.",
                initial: "Scene \(library.scenes.count + 1)") { [weak self] name in
            guard let self = self else { return }
            let n = self.library.add(name, current)
            self.saveLibrary()
            self.showNotice("Saved “\(n.name)”.")
        }
    }
    @objc func applyLibraryScene(_ item: NSMenuItem) {
        guard let id = sceneID(item), let sc = library.scenes.first(where: { $0.id == id }) else { return }
        library.markApplied(id); saveLibrary()
        switchScene(to: sc.scene, name: sc.name)
    }
    @objc func updateLibraryScene(_ item: NSMenuItem) {
        guard let id = sceneID(item), let sc = library.scenes.first(where: { $0.id == id }) else { return }
        library.update(id, scene: scene); saveLibrary()
        showNotice("Updated “\(sc.name)” to the current scene.")
    }
    @objc func pinLibraryScene(_ item: NSMenuItem) { if let id = sceneID(item) { library.togglePin(id); saveLibrary() } }
    @objc func renameLibraryScene(_ item: NSMenuItem) {
        guard let id = sceneID(item), let sc = library.scenes.first(where: { $0.id == id }) else { return }
        askName(title: "Rename scene", message: "", initial: sc.name) { [weak self] name in
            guard let self = self else { return }
            if self.library.rename(id, name) { self.saveLibrary() } else { self.showNotice("A scene named “\(name)” already exists.") }
        }
    }
    @objc func duplicateLibraryScene(_ item: NSMenuItem) { if let id = sceneID(item), library.duplicate(id) != nil { saveLibrary() } }
    @objc func moveLibrarySceneUp(_ item: NSMenuItem) { if let id = sceneID(item) { library.move(id, by: -1); saveLibrary() } }
    @objc func moveLibrarySceneDown(_ item: NSMenuItem) { if let id = sceneID(item) { library.move(id, by: 1); saveLibrary() } }
    @objc func deleteLibraryScene(_ item: NSMenuItem) {
        guard let id = sceneID(item), let sc = library.scenes.first(where: { $0.id == id }) else { return }
        library.delete(id); saveLibrary()
        showNotice("Deleted “\(sc.name)”. Scenes ▸ Restore Deleted Scene brings it back.")
    }
    @objc func restoreLibraryScene(_ item: NSMenuItem) { if let id = sceneID(item), library.restore(id) { saveLibrary() } }
    @objc func addExampleScenes() {
        let ids = availableSources
        func first(_ f: (String) -> Bool) -> String? { ids.sorted().first(where: f) }
        let before = library.scenes.count
        library.addExamples(phone: first { $0.hasPrefix("android:") && !$0.contains("SM-X") },
                            tablet: first { $0.hasPrefix("android:") && $0.contains("SM-X") },
                            macCam: first { $0.hasPrefix("mac-cam:") }, screen: first { $0.hasPrefix("screen") })
        saveLibrary()
        let n = library.scenes.count - before
        showNotice(n == 0 ? "No example fits the cameras available now (or they already exist)." : "Added \(n) example scene\(n == 1 ? "" : "s"). Find them under Scenes ▸ All Scenes.")
    }
    @objc func exportScenes() {
        guard let window = window else { return }
        let p = NSSavePanel(); p.nameFieldStringValue = "DexCast Scenes.json"; p.allowedContentTypes = [.json]
        p.beginSheetModal(for: window) { [weak self] r in
            guard let self = self, r == .OK, let url = p.url else { return }
            do { try self.library.export().write(to: url, options: .atomic); self.showNotice("Exported \(self.library.scenes.count) scenes.") }
            catch { self.showNotice("Couldn't export: \(error.localizedDescription)") }
        }
    }
    @objc func importScenesAction() {
        guard let window = window else { return }
        let p = NSOpenPanel(); p.allowedContentTypes = [.json]; p.allowsMultipleSelection = false
        p.beginSheetModal(for: window) { [weak self] r in
            guard let self = self, r == .OK, let url = p.url else { return }
            do {
                let n = try self.library.importScenes(Data(contentsOf: url))
                self.saveLibrary()
                self.showNotice("Imported \(n) scene\(n == 1 ? "" : "s"). Existing scenes were not changed.")
            } catch { self.showNotice("That file isn't a DexCast scene export. Nothing was changed.") }
        }
    }
}

/// Q14 / Q26: a plain window that shows CVPixelBuffers it is handed (aspect-fit, no overlays, no capture of its own).
final class FrameWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let view = NSView()
    var onClose: (() -> Void)?

    init(title: String, note: String, autosave: String, allowsOnTop: Bool) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 400), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = title
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        window.minSize = NSSize(width: 240, height: 160)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.contentsGravity = .resizeAspect
        view.setAccessibilityLabel(title)
        view.setAccessibilityHelp(note)
        view.toolTip = note
        let content = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(view)
        var cs = [view.leadingAnchor.constraint(equalTo: content.leadingAnchor), view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                  view.topAnchor.constraint(equalTo: content.topAnchor)]
        if allowsOnTop {
            let onTop = NSButton(checkboxWithTitle: "Keep on top", target: self, action: #selector(toggleOnTop(_:)))
            onTop.font = .systemFont(ofSize: 12)
            onTop.state = UserDefaults.standard.bool(forKey: autosave + "OnTop") ? .on : .off
            window.level = onTop.state == .on ? .floating : .normal
            onTop.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(onTop)
            cs += [onTop.topAnchor.constraint(equalTo: view.bottomAnchor, constant: 4), onTop.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
                   onTop.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -4)]
            self.autosaveKey = autosave
        } else {
            cs.append(view.bottomAnchor.constraint(equalTo: content.bottomAnchor))
        }
        NSLayoutConstraint.activate(cs)
        window.contentView = content
        if !window.setFrameUsingName(autosave) { window.center() }
        window.setFrameAutosaveName(autosave)
    }

    private var autosaveKey = ""

    @objc private func toggleOnTop(_ b: NSButton) {
        window.level = b.state == .on ? .floating : .normal
        UserDefaults.standard.set(b.state == .on, forKey: autosaveKey + "OnTop")
    }

    func show(_ pb: CVPixelBuffer) {
        guard window.isVisible, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        view.layer?.contents = surface
    }

    func windowWillClose(_ notification: Notification) { view.layer?.contents = nil; onClose?() }
}

/// C05: every source as a stable row of chips under the preview. Status changes update chips in place (no reordering,
/// no moving targets). Drag a chip onto a tile (Q30), or press it for a menu of tiles (keyboard / VoiceOver path).
final class SourceTray: NSView {
    struct Item: Equatable { var id: String; var title: String; var role: String; var state: String; var color: NSColor }
    private let stack = NSStackView()
    private var chips: [String: TrayChip] = [:]
    private var order: [String] = []
    var onPress: ((String, NSView) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.documentView = stack
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor), scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor), scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            heightAnchor.constraint(equalToConstant: 44),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Sources. Drag one onto a tile, or press it to choose a tile.")
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Same ids in the same order: labels update in place. A different set of ids rebuilds the row.
    func update(_ items: [Item]) {
        let ids = items.map(\.id)
        if ids != order {
            stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
            chips = [:]
            for it in items {
                let c = TrayChip(id: it.id)
                c.onPress = { [weak self, weak c] in if let c = c { self?.onPress?(it.id, c) } }
                chips[it.id] = c
                stack.addArrangedSubview(c)
            }
            order = ids
        }
        for it in items { chips[it.id]?.set(it) }
    }
}

final class TrayChip: NSView, NSDraggingSource {
    let id: String
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let dot = NSView()
    var onPress: (() -> Void)?
    private var down: NSPoint?

    init(id: String) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.separatorColor.cgColor
        layer?.backgroundColor = NSColor.controlBackgroundColor.cgColor
        dot.wantsLayer = true; dot.layer?.cornerRadius = 4
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        detail.font = .systemFont(ofSize: 12); detail.textColor = .secondaryLabelColor
        for v in [dot, title, detail] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 8), dot.heightAnchor.constraint(equalToConstant: 8),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), dot.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            title.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6), title.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            detail.leadingAnchor.constraint(equalTo: title.leadingAnchor), detail.topAnchor.constraint(equalTo: title.bottomAnchor),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            heightAnchor.constraint(equalToConstant: 40), widthAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ it: SourceTray.Item) {
        if title.stringValue != it.title { title.stringValue = it.title }
        let d = it.role + " · " + it.state
        if detail.stringValue != d { detail.stringValue = d }
        dot.layer?.backgroundColor = it.color.cgColor
        setAccessibilityLabel("\(it.title), \(it.role), \(it.state)")
        setAccessibilityHelp("Press to choose a tile for this source, or drag it onto a tile.")
        toolTip = "Drag onto a tile, or click to choose a tile"
    }

    override func accessibilityPerformPress() -> Bool { onPress?(); return true }
    override func mouseDown(with e: NSEvent) { down = convert(e.locationInWindow, from: nil) }
    override func mouseDragged(with e: NSEvent) {
        guard let d = down else { return }
        let p = convert(e.locationInWindow, from: nil)
        guard hypot(p.x - d.x, p.y - d.y) > 4 else { return }
        down = nil
        let item = NSPasteboardItem()
        item.setString(id, forType: MixerEditOverlay.sourceType)
        let drag = NSDraggingItem(pasteboardWriter: item)
        let img = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) { cacheDisplay(in: bounds, to: rep); img.addRepresentation(rep) }
        drag.setDraggingFrame(bounds, contents: img)
        beginDraggingSession(with: [drag], event: e, source: self)
    }
    override func mouseUp(with e: NSEvent) { if down != nil { down = nil; onPress?() } }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }
}

/// Q34: searchable list of mixer shortcuts. Change… records the next key combination; conflicts and reserved
/// shortcuts are explained inline and not saved.
final class ShortcutEditor: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    typealias Row = (path: String, keys: String, scope: String, custom: Bool)
    private let window: NSWindow
    private let table = NSTableView()
    private let search = NSSearchField()
    private let message = NSTextField(labelWithString: "")
    private var all: [Row] = []
    private var rows: [Row] = []
    private let rowsFn: () -> [Row]
    private let assign: (String, KeyCombo?) -> String?
    private let reset: (String?) -> Void
    private let reference: () -> String

    init(rows: @escaping () -> [Row], assign: @escaping (String, KeyCombo?) -> String?, reset: @escaping (String?) -> Void, reference: @escaping () -> String) {
        rowsFn = rows; self.assign = assign; self.reset = reset; self.reference = reference
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        super.init()
        window.title = "Keyboard Shortcuts"
        window.isReleasedWhenClosed = false
        search.placeholderString = "Search commands"; search.delegate = self
        for (id, title, w) in [("path", "Command", 360.0), ("keys", "Shortcut", 110.0), ("scope", "Works in", 150.0)] {
            let c = NSTableColumn(identifier: .init(id)); c.title = title; c.width = w; table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(change)
        let sc = NSScrollView(); sc.documentView = table; sc.hasVerticalScroller = true
        sc.heightAnchor.constraint(greaterThanOrEqualToConstant: 280).isActive = true
        message.font = .systemFont(ofSize: 12); message.textColor = .systemRed
        let buttons = NSStackView(views: [NSButton(title: "Change…", target: self, action: #selector(change)),
                                          NSButton(title: "No Shortcut", target: self, action: #selector(clear)),
                                          NSButton(title: "Reset", target: self, action: #selector(resetOne)),
                                          NSButton(title: "Reset All", target: self, action: #selector(resetAll)),
                                          NSButton(title: "Copy Reference", target: self, action: #selector(copyRef))])
        let col = NSStackView(views: [search, sc, message, buttons]); col.orientation = .vertical; col.alignment = .leading
        col.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        sc.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -24).isActive = true
        window.contentView = col
        window.center()
    }

    func show() { reload(); window.makeKeyAndOrderFront(nil) }
    private func reload() {
        all = rowsFn()
        let q = search.stringValue.lowercased()
        rows = q.isEmpty ? all : all.filter { $0.path.lowercased().contains(q) || $0.keys.lowercased().contains(q) }
        table.reloadData()
    }
    func controlTextDidChange(_ obj: Notification) { reload() }
    private var selected: Row? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    @objc private func change() {
        guard let r = selected else { return }
        let rec = KeyRecorder(frame: NSRect(x: 0, y: 0, width: 260, height: 32))
        let a = NSAlert()
        a.messageText = "Press the new shortcut for “\(r.path)”"
        a.informativeText = "Use ⌘ or ⌃ with a key. macOS shortcuts (⌘Q, ⌘W, ⌘C…) can't be used."
        a.accessoryView = rec
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = rec
        a.beginSheetModal(for: window) { [weak self] resp in
            guard let self = self, resp == .alertFirstButtonReturn, let c = rec.combo else { return }
            self.message.stringValue = self.assign(r.path, c) ?? ""
            self.reload()
        }
    }
    @objc private func clear() { guard let r = selected else { return }; message.stringValue = assign(r.path, nil) ?? ""; reload() }
    @objc private func resetOne() { guard let r = selected else { return }; reset(r.path); message.stringValue = ""; reload() }
    @objc private func resetAll() { reset(nil); message.stringValue = ""; reload() }
    @objc private func copyRef() {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(reference(), forType: .string)
        message.textColor = .secondaryLabelColor; message.stringValue = "Copied the shortcut list."
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.message.textColor = .systemRed }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let t = NSTextField(labelWithString: col?.identifier.rawValue == "path" ? r.path : col?.identifier.rawValue == "keys" ? r.keys + (r.custom ? "  (changed)" : "") : r.scope)
        t.font = .systemFont(ofSize: 12); t.lineBreakMode = .byTruncatingTail
        return t
    }
}

/// Records one key combination.
final class KeyRecorder: NSView {
    private(set) var combo: KeyCombo?
    private let label = NSTextField(labelWithString: "Type a shortcut…")
    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.frame = bounds.insetBy(dx: 8, dy: 5)
        addSubview(label)
        wantsLayer = true; layer?.cornerRadius = 6; layer?.borderWidth = 1; layer?.borderColor = NSColor.controlAccentColor.cgColor
        setAccessibilityRole(.textField); setAccessibilityLabel("Shortcut recorder")
    }
    required init?(coder: NSCoder) { fatalError() }
    override var acceptsFirstResponder: Bool { true }
    override func performKeyEquivalent(with e: NSEvent) -> Bool { keyDown(with: e); return true }
    override func keyDown(with e: NSEvent) {
        guard let ch = e.charactersIgnoringModifiers?.lowercased(), !ch.isEmpty else { return }
        let m = e.modifierFlags
        let c = KeyCombo(key: ch, command: m.contains(.command), shift: m.contains(.shift), option: m.contains(.option), control: m.contains(.control))
        combo = c
        label.stringValue = c.display
        setAccessibilityValue(c.display)
    }
}

/// C19: searchable list of every menu command, with its shortcut. Runs the same action the menu item runs, so
/// enabling rules and Studio Mode semantics are identical. Escape closes it; Return runs the selected row.
final class CommandPalette: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSWindowDelegate {
    private let panel: NSPanel
    private let field = NSSearchField()
    private let table = NSTableView()
    private var all: [(PaletteCommand, NSMenuItem)] = []
    private var rows: [(PaletteCommand, NSMenuItem)] = []

    override init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360), styleMask: [.titled, .closable, .fullSizeContentView],
                        backing: .buffered, defer: true)
        super.init()
        panel.title = "Commands"
        panel.titleVisibility = .hidden
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.delegate = self
        field.placeholderString = "Type a command, e.g. Go Live, Privacy, Lock"
        field.font = .systemFont(ofSize: 15)
        field.delegate = self
        field.setAccessibilityLabel("Search commands")
        let col = NSTableColumn(identifier: .init("c")); col.width = 480
        table.addTableColumn(col); table.headerView = nil; table.rowHeight = 26
        table.dataSource = self; table.delegate = self
        table.target = self; table.doubleAction = #selector(runSelected)
        table.setAccessibilityLabel("Matching commands")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        let stack = NSStackView(views: [field, scroll]); stack.orientation = .vertical
        stack.edgeInsets = NSEdgeInsets(top: 28, left: 12, bottom: 12, right: 12)
        panel.contentView = stack
    }

    private weak var owner: NSWindow?

    func show(over window: NSWindow, menu: NSMenu?) {
        owner = window
        all = []
        func walk(_ m: NSMenu, _ prefix: String) {
            m.update()
            for i in m.items where !i.isSeparatorItem && !i.isHidden {
                let path = prefix.isEmpty ? i.title : prefix + " ▸ " + i.title
                if let sub = i.submenu { walk(sub, prefix.isEmpty ? i.title : path); continue }
                guard i.action != nil, !i.title.isEmpty else { continue }
                var keys = ""
                if !i.keyEquivalent.isEmpty {
                    let m = i.keyEquivalentModifierMask
                    keys = (m.contains(.control) ? "⌃" : "") + (m.contains(.option) ? "⌥" : "") + (m.contains(.shift) ? "⇧" : "") + (m.contains(.command) ? "⌘" : "")
                    keys += i.keyEquivalent == "\r" ? "↩" : i.keyEquivalent.uppercased()
                }
                all.append((PaletteCommand(path: path, shortcut: keys, enabled: i.isEnabled), i))
            }
        }
        if let menu = menu { walk(menu, "") }
        all.removeAll { $0.0.path.hasPrefix("Window ▸ Command Palette") }
        field.stringValue = ""
        filter()
        let f = window.frame
        panel.setFrameOrigin(NSPoint(x: f.midX - panel.frame.width / 2, y: f.maxY - panel.frame.height - 80))
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    private func filter() {
        let ranked = CommandSearch.rank(all.map { $0.0 }, query: field.stringValue)
        var pool = all
        rows = ranked.compactMap { c in pool.firstIndex { $0.0 == c }.map { pool.remove(at: $0) } }
        table.reloadData()
        if !rows.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            let d = sel == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let r = min(max(table.selectedRow + d, 0), rows.count - 1)
            if r >= 0 { table.selectRowIndexes([r], byExtendingSelection: false); table.scrollRowToVisible(r) }
            return true
        case #selector(NSResponder.insertNewline(_:)): runSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): panel.orderOut(nil); return true
        default: return false
        }
    }

    @objc private func runSelected() {
        let r = table.selectedRow
        guard rows.indices.contains(r) else { return }
        let (c, item) = rows[r]
        guard c.enabled, let action = item.action else { NSSound.beep(); return }
        panel.orderOut(nil)
        // Commands with no target (Undo, Copy…) follow the responder chain: give the mixer window key status first.
        owner?.makeKeyAndOrderFront(nil)
        let target = item.target
        DispatchQueue.main.async { NSApp.sendAction(action, to: target, from: item) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let (c, _) = rows[row]
        let t = NSTextField(labelWithString: "")
        let s = NSMutableAttributedString(string: c.path, attributes: [.font: NSFont.systemFont(ofSize: 13),
                                                                        .foregroundColor: c.enabled ? NSColor.labelColor : NSColor.secondaryLabelColor])
        if !c.shortcut.isEmpty { s.append(NSAttributedString(string: "   " + c.shortcut, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])) }
        if !c.enabled { s.append(NSAttributedString(string: "   (not available now)", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])) }
        t.attributedStringValue = s
        t.lineBreakMode = .byTruncatingTail
        return t
    }
}

final class FlippedClipView: NSClipView { override var isFlipped: Bool { true } }

/// 0.9.2: the mixer preview. onLayout runs after Auto Layout has sized it and its subviews (the edit overlay).
final class MixerPreviewView: NSView {
    var onLayout: (() -> Void)?
    override func layout() {
        super.layout()
        onLayout?()
    }
    /// For the manual picture layers: no implicit Core Animation (no cross-fade per frame, no swoop on resize).
    static let noAnimations: [String: CAAction] = [
        "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
        "hidden": NSNull(), "sublayers": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
    ]
}

/// v8.6: transparent layer over the mixer preview. Mouse positions go through MixViewMap (the picture is drawn
/// aspect-fit inside the view, so there can be bars) and then MixEdit. Nothing is drawn until the mouse is over
/// something draggable: a PiP window gets a thin outline and small grips, a split line or diagonal lights up.
final class MixerEditOverlay: NSView {
    var scene: () -> MixScene = { MixScene() }
    var onChange: ((MixScene, Bool) -> Void)?
    private(set) var hover: MixDrag?
    private var dragging: MixDrag?
    private var working = MixScene()
    private var tracking: NSTrackingArea?
    static let grabPoints = 9.0
    /// v8.7: right-click / ctrl-click / the "⋯" button on a tile: (slot, where to show the menu in view points).
    var onMenu: ((Int, NSPoint) -> Void)?
    /// v8.7: slots with no camera (empty tiles), whose "⋯" button is always shown.
    var emptySlots: Set<Int> = []
    private var hoverTile: MixTileRef?
    private var buttonDown: Int?
    static let buttonPoints = 28.0      // v8.10: was 22; the click area reaches a few points past the circle
    /// v8.8: drag the picture inside a tile to move it; scroll / pinch to zoom it. (slot, start point in output px)
    private var panSlot: Int?
    private var panStart = (x: 0.0, y: 0.0)
    private var panLook = TileLook()
    private var panMoved = false
    /// v8.8: zoom the feed under the pointer by `factor`, keeping the point under the pointer fixed. done = save.
    var onZoom: ((Int, Double, Double, Double, Bool) -> Void)?
    /// v8.8: source pixel size of a slot's camera (for keeping the picture from being dragged out of sight).
    var sourceSize: ((Int) -> (Double, Double)?)?
    /// v8.8: short text shown over the preview while zooming ("150 %").
    private var zoomBadge: (slot: Int, text: String, until: Date)?

    override var isFlipped: Bool { true }      // top-left origin, like MixGeometry
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }

    /// Q21: editor-only magnification; the scene and the output never change with it.
    var editorZoom = EditorZoom() { didSet { if editorZoom != oldValue { onEditorZoom?(editorZoom); needsDisplay = true } } }
    var onEditorZoom: ((EditorZoom) -> Void)?
    var map: MixViewMap { MixViewMap(width: Double(bounds.width), height: Double(bounds.height), zoom: editorZoom) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    // Pure-ish entry points (view-local points, top-left origin): the mouse overrides and the self-test call these.
    /// A plain click on the "⋯" button of a tile asks for its menu (and never starts a drag).
    func buttonAt(_ p: NSPoint) -> MixTileRef? {
        let m = map
        guard m.contains(x: Double(p.x), y: Double(p.y)) else { return nil }
        let hit = TileAssign.tiles(scene()).filter { ref in
            let b = TileAssign.button(ref, in: scene()), c = m.point(x: b.x, y: b.y)
            return hypot(Double(p.x) - c.x, Double(p.y) - c.y) <= Self.buttonPoints / 2 + 5
        }
        return hit.last                       // topmost tile's button
    }

    /// Right-click or ctrl-click: which slot is under the pointer (no drag).
    func menuSlot(at p: NSPoint) -> Int? {
        let n = map.normalized(x: Double(p.x), y: Double(p.y))
        return TileAssign.tile(at: n.x, y: n.y, in: scene())?.slot
    }

    // MARK: Confidence release: one gesture per pointer-down (menu > grip > resize/divider > ⌥-move > pan)

    /// Where the pointer went down, the scene then (restored by Escape / focus loss), and whether the drag has
    /// passed the movement threshold (so a click never nudges anything).
    private var downPoint: NSPoint?
    private var started = false
    private var original = MixScene()
    /// The tile under a click, selected on release when nothing was dragged.
    private var pressSlot: Int?
    static let dragThreshold = 3.0
    /// Preview-only snap guides while a PiP moves or resizes (Q01/Q02). Never in the output.
    private(set) var guides: [MixGuide] = []
    /// Snap tolerance in view points (0 = off). ⌘ held while dragging bypasses snapping.
    var snapPoints: () -> Double = { MixSnap.defaultPoints }
    /// Selection changed by a click (the contextual toolbar follows it).
    var onSelect: ((Int?) -> Void)?
    /// Arrow-key nudge of the selected tile, in output pixels. Returns false when the tile can't move.
    var onNudge: ((Int, Double, Double) -> Bool)?
    /// The grip under the pointer (drawn highlighted).
    private var hoverGrip: Int?
    var scale: PointScale { PointScale(map) }

    /// v8.8: `moveTile` (⌥ held) = drag the picture-in-picture window itself. 0.10: the six-dot grip at the top of
    /// every PiP moves it with no modifier; a plain drag on the picture still frames (pans) it.
    func pointerDown(_ p: NSPoint, control: Bool = false, moveTile: Bool = false) {
        buttonDown = nil
        panSlot = nil
        dragging = nil
        started = false
        guides = []
        pressSlot = nil
        downPoint = p
        if control { pointerMenu(p); return }
        if let b = buttonAt(p) { buttonDown = b.slot; return }      // the "⋯" button: a click, never a drag
        guard !showsBRB else { return }                              // break card on air: no accidental edits
        working = scene()
        original = working
        let m = map, n = m.normalized(x: Double(p.x), y: Double(p.y))
        let inside = m.contains(x: Double(p.x), y: Double(p.y))
        if inside { pressSlot = TileAssign.tile(at: n.x, y: n.y, in: working)?.slot }
        switch inside ? PipEditor.resolve(working, x: n.x, y: n.y, scale: scale, grabPoints: Self.grabPoints,
                                          menuPoints: Self.buttonPoints, menuSlots: [], moveTile: moveTile) : nil {
        case let .drag(d)?:
            dragging = d
        case let .pan(slot)?:
            panSlot = slot
            panStart = (n.x * Double(MixGeometry.outputWidth), n.y * Double(MixGeometry.outputHeight))
            panLook = working.look(slot)
            panMoved = false
        default:
            break
        }
        hover = dragging
        cursor(for: dragging, down: true).set()
        needsDisplay = true
    }

    /// Escape or focus loss mid-gesture: put the scene back exactly as it was before the pointer went down.
    /// Returns true when a gesture was active.
    @discardableResult
    func cancelGesture() -> Bool {
        let changed = (dragging != nil && started) || (panSlot != nil && panMoved)
        let active = dragging != nil || panSlot != nil || buttonDown != nil
        dragging = nil; panSlot = nil; panMoved = false; started = false; buttonDown = nil; pressSlot = nil
        guides = []
        if changed { onChange?(original, false) }
        if active { NSCursor.arrow.set(); onSelect?(selectedSlot) }
        needsDisplay = true
        return active
    }

    private func select(_ slot: Int?) {
        if shiftClick, let slot = slot, let main = selectedSlot, slot != main {
            // Q24: ⇧-click adds or removes a tile from the multi-selection; the first one stays the reference.
            if extraSelection.contains(slot) { extraSelection.remove(slot) } else { extraSelection.insert(slot) }
            onSelect?(main)
            return
        }
        extraSelection = []
        selectedSlot = slot
        onSelect?(slot)
    }
    /// Q24: tiles selected besides `selectedSlot` (⇧-click or ⇧⌘]).
    var extraSelection: Set<Int> = [] { didSet { if extraSelection != oldValue { needsDisplay = true } } }
    private var shiftClick = false

    func pointerMenu(_ p: NSPoint) {
        guard let slot = menuSlot(at: p) else { return }
        onMenu?(slot, p)
    }

    /// The tile rectangle (output pixels) showing `slot`.
    private func tileRect(_ slot: Int, in s: MixScene) -> MixRect? {
        guard let ref = TileAssign.tiles(s).first(where: { $0.slot == slot }) else { return nil }
        let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)
        return MixRect(x: ref.rect.x * W, y: ref.rect.y * H, w: ref.rect.w * W, h: ref.rect.h * H)
    }

    func pointerDragged(_ p: NSPoint, bypassSnap: Bool = false) {
        if let slot = panSlot {
            let n = map.normalized(x: Double(p.x), y: Double(p.y))
            let dx = n.x * Double(MixGeometry.outputWidth) - panStart.x, dy = n.y * Double(MixGeometry.outputHeight) - panStart.y
            if !panMoved && hypot(dx, dy) < 2 { return }
            panMoved = true
            var look = panLook
            if let r = tileRect(slot, in: working) {
                let src = sourceSize?(slot) ?? (16, 9)
                let mode = LookGeometry.mode(look, framing: working.framing[slot], sourcePrefersFill: true)
                LookGeometry.pan(&look, dx: dx, dy: dy, sourceW: src.0, sourceH: src.1, in: r, mode: mode)
            }
            working.setLook(slot, look)
            onChange?(working, false)
            needsDisplay = true
            return
        }
        guard buttonDown == nil, let d = dragging, let start = downPoint else { return }
        if !started {
            guard hypot(Double(p.x - start.x), Double(p.y - start.y)) >= Self.dragThreshold else { return }
            started = true
        }
        let n = map.normalized(x: Double(p.x), y: Double(p.y))
        guides = MixSnap.drag(&working, d, x: n.x, y: n.y, scale: scale, points: snapPoints(), bypass: bypassSnap)
        onChange?(working, false)
        needsDisplay = true
    }

    func pointerUp(_ p: NSPoint) {
        if let slot = buttonDown {
            buttonDown = nil
            if buttonAt(p)?.slot == slot { onMenu?(slot, p) }      // released on the same button: open its menu
            return
        }
        if let slot = panSlot {
            panSlot = nil
            if panMoved { onChange?(working, true) }               // a plain click changes nothing…
            else { select(slot) }                                   // …it selects the tile
            panMoved = false
            pointerMoved(p)
            return
        }
        guides = []
        guard let d = dragging else {
            if downPoint != nil, !showsBRB { select(pressSlot) }    // click on an empty tile / outside: (de)select
            downPoint = nil
            needsDisplay = true
            return
        }
        dragging = nil
        downPoint = nil
        if started {
            onChange?(working, true)                                // one commit (and one undo step) per gesture
            if case let .pipMove(i, _, _) = d, let slot = PipEditor.slot(ofInset: i, in: working) { select(slot) }
            if case let .pipResize(i, _) = d, let slot = PipEditor.slot(ofInset: i, in: working) { select(slot) }
        } else if let slot = pressSlot {
            select(slot)
        }
        started = false
        pointerMoved(p)
    }

    func pointerMoved(_ p: NSPoint) {
        let m = map, n = m.normalized(x: Double(p.x), y: Double(p.y))
        let inside = m.contains(x: Double(p.x), y: Double(p.y))
        let s = scene()
        var h: MixDrag?
        if inside, !showsBRB, case let .drag(d)? = PipEditor.resolve(s, x: n.x, y: n.y, scale: scale, grabPoints: Self.grabPoints,
                                                                       menuPoints: Self.buttonPoints, menuSlots: [], moveTile: false) {
            h = d
        }
        let g = inside ? PipEditor.grips(s, scale: scale).last(where: { PipGrip.contains($0.rect, x: n.x, y: n.y) })?.index : nil
        let t = inside ? TileAssign.tile(at: n.x, y: n.y, in: s) : nil
        if t != hoverTile { hoverTile = t; needsDisplay = true }
        if h != hover { hover = h; needsDisplay = true }
        if g != hoverGrip { hoverGrip = g; needsDisplay = true }
        if buttonAt(p) != nil { NSCursor.pointingHand.set() } else { cursor(for: h, down: false).set() }
    }

    func pointerLeft() {
        if hoverGrip != nil { hoverGrip = nil; needsDisplay = true }
        if dragging == nil, hover != nil { hover = nil; needsDisplay = true }
        if hoverTile != nil { hoverTile = nil; needsDisplay = true }
    }

    private func cursor(for d: MixDrag?, down: Bool) -> NSCursor {
        switch d {
        case .none: return .arrow
        case .splitX?: return .resizeLeftRight
        case .splitY?: return .resizeUpDown
        case .diagTop?, .diagBottom?: return .crosshair
        case .diagMove?: return .resizeLeftRight
        case .pipMove?: return down ? .closedHand : .openHand       // the grip or ⌥-drag moves the whole window
        case let .pipResize(_, h)?:
            switch h {
            case .left, .right: return .resizeLeftRight
            case .top, .bottom: return .resizeUpDown
            case .topLeft, .bottomRight: return Self.diagonalCursor(nwse: true)
            case .topRight, .bottomLeft: return Self.diagonalCursor(nwse: false)
            }
        }
    }

    /// Diagonal resize cursor for PiP corners (macOS 15 has native ones; older systems keep the crosshair).
    static func diagonalCursor(nwse: Bool) -> NSCursor {
        if #available(macOS 15.0, *) {
            return NSCursor.frameResize(position: nwse ? .topLeft : .topRight, directions: .all)
        }
        return .crosshair
    }

    /// A normalized frame rectangle in view points.
    func viewRect(_ r: MixRect) -> NSRect {
        let m = map, a = m.point(x: r.x, y: r.y), b = m.point(x: r.x + r.w, y: r.y + r.h)
        return NSRect(x: CGFloat(a.x), y: CGFloat(a.y), width: CGFloat(b.x - a.x), height: CGFloat(b.y - a.y))
    }

    /// The six-dot grip on every editable PiP, always visible (no hover, no modifier). Dark plate + white dots and
    /// border read on bright and dark pictures. Drawn from PipEditor.grips: the same rectangles the mouse hits.
    private func drawGrips() {
        let s = dragging != nil ? working : scene()
        for g in PipEditor.grips(s, scale: scale) {
            let r = viewRect(g.rect)
            let active: Bool = {
                if case let .pipMove(i, _, _)? = dragging { return i == g.index }
                return hoverGrip == g.index || selectedSlot == g.slot
            }()
            let plate = NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6)
            (active ? NSColor.controlAccentColor : NSColor.black.withAlphaComponent(0.66)).setFill(); plate.fill()
            NSColor.white.withAlphaComponent(0.92).setStroke(); plate.lineWidth = 1.5; plate.stroke()
            NSColor.white.setFill()
            let dot: CGFloat = g.size == .full ? 4.4 : 3.4
            for c in PipGrip.dots(in: g.rect) {
                let p = map.point(x: c.x, y: c.y)
                NSBezierPath(ovalIn: NSRect(x: CGFloat(p.x) - dot / 2, y: CGFloat(p.y) - dot / 2, width: dot, height: dot)).fill()
            }
        }
    }

    /// Snap guides (Q02): thin dashed lines across the picture, only while a PiP is being dragged.
    private func drawGuides() {
        guard dragging != nil, !guides.isEmpty else { return }
        let f = map.fitted
        for g in guides {
            let path = NSBezierPath()
            switch g {
            case let .vertical(x):
                let px = CGFloat(f.x + x * f.w)
                path.move(to: NSPoint(x: px, y: CGFloat(f.y))); path.line(to: NSPoint(x: px, y: CGFloat(f.y + f.h)))
            case let .horizontal(y):
                let py = CGFloat(f.y + y * f.h)
                path.move(to: NSPoint(x: CGFloat(f.x), y: py)); path.line(to: NSPoint(x: CGFloat(f.x + f.w), y: py))
            }
            path.lineWidth = 1.5
            path.setLineDash([6, 4], count: 2, phase: 0)
            NSColor.systemYellow.setStroke(); path.stroke()
        }
    }

    /// Locked tiles (Q04) say so in the preview only.
    private func drawLocks() {
        let s = scene()
        guard let locks = s.locks, !locks.isEmpty else { return }
        let text = NSAttributedString(string: "Locked", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                                                                     .foregroundColor: NSColor.white])
        let sz = text.size()
        for ref in TileAssign.tiles(s) where s.isLocked(ref.slot) {
            let r = viewRect(ref.rect)
            guard r.width > sz.width + 20, r.height > sz.height + 16 else { continue }
            let box = NSRect(x: r.minX + 8, y: r.minY + 8, width: sz.width + 14, height: sz.height + 6)
            NSColor.black.withAlphaComponent(0.66).setFill(); NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
            text.draw(at: NSPoint(x: box.minX + 7, y: box.minY + 3))
        }
    }

    /// One line across the top of the preview for modes that change what the preview means (rehearsal, compare).
    var banner: String? { didSet { if banner != oldValue { needsDisplay = true } } }
    private func drawBanner() {
        guard let b = banner else { return }
        let t = NSAttributedString(string: b, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: NSColor.black])
        let sz = t.size(), fr = map.frame
        let box = NSRect(x: fr.x + (fr.w - sz.width) / 2 - 10, y: fr.y + 6, width: sz.width + 20, height: sz.height + 8)
        NSColor.systemYellow.setFill(); NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        t.draw(at: NSPoint(x: box.minX + 10, y: box.minY + 4))
    }
    private func drawEditorZoomBadge() {
        guard !editorZoom.isFit else { return }
        let t = NSAttributedString(string: "Editor \(Int((editorZoom.level * 100).rounded())) % · ⌃⌘0 fits · ⌃-scroll pans",
                                   attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
        let sz = t.size(), fr = map.frame
        let box = NSRect(x: fr.x + fr.w - sz.width - 22, y: fr.y + fr.h - sz.height - 16, width: sz.width + 14, height: sz.height + 8)
        NSColor.black.withAlphaComponent(0.7).setFill(); NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        t.draw(at: NSPoint(x: box.minX + 7, y: box.minY + 4))
    }

    // MARK: Q30 drop a source from the tray onto a tile

    static let sourceType = NSPasteboard.PasteboardType("local.dexcast.mixer-source")
    var onDropSource: ((Int, String) -> Void)?
    /// What dropping here would do, e.g. "Replace in tile B". nil = can't drop.
    var describeDrop: ((Int, String) -> String?)?
    private var dropTarget: (slot: Int, text: String)? { didSet { needsDisplay = true } }

    private func dropSlot(_ sender: NSDraggingInfo) -> (Int, String)? {
        guard !showsBRB, let id = sender.draggingPasteboard.string(forType: Self.sourceType) else { return nil }
        let p = convert(sender.draggingLocation, from: nil), m = map, n = m.normalized(x: Double(p.x), y: Double(p.y))
        guard m.contains(x: Double(p.x), y: Double(p.y)) else { return nil }
        let s = scene()
        // Topmost tile under the point (PiP windows are drawn last).
        guard let ref = TileAssign.tiles(s).reversed().first(where: { t in
            let r = t.rect
            return n.x >= r.x && n.x <= r.x + r.w && n.y >= r.y && n.y <= r.y + r.h
        }) else { return nil }
        guard let text = describeDrop?(ref.slot, id) else { return nil }
        return (ref.slot, text)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (slot, text) = dropSlot(sender) else { dropTarget = nil; return [] }
        if dropTarget?.slot != slot || dropTarget?.text != text { dropTarget = (slot, text) }
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dropTarget = nil }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropTarget = nil }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropTarget = nil }
        guard let (slot, _) = dropSlot(sender), let id = sender.draggingPasteboard.string(forType: Self.sourceType) else { return false }
        onDropSource?(slot, id)
        return true
    }
    private func drawDropTarget() {
        guard let d = dropTarget, let ref = TileAssign.tiles(scene()).first(where: { $0.slot == d.slot }) else { return }
        let r = viewRect(ref.rect)
        NSColor.controlAccentColor.withAlphaComponent(0.25).setFill(); r.fill(using: .sourceOver)
        let path = NSBezierPath(rect: r.insetBy(dx: 2, dy: 2)); path.lineWidth = 4
        NSColor.controlAccentColor.setStroke(); path.stroke()
        let t = NSAttributedString(string: d.text, attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        let sz = t.size()
        let box = NSRect(x: r.midX - sz.width / 2 - 8, y: r.midY - sz.height / 2 - 4, width: sz.width + 16, height: sz.height + 8)
        NSColor.black.withAlphaComponent(0.75).setFill(); NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        t.draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4))
    }

    /// Q16: per-tile tally (LIVE / PREVIEW / Frozen / Reconnecting / Hidden / Unavailable). Preview chrome only.
    var tallies: [Int: Tally] = [:] { didSet { if tallies != oldValue { needsDisplay = true } } }
    /// M03: auto-framing status per slot (preview only).
    var framingBadges: [Int: String] = [:] { didSet { if framingBadges != oldValue { needsDisplay = true } } }
    /// Q25: composition guides drawn over the preview, never into the output.
    var safeGuides: Set<SafeGuide> = [] { didSet { if safeGuides != oldValue { needsDisplay = true } } }

    private func drawTallies() {
        let s = scene()
        for ref in TileAssign.tiles(s) {
            guard let t = tallies[ref.slot], t != .idle else { continue }
            let color: NSColor
            switch t {
            case .live: color = .systemRed
            case .preview: color = .systemGreen
            case .frozen, .reconnecting: color = .systemOrange
            case .hidden, .unavailable, .idle: color = .darkGray
            }
            let text = NSAttributedString(string: t.label, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .bold),
                                                                         .foregroundColor: NSColor.white])
            let sz = text.size(), r = viewRect(ref.rect)
            guard r.width > sz.width + 24, r.height > sz.height + 40 else { continue }
            let box = NSRect(x: r.minX + 8, y: r.maxY - sz.height - 14, width: sz.width + 12, height: sz.height + 6)
            color.withAlphaComponent(0.85).setFill(); NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: box.minX + 6, y: box.minY + 3))
            // Colour is never the only signal: the word is always drawn.
        }
        for ref in TileAssign.tiles(s) {
            guard let label = framingBadges[ref.slot] else { continue }
            let text = NSAttributedString(string: "◎ " + label, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                                                                            .foregroundColor: NSColor.white])
            let sz = text.size(), r = viewRect(ref.rect)
            guard r.width > sz.width + 24, r.height > sz.height + 70 else { continue }
            let box = NSRect(x: r.minX + 8, y: r.maxY - 2 * sz.height - 26, width: sz.width + 12, height: sz.height + 6)
            NSColor.systemIndigo.withAlphaComponent(0.85).setFill(); NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: box.minX + 6, y: box.minY + 3))
        }
    }

    private func drawSafeGuides() {
        guard !safeGuides.isEmpty else { return }
        let full = viewRect(MixRect(x: 0, y: 0, w: 1, h: 1))
        for g in SafeGuide.allCases where safeGuides.contains(g) {
            let r = viewRect(g.keep)
            if g.isMask {
                NSColor.black.withAlphaComponent(0.35).setFill()
                NSRect(x: full.minX, y: full.minY, width: r.minX - full.minX, height: full.height).fill(using: .sourceOver)
                NSRect(x: r.maxX, y: full.minY, width: full.maxX - r.maxX, height: full.height).fill(using: .sourceOver)
            }
            let path = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            path.lineWidth = 1
            path.setLineDash([3, 3], count: 2, phase: 0)
            NSColor.systemTeal.withAlphaComponent(0.9).setStroke(); path.stroke()
        }
    }

    /// VoiceOver: each grip is a button ("Move tile B"). Pressing it selects the tile so the arrow keys move it.
    override func accessibilityChildren() -> [Any]? {
        guard let window = window else { return super.accessibilityChildren() }
        let s = scene()
        return PipEditor.grips(s, scale: scale).map { g -> NSAccessibilityElement in
            let e = GripAccessibilityElement()
            e.setAccessibilityRole(.button)
            e.setAccessibilityLabel("Move tile \(["A", "B", "C", "D", "E", "F", "G", "H", "I"][safe: g.slot] ?? "?")")
            e.setAccessibilityHelp("Drag the grip to move the tile. Or press, then use the arrow keys.")
            e.setAccessibilityParent(self)
            e.setAccessibilityFrame(window.convertToScreen(convert(viewRect(g.rect), to: nil)))
            let slot = g.slot
            e.press = { [weak self] in self?.window?.makeFirstResponder(self); self?.select(slot); return true }
            return e
        }
    }

    /// v8.8: zoom the feed under `p` (view points) by `factor`.
    func zoomAt(_ p: NSPoint, factor: Double, done: Bool) {
        let m = map
        guard m.contains(x: Double(p.x), y: Double(p.y)) else { return }
        let n = m.normalized(x: Double(p.x), y: Double(p.y))
        guard let ref = TileAssign.tile(at: n.x, y: n.y, in: scene()), scene().slots[safe: ref.slot] ?? nil != nil else { return }
        onZoom?(ref.slot, factor, n.x * Double(MixGeometry.outputWidth), n.y * Double(MixGeometry.outputHeight), done)
    }

    func showZoomBadge(slot: Int, zoom: Double) { showBadge(slot: slot, text: "\(Int((zoom * 100).rounded())) %") }

    /// v8.10: tile picked with the keyboard (outlined in the preview only; Zoom never sees it). nil = none.
    var selectedSlot: Int? { didSet { needsDisplay = true } }

    private func drawSelection() {
        guard dragging == nil, let slot = selectedSlot, let r = tileRect(slot, in: scene()) else { return }
        let m = map
        let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)
        let a = m.point(x: r.x / W, y: r.y / H), b = m.point(x: (r.x + r.w) / W, y: (r.y + r.h) / H)
        let rect = NSRect(x: CGFloat(a.x), y: CGFloat(a.y), width: CGFloat(b.x - a.x), height: CGFloat(b.y - a.y)).insetBy(dx: 2, dy: 2)
        let path = NSBezierPath(rect: rect); path.lineWidth = 3
        NSColor.controlAccentColor.setStroke(); path.stroke()
        for extra in extraSelection {
            guard let er = tileRect(extra, in: scene()) else { continue }
            let ea = m.point(x: er.x / W, y: er.y / H), eb = m.point(x: (er.x + er.w) / W, y: (er.y + er.h) / H)
            let p2 = NSBezierPath(rect: NSRect(x: ea.x, y: ea.y, width: eb.x - ea.x, height: eb.y - ea.y).insetBy(dx: 2, dy: 2))
            p2.lineWidth = 2; p2.setLineDash([6, 3], count: 2, phase: 0)
            NSColor.controlAccentColor.setStroke(); p2.stroke()
        }
    }

    func showBadge(slot: Int, text: String) {
        zoomBadge = (slot, text, Date().addingTimeInterval(1.2))
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) { [weak self] in
            if let b = self?.zoomBadge, b.until <= Date() { self?.zoomBadge = nil; self?.needsDisplay = true }
        }
    }

    private var scrollAccum = 0.0
    override func scrollWheel(with e: NSEvent) {
        if !editorZoom.isFit, e.modifierFlags.contains(.control) || e.modifierFlags.contains(.shift) {
            // Q21: ⌃- or ⇧-scroll pans the magnified editor.
            let k: Double = e.hasPreciseScrollingDeltas ? 1 : 10
            editorZoom = editorZoom.panned(dx: Double(e.scrollingDeltaX) * k, dy: Double(e.scrollingDeltaY) * k, frame: map.frame)
            return
        }
        let dy = e.hasPreciseScrollingDeltas ? Double(e.scrollingDeltaY) / 200 : Double(e.scrollingDeltaY) / 10
        guard dy != 0 else { return }
        let trackpadGesture = e.phase != [] || e.momentumPhase != []
        zoomAt(local(e), factor: exp(dy), done: !trackpadGesture || e.phase == .ended)
    }
    override func magnify(with e: NSEvent) {
        zoomAt(local(e), factor: 1 + Double(e.magnification), done: e.phase == .ended)
    }
    /// Double-click a feed: its zoom and position go back to normal.
    var onResetZoom: ((Int) -> Void)?
    override func mouseUp(with e: NSEvent) {
        let wasPan = panSlot != nil, moved = panMoved
        shiftClick = e.modifierFlags.contains(.shift)
        defer { shiftClick = false }
        pointerUp(local(e))
        if e.clickCount == 2, wasPan, !moved, let slot = menuSlot(at: local(e)) { onResetZoom?(slot) }
    }

    private func local(_ e: NSEvent) -> NSPoint { convert(e.locationInWindow, from: nil) }
    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)                     // arrow keys / Escape come here next
        pointerDown(local(e), control: e.modifierFlags.contains(.control), moveTile: e.modifierFlags.contains(.option))
    }
    override func rightMouseDown(with e: NSEvent) { pointerMenu(local(e)) }
    /// ⌘ held while dragging: no snapping (⌥ stays "move the PiP").
    override func mouseDragged(with e: NSEvent) { pointerDragged(local(e), bypassSnap: e.modifierFlags.contains(.command)) }
    override func resignFirstResponder() -> Bool { cancelGesture(); return super.resignFirstResponder() }

    /// Escape cancels a drag (or clears the selection); arrows nudge the selected PiP by 1 px, ⇧ by 10 px.
    override func keyDown(with e: NSEvent) {
        switch e.keyCode {
        case 53:                                              // Escape
            if !cancelGesture(), selectedSlot != nil { select(nil) }
        case 123, 124, 125, 126:
            guard let slot = selectedSlot, dragging == nil, panSlot == nil else { super.keyDown(with: e); return }
            let step = e.modifierFlags.contains(.shift) ? 10.0 : 1.0
            let dx = e.keyCode == 123 ? -step : (e.keyCode == 124 ? step : 0)
            let dy = e.keyCode == 126 ? -step : (e.keyCode == 125 ? step : 0)
            if onNudge?(slot, dx, dy) != true { NSSound.beep() }
        default:
            super.keyDown(with: e)
        }
    }
    override func mouseMoved(with e: NSEvent) { pointerMoved(local(e)) }
    override func mouseExited(with e: NSEvent) { pointerLeft() }
    override func cursorUpdate(with e: NSEvent) { pointerMoved(local(e)) }

    /// The "⋯" buttons: on the hovered tile, and always on empty tiles.
    private func drawTileButtons() {
        guard dragging == nil else { return }
        let m = map, s = scene()
        for ref in TileAssign.tiles(s) {
            let show = emptySlots.contains(ref.slot) || hoverTile?.slot == ref.slot
            guard show else { continue }
            let b = TileAssign.button(ref, in: s), c = m.point(x: b.x, y: b.y)
            let r = CGFloat(Self.buttonPoints) / 2
            let circle = NSBezierPath(ovalIn: NSRect(x: CGFloat(c.x) - r, y: CGFloat(c.y) - r, width: 2 * r, height: 2 * r))
            NSColor.black.withAlphaComponent(0.55).setFill(); circle.fill()
            NSColor.white.withAlphaComponent(0.85).setStroke(); circle.lineWidth = 1; circle.stroke()
            NSColor.white.setFill()
            for k in -1...1 {
                let d = NSBezierPath(ovalIn: NSRect(x: CGFloat(c.x) + CGFloat(k) * 7 - 2.25, y: CGFloat(c.y) - 2.25, width: 4.5, height: 4.5)); d.fill()
            }
        }
    }

    private func drawZoomBadge() {
        guard let b = zoomBadge, b.until > Date(), let r = tileRect(b.slot, in: scene()) else { return }
        let m = map
        let c = m.point(x: (r.x + r.w / 2) / Double(MixGeometry.outputWidth), y: (r.y + r.h / 2) / Double(MixGeometry.outputHeight))
        let text = NSAttributedString(string: b.text, attributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.white])
        let sz = text.size()
        let box = NSRect(x: CGFloat(c.x) - sz.width / 2 - 8, y: CGFloat(c.y) - sz.height / 2 - 4, width: sz.width + 16, height: sz.height + 8)
        NSColor.black.withAlphaComponent(0.6).setFill(); NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        text.draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4))
    }

    /// v8.9: an empty tile says what to do (only in this preview; Zoom still gets a plain black tile).
    var holdingSources: Set<String> = [] {
        didSet {
            if holdingSources != oldValue {
                setAccessibilityHelp(holdingSources.isEmpty ? nil : "A camera is reconnecting.")
                needsDisplay = true
            }
        }
    }

    private func drawHoldBadges() {
        guard !holdingSources.isEmpty else { return }
        let scene = scene(), map = map
        let label = NSAttributedString(string: "Reconnecting…", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: NSColor.white,
        ])
        let size = label.size()
        for tile in TileAssign.tiles(scene) {
            guard let id = scene.slots[tile.slot], holdingSources.contains(id), !scene.look(tile.slot).hidden else { continue }
            let a = map.point(x: tile.rect.x, y: tile.rect.y)
            let b = map.point(x: tile.rect.x + tile.rect.w, y: tile.rect.y + tile.rect.h)
            guard b.x - a.x > size.width + 20, b.y - a.y > size.height + 16 else { continue }
            let badge = NSRect(x: (a.x + b.x - size.width) / 2 - 7, y: (a.y + b.y - size.height) / 2 - 4,
                               width: size.width + 14, height: size.height + 8)
            NSColor.black.withAlphaComponent(0.64).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
            label.draw(at: NSPoint(x: badge.minX + 7, y: badge.minY + 4))
        }
    }

    private func drawEmptyHints() {
        guard dragging == nil, !emptySlots.isEmpty else { return }
        let m = map, s = scene()
        for ref in TileAssign.tiles(s) where emptySlots.contains(ref.slot) {
            let a = m.point(x: ref.rect.x, y: ref.rect.y), b = m.point(x: ref.rect.x + ref.rect.w, y: ref.rect.y + ref.rect.h)
            let box = NSRect(x: CGFloat(a.x), y: CGFloat(a.y), width: CGFloat(b.x - a.x), height: CGFloat(b.y - a.y))
            guard box.width > 90, box.height > 40 else { continue }
            let size: CGFloat = box.width > 260 ? 14 : 12
            let para = NSMutableParagraphStyle(); para.alignment = .center
            let text = NSAttributedString(string: "Empty tile\nClick ⋯ to pick a camera", attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: NSColor.white.withAlphaComponent(0.8), .paragraphStyle: para])
            let h = text.boundingRect(with: NSSize(width: box.width - 16, height: box.height), options: [.usesLineFragmentOrigin]).height
            text.draw(with: NSRect(x: box.minX + 8, y: box.midY - h / 2, width: box.width - 16, height: h), options: [.usesLineFragmentOrigin])
        }
    }

    var showsBRB = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        drawBanner()
        guard !showsBRB else { return }
        let fr = map.frame
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState(); drawEditorZoomBadge(); drawDropTarget() }
        if !editorZoom.isFit { NSBezierPath(rect: NSRect(x: fr.x, y: fr.y, width: fr.w, height: fr.h)).addClip() }
        drawEmptyHints()
        drawHoldBadges()
        drawSelection()
        drawSafeGuides()
        drawLocks()
        drawTallies()
        drawGrips()
        drawGuides()
        drawTileButtons()
        drawZoomBadge()
        guard let h = dragging ?? hover else { return }
        let s = dragging != nil ? working : scene()
        let m = map
        func pt(_ x: Double, _ y: Double) -> NSPoint { let p = m.point(x: x, y: y); return NSPoint(x: p.x, y: p.y) }
        let white = NSColor.white.withAlphaComponent(0.9), shade = NSColor.black.withAlphaComponent(0.45)
        func grip(_ c: NSPoint, _ r: CGFloat = 4.5) {
            let o = NSBezierPath(ovalIn: NSRect(x: c.x - r - 1, y: c.y - r - 1, width: 2 * r + 2, height: 2 * r + 2)); shade.setFill(); o.fill()
            let i = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)); white.setFill(); i.fill()
        }
        func line(_ a: NSPoint, _ b: NSPoint) {
            for (color, w) in [(shade, CGFloat(4)), (white, CGFloat(2))] {
                let path = NSBezierPath(); path.move(to: a); path.line(to: b); path.lineWidth = w; color.setStroke(); path.stroke()
            }
        }
        switch h {
        case .splitX, .splitY:
            for hd in MixEdit.handles(s) {
                if case let .line(x1, y1, x2, y2) = hd, (h == .splitX) == (x1 == x2) {
                    line(pt(x1, y1), pt(x2, y2)); grip(pt((x1 + x2) / 2, (y1 + y2) / 2), 6)
                }
            }
        case .diagTop, .diagBottom, .diagMove:
            let d = MixEdit.diagonal(s)
            let a = pt(d.top, 0), b = pt(d.bottom, 1)
            line(a, b); grip(a); grip(b); grip(NSPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2), 6)
        case .pipMove(let i, _, _), .pipResize(let i, _):
            guard let r = MixEdit.pipRects(s)[safe: i] else { return }
            let tl = pt(r.x, r.y), br = pt(r.x + r.w, r.y + r.h)
            let rect = NSRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
            for (color, w) in [(shade, CGFloat(3.5)), (white, CGFloat(1.5))] {
                let path = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5)); path.lineWidth = w; color.setStroke(); path.stroke()
            }
            for c in [NSPoint(x: rect.minX, y: rect.minY), NSPoint(x: rect.maxX, y: rect.minY), NSPoint(x: rect.minX, y: rect.maxY), NSPoint(x: rect.maxX, y: rect.maxY)] { grip(c) }
            for c in [NSPoint(x: rect.midX, y: rect.minY), NSPoint(x: rect.midX, y: rect.maxY), NSPoint(x: rect.minX, y: rect.midY), NSPoint(x: rect.maxX, y: rect.midY)] { grip(c, 3) }
        }
    }
}

private extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }

/// Self-test: a window delegate that hands out its own undo manager.
final class UndoRoutingProbe: NSObject, NSWindowDelegate {
    let um = UndoManager()
    var value = 1
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { um }
}

/// A VoiceOver button for one PiP grip.
final class GripAccessibilityElement: NSAccessibilityElement {
    var press: (() -> Bool)?
    override func accessibilityPerformPress() -> Bool { press?() ?? false }
}

// MARK: - headless self-test (CI)

/// Synthetic frames through the real mixer: every layout, cut and fade, the Android decode path
/// (Annex B → ViewerDecoder → VideoToolbox → pixels) and output discovery. No camera or window needed.
enum MixerSelfTest {
    struct RGB { let r: Int, g: Int, b: Int }

    /// A plain colour frame, or nil if the buffer can't be made (the privacy card fails closed on nil).
    static func solidOrNil(_ w: Int, _ h: Int, _ c: RGB) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let p = pb else { return nil }
        return solidFill(p, w, h, c)
    }

    static func solidFill(_ p: CVPixelBuffer, _ w: Int, _ h: Int, _ c: RGB) -> CVPixelBuffer {
        CVPixelBufferLockBaseAddress(p, [])
        let base = CVPixelBufferGetBaseAddress(p)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(p)
        for y in 0..<h {
            let row = base + y * stride
            for x in 0..<w {
                row[x * 4] = UInt8(c.b); row[x * 4 + 1] = UInt8(c.g); row[x * 4 + 2] = UInt8(c.r); row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(p, [])
        return p
    }

    static func solid(_ w: Int, _ h: Int, _ c: RGB) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        let p = pb!
        CVPixelBufferLockBaseAddress(p, [])
        let base = CVPixelBufferGetBaseAddress(p)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(p)
        for y in 0..<h {
            let row = base + y * stride
            for x in 0..<w {
                row[x * 4] = UInt8(c.b); row[x * 4 + 1] = UInt8(c.g); row[x * 4 + 2] = UInt8(c.r); row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(p, [])
        return p
    }

    /// Pixel at (x, y), top-left origin.
    static func pixel(_ p: CVPixelBuffer, _ x: Int, _ y: Int) -> RGB {
        CVPixelBufferLockBaseAddress(p, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(p)!.assumingMemoryBound(to: UInt8.self)
        let px = base + y * CVPixelBufferGetBytesPerRow(p) + x * 4
        return RGB(r: Int(px[2]), g: Int(px[1]), b: Int(px[0]))
    }

    static func near(_ a: RGB, _ b: RGB, _ tol: Int = 40) -> Bool {
        abs(a.r - b.r) <= tol && abs(a.g - b.g) <= tol && abs(a.b - b.b) <= tol
    }

    static func run() -> Bool {
        var checks: [[String: Any]] = []
        var allOK = true
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            checks.append(["name": name, "ok": ok, "detail": detail])
            if !ok { allOK = false }
            print((ok ? "PASS " : "FAIL ") + name + (detail.isEmpty ? "" : " — " + detail))
        }

        let red = RGB(r: 255, g: 0, b: 0), green = RGB(r: 0, g: 255, b: 0)
        let blue = RGB(r: 0, g: 0, b: 255), yellow = RGB(r: 255, g: 255, b: 0), black = RGB(r: 0, g: 0, b: 0)
        let frames: [String: (CVPixelBuffer, Bool)] = [
            "a": (solid(1280, 720, red), true),
            "b": (solid(1280, 720, green), true),
            "c": (solid(1024, 768, blue), false),        // 4:3 "screen": fit with bars
            "d": (solid(640, 480, yellow), true),        // 4:3 camera: fill (cropped), no bars
        ]
        let e = MixerEngine()
        check("engine uses the GPU", true, e.usesGPU ? "Metal" : "software CoreImage (no GPU on this machine)")
        var s = MixScene()
        s.slots = ["a", "b", "c", "d"]
        s.transition = .cut
        var t = 0.0
        func frame(_ sc: MixScene) -> CVPixelBuffer? {
            t += 1
            e.setScene(sc, now: t)
            return e.render(e.compose(now: t) { frames[$0] })
        }
        func expect(_ name: String, _ pb: CVPixelBuffer?, _ points: [(Int, Int, RGB)]) {
            guard let pb = pb else { check(name, false, "no frame"); return }
            check(name + " size", CVPixelBufferGetWidth(pb) == 1920 && CVPixelBufferGetHeight(pb) == 1080)
            for (x, y, want) in points {
                let got = pixel(pb, x, y)
                check("\(name) @\(x),\(y)", near(got, want), "got \(got.r),\(got.g),\(got.b)")
            }
        }

        s.layout = .single; s.program = 0
        expect("single A", frame(s), [(960, 540, red), (10, 10, red), (1910, 1070, red)])
        s.program = 3
        expect("single D (4:3 camera fills)", frame(s), [(960, 540, yellow), (20, 540, yellow)])
        s.layout = .pip; s.program = 0
        let pipInset = MixGeometry.rects(.pip)[1]
        expect("pip", frame(s), [(400, 300, red), (Int(pipInset.midX), Int(pipInset.midY), green)])
        s.layout = .sideBySide
        expect("side by side", frame(s), [(480, 540, red), (1440, 540, green)])
        s.layout = .grid
        // Quadrant C holds a 4:3 screen fitted into 960x540: bars left and right, blue in the middle.
        expect("2x2", frame(s), [(480, 270, red), (1440, 270, green), (480, 810, blue), (1440, 810, yellow), (20, 810, black)])
        var empty = s; empty.slots = ["a", nil, nil, nil]
        expect("2x2 with one camera adapts to full screen", frame(empty), [(480, 270, red), (1440, 810, red)])

        // v8.4: all ten layouts with two cameras (the phone + tablet case): both must be on screen.
        for l in MixLayout.allCases {
            var two = MixScene(); two.transition = .cut; two.layout = l
            two.slots[0] = "a"; two.slots[1] = "b"
            let tiles = two.tiles()
            let want = l == .single ? [red] : [red, green]
            let pts = want.indices.compactMap { i in MixGeometry.probe(tiles, i).map { ($0.x, $0.y, want[i]) } }
            check("layout \(l.label): \(want.count) camera(s) placed", pts.count == want.count)
            expect("layout \(l.label)", frame(two), pts)
        }

        // v8.5: dragged dividers, a moved + flipped diagonal and a moved/resized PiP window render where the user put them.
        for (name, s) in draggedScenes() {
            let tiles = s.tiles()
            let pts = [red, green].indices.compactMap { i in MixGeometry.probe(tiles, i, params: s.currentParams).map { ($0.x, $0.y, [red, green][i]) } }
            check("dragged \(name): both cameras placed", pts.count == 2)
            expect("dragged \(name)", frame(s), pts)
        }

        // v8.6: the real overlay view, driven with mouse positions at several window sizes (incl. letterboxed ones):
        // grabbing the PiP where it is drawn moves it by the dragged distance, and a corner drag resizes it.
        for (w, h) in [(960.0, 540.0), (1600.0, 540.0), (500.0, 400.0), (1280.0, 700.0)] {
            let (ok, detail) = overlayDrag(width: w, height: h)
            check("preview drag at \(Int(w))x\(Int(h))", ok, detail)
        }

        // v8.7: right-click / ⋯ on a tile picks the right slot at several window sizes, and pressing the ⋯ never drags.
        for (w, h) in [(960.0, 540.0), (1600.0, 540.0), (500.0, 400.0)] {
            let (ok, detail) = tileMenuHit(width: w, height: h)
            check("tile menu hit-testing at \(Int(w))x\(Int(h))", ok, detail)
        }

        // Confidence release (P0): the six-dot grip moves a PiP with no modifier, at several preview sizes.
        for (w, h) in [(960.0, 540.0), (1600.0, 540.0), (640.0, 480.0), (1280.0, 700.0)] {
            for (name, ok, detail) in gripChecks(width: w, height: h) { check("grip \(Int(w))x\(Int(h)): \(name)", ok, detail) }
        }
        gripOutputChecks(check: check, frame: frame, green: green)
        for (name, ok, detail) in studioChromeChecks(frame: frame) { check(name, ok, detail) }
        for (name, ok, detail) in recordingChecks() { check(name, ok, detail) }
        // Phone/tablet microphone: the CoreAudio listing runs for real; a packet is never played while Privacy is on.
        let outs = MicRoute.outputDevices()
        check("microphone: output devices can be listed", true, outs.map(\.name).joined(separator: ", "))
        var r = MicRouting(source: "android:Test", outputUID: "x", outputName: "BlackHole 2ch"); r.privacy = true
        check("microphone: silenced while Privacy is on", !r.shouldPlay(from: "android:Test"), "")
        // M03: the detector never invents a person in an empty picture (no simulated tracking).
        if let blank = solidOrNil(640, 360, RGB(r: 40, g: 40, b: 40)) {
            check("auto framing finds no person in an empty picture", MixerController.detectPerson(blank) == nil)
        }
        let (undoOK, undoDetail) = undoRouting()
        check("Edit ▸ Undo reaches the mixer's undo manager", undoOK, undoDetail)

        // v8.8: per-feed zoom / pan / colour / transform, rendered by the real compositor.
        lookChecks(check: check, frame: frame)

        // Fade A -> B
        var f = MixScene(); f.slots = ["a", "b", nil, nil]; f.layout = .single; f.program = 0; f.transition = .cut
        _ = frame(f)                                   // A on air (cut in)
        var g = f; g.program = 1; g.transition = .fade // the new scene's setting decides: fade to B
        e.setScene(g, now: 100)
        let mid = e.render(e.compose(now: 100 + MixTransition.fadeSeconds / 2) { frames[$0] })
        if let m = mid {
            let p = pixel(m, 960, 540)
            check("fade midpoint mixes A and B", p.r > 60 && p.g > 60 && p.b < 40, "got \(p.r),\(p.g),\(p.b)")
        } else { check("fade midpoint", false, "no frame") }
        let end = e.render(e.compose(now: 100 + MixTransition.fadeSeconds + 0.05) { frames[$0] })
        expect("fade end", end, [(960, 540, green)])
        check("fade finished", !e.fading)
        var c = g; c.transition = .cut; c.program = 0
        e.setScene(c, now: 200)
        expect("cut is immediate", e.render(e.compose(now: 200) { frames[$0] }), [(960, 540, red)])

        var studio = StudioModeState(scene: c)
        studio.setEnabled(true)
        var draft = c; draft.program = 1
        studio.edit(draft)
        e.setScene(studio.liveScene, now: 201)
        expect("studio keeps the live picture", e.render(e.compose(now: 201) { frames[$0] }), [(960, 540, red)])
        check("studio takes the draft", studio.goLive())
        e.setScene(studio.liveScene, now: 202, take: true)
        expect("studio sends the draft after Go Live", e.render(e.compose(now: 202) { frames[$0] }), [(960, 540, green)])

        let hold = e.render(e.compose(now: 203, holding: ["b"]) { frames[$0] })
        if let hold {
            let p = pixel(hold, 960, 540)
            check("hold frame keeps the camera picture dimmed", p.g > 80 && p.g < 245)
        } else { check("hold frame renders", false) }
        expect("fresh frame clears the hold look", e.render(e.compose(now: 204) { frames[$0] }), [(960, 540, green)])

        let dark = solid(1280, 720, RGB(r: 65, g: 65, b: 65))
        let light = solid(1280, 720, RGB(r: 135, g: 135, b: 135))
        var colorScene = MixScene()
        colorScene.slots[0] = "camera"
        colorScene.transition = .cut
        if let match = e.matchColor(target: dark, look: TileLook(), reference: light, referenceLook: TileLook()) {
            colorScene.setLook(0, match)
            e.setScene(colorScene, now: 205)
            if let matched = e.render(e.compose(now: 205) { _ in (dark, true) }) {
                let got = pixel(matched, 960, 540).r
                check("match color moves rendered pixels toward the main camera", abs(got - 135) < 50, "got \(got), started at 65")
            } else { check("match color renders", false) }
        } else { check("match color has camera statistics", false) }

        var overlayScene = c
        overlayScene.overlays = MixOverlays(lowerThird: .init(title: "DexCast", subtitle: "Lower third"))
        e.setScene(overlayScene, now: 206)
        if let lower = e.render(e.compose(now: 206) { frames[$0] }) {
            let plate = pixel(lower, 54, 1020)
            check("lower third composites over camera pixels", plate.r < 110 && plate.b > 15)
            check("lower third leaves the middle of the camera visible", near(pixel(lower, 960, 540), red))
        } else { check("lower third renders", false) }
        overlayScene.overlays?.brbCard = .init(headline: "Be right back", enabled: true)
        e.setScene(overlayScene, now: 207)
        if let card = e.render(e.compose(now: 207) { frames[$0] }) {
            let p = pixel(card, 100, 100)
            check("Be Right Back covers the camera", p.r < 45 && p.b > 15)
        } else { check("Be Right Back renders", false) }
        overlayScene.overlays?.brbCard?.enabled = nil
        e.setScene(overlayScene, now: 208)
        expect("camera picture returns after Be Right Back", e.render(e.compose(now: 208) { frames[$0] }), [(960, 540, red)])

        // Dex Facade: real synthetic compositor proof, not just a protocol or UI assertion.
        var facadeScene = c
        facadeScene.overlays = MixOverlays(facade: .init(enabled: true, stage: .mainLoop))
        e.setScene(facadeScene, now: 210)
        if let fx = e.render(e.compose(now: 210) { frames[$0] }) {
            let edge = pixel(fx, 100, 100)
            check("Facade draws a peripheral panel over camera pixels", edge.r < 200)
            check("Face-safe Facade preserves the center", near(pixel(fx, 960, 540), red))
        } else { check("Facade renders", false) }
        facadeScene.overlays?.brbCard = .init(headline: "Be right back", enabled: true)
        e.setScene(facadeScene, now: 211)
        if let card = e.render(e.compose(now: 211) { frames[$0] }) {
            let p = pixel(card, 100, 100)
            check("BRB takes priority over Facade", p.r < 45 && p.b > 15)
        } else { check("BRB with Facade renders", false) }
        facadeScene.overlays?.brbCard?.enabled = nil
        e.setScene(facadeScene, now: 212)
        _ = e.render(e.compose(now: 212) { frames[$0] })
        facadeScene.overlays?.facade?.enabled = false
        facadeScene.transition = .fade
        e.setScene(facadeScene, now: 213, take: true)
        check("Hide Facade cancels stale output fade", !e.fading)
        expect("Hide Facade restores camera immediately", e.render(e.compose(now: 213) { frames[$0] }),
               [(960, 540, red), (100, 100, red)])

        // Throughput (2x2, all four inputs).
        let start = CACurrentMediaTime()
        e.setScene(s, now: 300)
        for i in 0..<60 { _ = e.render(e.compose(now: 300 + Double(i)) { frames[$0] }) }
        let ms = (CACurrentMediaTime() - start) * 1000 / 60
        check("2x2 renders under 33 ms/frame (30 fps)", ms < 33, String(format: "%.2f ms/frame", ms))

        // Android path loopback: H.264 Annex B -> ViewerDecoder.sampleTap -> PixelDecoder -> mixer.
        let loop = decodeLoopback(solid(1280, 720, red))
        switch loop {
        case .skipped(let why): check("decode loopback (H.264 Annex B -> pixels)", true, "SKIPPED: \(why)")
        case .ok(let px): check("decode loopback (H.264 Annex B -> pixels)", near(px, red, 60), "got \(px.r),\(px.g),\(px.b)")
        case .failed(let why): check("decode loopback (H.264 Annex B -> pixels)", false, why)
        }

        // v8.3.1: the pairing-code request starts on a network/session queue; the UI callback must arrive on MAIN
        // (it shows an NSAlert) and must not block that queue.
        let (codeOnMain, codeBlocked, codeMs) = codeRequestFromBackgroundQueue()
        check("pairing-code request is delivered on the main thread", codeOnMain == true,
              codeOnMain == nil ? "callback never arrived" : "main=\(codeOnMain!)")
        check("pairing-code request doesn't block the network queue", !codeBlocked, String(format: "%.0f ms", codeMs))
        check("no UI call ran off the main thread", UIGuard.violations.isEmpty, UIGuard.violations.joined(separator: ", "))

        check("tablet mixer command crosses the local socket", mixerBridgeRoundTrip())

        // Output discovery must never crash; on CI there is no camera extension.
        let names = VirtualCameraSink.deviceNames()
        check("virtual camera discovery runs", true, names.isEmpty ? "no virtual camera found" : names.joined(separator: ", "))

        Status.emit(["event": "mixer-selftest", "pass": allOK, "checks": checks.count, "msPerFrame": ms,
                     "failed": checks.filter { ($0["ok"] as? Bool) == false }.map { $0["name"] as? String ?? "" }])
        return allOK
    }

    private static func mixerBridgeRoundTrip() -> Bool {
        let name = "mx-" + String(UUID().uuidString.prefix(8))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        var scene = MixScene()
        guard let bridge = try? MixerBridge(folder: folder, handler: { command in
            command?.apply(to: &scene)
            return MixerState(available: true, layout: scene.layout.rawValue)
        }) else { return false }
        defer {
            withExtendedLifetime(bridge) {}
            try? FileManager.default.removeItem(at: folder)
        }
        func pump() { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        let deadline = Date().addingTimeInterval(2)
        let socket = folder.appendingPathComponent("control").path
        while !FileManager.default.fileExists(atPath: socket) && Date() < deadline { pump() }
        var replied = false
        var layout: String?
        MixerBridge.request(.init(action: "setLayout", layout: "pip"), folder: folder, queue: .main) { state in
            replied = true
            layout = state?.layout
        }
        while !replied && Date() < deadline { pump() }
        return layout == "pip"
    }

    /// Drives AndroidCameraSource.start() (no saved pairing, no code) from a background queue, like the real
    /// network path, and reports which thread the "needs code" callback ran on.
    static func codeRequestFromBackgroundQueue() -> (onMain: Bool?, queueBlocked: Bool, ms: Double) {
        let src = AndroidCameraSource(bonjour: "DexCast SELFTEST-NOPAIR")
        var onMain: Bool?
        src.onNeedsCode = { _ in onMain = Thread.isMainThread }
        let q = DispatchQueue(label: "dexcast.viewer.selftest")
        var returnedAt: CFTimeInterval = 0
        let t0 = CACurrentMediaTime()
        q.async { src.start(); returnedAt = CACurrentMediaTime() }
        // The main thread is idle here (the self-test runs before NSApplication.run), so spin its run loop.
        let deadline = Date().addingTimeInterval(3)
        while (onMain == nil || returnedAt == 0) && Date() < deadline { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        let ms = (returnedAt == 0 ? 3000 : (returnedAt - t0) * 1000)
        return (onMain, returnedAt == 0 || ms > 1000, ms)
    }

    /// Right-click picks the tile under the pointer; the "⋯" button opens that tile's menu without dragging.
    static func tileMenuHit(width: Double, height: Double) -> (Bool, String) {
        var s = MixScene(); s.transition = .cut; s.layout = .sideBySide; s.slots[0] = "a"; s.slots[1] = "b"
        let o = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: width, height: height))
        o.scene = { s }
        var changed = false, menuSlot: Int?
        o.onChange = { _, _ in changed = true }
        o.onMenu = { slot, _ in menuSlot = slot }
        let m = o.map
        let l = m.point(x: 0.2, y: 0.5), r = m.point(x: 0.8, y: 0.5)
        o.pointerMenu(NSPoint(x: l.x, y: l.y)); let left = menuSlot
        o.pointerMenu(NSPoint(x: r.x, y: r.y)); let right = menuSlot
        // press and release on the "⋯" of the right tile
        let ref = TileAssign.tiles(s)[1], b = TileAssign.button(ref, in: s), c = m.point(x: b.x, y: b.y)
        menuSlot = nil
        o.pointerDown(NSPoint(x: c.x, y: c.y))
        o.pointerDragged(NSPoint(x: c.x + 30, y: c.y + 30))
        o.pointerUp(NSPoint(x: c.x, y: c.y))
        let ok = left == 0 && right == 1 && menuSlot == 1 && !changed
        return (ok, "left=\(left ?? -1) right=\(right ?? -1) button=\(menuSlot ?? -1) dragged=\(changed)")
    }

    /// Drives MixerEditOverlay like the mouse would, in view points; returns whether the PiP landed where dragged.
    static func overlayDrag(width: Double, height: Double) -> (Bool, String) {
        var s = MixScene(); s.transition = .cut; s.layout = .pip; s.slots[0] = "a"; s.slots[1] = "b"
        let o = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: width, height: height))
        o.scene = { s }
        o.onChange = { new, _ in s = new }
        o.snapPoints = { 0 }                                 // exact distances: no snapping here
        let m = o.map, f = m.fitted
        let before = s.tiles()[1].rect
        // Move: grab the middle of the PiP, drag 40 x 25 view points.
        let c = m.point(x: (before.x + before.w / 2) / 1920, y: (before.y + before.h / 2) / 1080)
        o.pointerDown(NSPoint(x: c.x, y: c.y), moveTile: true)          // v8.8: ⌥-drag moves the PiP window
        o.pointerDragged(NSPoint(x: c.x - 40, y: c.y - 25))
        o.pointerUp(NSPoint(x: c.x - 40, y: c.y - 25))
        let moved = s.tiles()[1].rect
        let wantDX = -40 / f.w * 1920, wantDY = -25 / f.h * 1080
        let moveOK = abs((moved.x - before.x) - wantDX) < 3 && abs((moved.y - before.y) - wantDY) < 3
        // Resize: grab the bottom-right corner, pull it 60 view points to the lower-left (smaller).
        let corner = m.point(x: (moved.x + moved.w) / 1920, y: (moved.y + moved.h) / 1080)
        o.pointerDown(NSPoint(x: corner.x, y: corner.y))
        let grabbedResize = { if case .pipResize? = o.hover { return true } else { return false } }()
        o.pointerDragged(NSPoint(x: corner.x - 60, y: corner.y - 60))
        o.pointerUp(NSPoint(x: corner.x - 60, y: corner.y - 60))
        let after = s.tiles()[1].rect
        let sizeOK = grabbedResize && after.w < moved.w - 10 && abs(after.x - moved.x) < 3 && abs(after.y - moved.y) < 3
        // A click in the letterbox bar grabs nothing.
        var barOK = true
        if f.x > 5 { o.pointerDown(NSPoint(x: 2, y: 2)); barOK = o.hover == nil; o.pointerUp(NSPoint(x: 2, y: 2)) }
        return (moveOK && sizeOK && barOK, "move dx=\(Int(moved.x - before.x)) want \(Int(wantDX)); resize \(Int(moved.w))->\(Int(after.w)); grabbed=\(grabbedResize)")
    }

    /// Drives the real overlay with the mouse only (no modifier keys): grip moves, picture pans, Escape cancels,
    /// a click selects, locked tiles and the BRB card refuse edits, and Studio Mode edits only the draft.
    /// Q16 / Q25: tally badges and composition guides draw on the preview and never reach the output.
    /// M09: the pixel recorder writes a playable movie with the frames it was given (temp folder only).
    static func recordingChecks() -> [(String, Bool, String)] {
        var out: [(String, Bool, String)] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-selftest-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sessionDir = dir.appendingPathComponent("S", isDirectory: true)
        try? FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)
        let url = sessionDir.appendingPathComponent("p.mov")
        let q = DispatchQueue(label: "selftest.rec")
        let r = PixelRecorder(url: url, queue: q)
        guard let pb = solidOrNil(640, 360, RGB(r: 30, g: 160, b: 60)) else { return [("recorder test frame", false, "")] }
        // Frames arrive in real time when recording (the writer is real-time and may refuse a burst), so pace them.
        for k in 0..<15 { q.sync { r.append(pb, t: Double(k) / 15) }; Thread.sleep(forTimeInterval: 1.0 / 15) }
        let sem = DispatchSemaphore(value: 0)
        var ok = false, err: String?
        q.async { r.finish { o, e in ok = o; err = e; sem.signal() } }
        _ = sem.wait(timeout: .now() + 20)
        let dur = ok ? CMTimeGetSeconds(AVURLAsset(url: url).duration) : 0
        out.append(("studio recorder writes a movie", ok && FileManager.default.fileExists(atPath: url.path), err ?? ""))
        out.append(("studio recorder keeps the timeline", abs(dur - 14.0 / 15) < 0.1, "\(dur) s, \(q.sync { r.frames }) written, \(q.sync { r.dropped }) dropped"))
        var m = RecordingManifest(session: "t", source: "Webcam Mixer", files: [.init(name: "p.mov", role: "program", label: "Program")], startedAt: Date(), audio: false)
        m.addMarker(at: 0.5, name: "a"); m.finish(at: Date(), duration: dur)
        try? m.encoded()?.write(to: sessionDir.appendingPathComponent(RecordingManifest.sessionFileName))
        let listed = RecordingBrowser.scan(folder: dir, active: [])
        out.append(("recording browser lists the session as complete with its marker",
                    listed.count == 1 && listed.first?.status == .complete && listed.first?.manifest?.markers.count == 1,
                    listed.map { $0.status.label }.joined(separator: ",")))
        return out
    }

    static func studioChromeChecks(frame: (MixScene) -> CVPixelBuffer?) -> [(String, Bool, String)] {
        var out: [(String, Bool, String)] = []
        var s = MixScene(); s.transition = .cut; s.layout = .pip; s.slots[0] = "a"; s.slots[1] = "b"
        let o = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        o.scene = { s }
        func render() -> NSBitmapImageRep? {
            guard let rep = o.bitmapImageRepForCachingDisplay(in: o.bounds) else { return nil }
            o.cacheDisplay(in: o.bounds, to: rep); return rep
        }
        let plain = render(), outBefore = frame(s)
        o.safeGuides = [.square]
        o.tallies = [0: .live, 1: .preview]
        let drawn = render()
        // Square guide's left edge sits at x = (1920-1080)/2/1920 of the width.
        // Scan a small box around it (the line is dashed and the cache may be 2x), in the rep's own pixels.
        let k = Double(drawn?.pixelsWide ?? 960) / 960
        let gx = 960.0 * (1 - 1080.0 / 1920) / 2
        func maxAlpha(_ rep: NSBitmapImageRep?) -> CGFloat {
            guard let rep = rep else { return 0 }
            var a: CGFloat = 0
            for x in Int((gx - 3) * k)...Int((gx + 3) * k) { for y in Int(100 * k)...Int(112 * k) { a = max(a, rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) } }
            return a
        }
        let before = maxAlpha(plain), after = maxAlpha(drawn)
        out.append(("square guide draws on the preview", after > before, "alpha \(before) → \(after)"))
        let mask = drawn?.colorAt(x: Int(20 * k), y: Int(270 * k))?.alphaComponent ?? 0
        out.append(("square guide dims outside the crop", mask > 0.2, "alpha \(mask)"))
        // The output for the same scene is unaffected by preview chrome: same green as without it.
        if let a = outBefore, let b = frame(s) {
            // Where the square guide's dashed edge, its mask and the badges would be, the output is unchanged.
            let probes = [(420, 200), (30, 540), (60, 1040), (1500, 900), (960, 540)]
            let diff = probes.filter { p in let x = pixel(a, p.0, p.1), y = pixel(b, p.0, p.1); return x.r != y.r || x.g != y.g || x.b != y.b }
            out.append(("guides and tally never reach the output", diff.isEmpty, diff.map { "\($0.0),\($0.1)" }.joined(separator: " ")))
        } else { out.append(("guides and tally never reach the output", false, "no frame")) }
        // Restack through the model swaps layers and keeps both windows where they were.
        var r = s; r.slots[2] = "c"
        let before3 = MixEdit.pipRects(r)
        let moved = PipEditor.restack(&r, slot: 1, .front)
        out.append(("Bring to Front keeps window geometry", moved && MixEdit.pipRects(r)[1] == before3[0], ""))
        // Editor magnifier: the view centre maps to the zoom centre, and a grip stays under the pointer.
        o.safeGuides = []; o.tallies = [:]
        let outFit = frame(s)
        o.editorZoom = EditorZoom(level: 2, center: (0.75, 0.75))
        let m = o.map, mid = m.normalized(x: 480, y: 270)
        out.append(("2x editor maps view centre to zoom centre", abs(mid.x - 0.75) < 0.002 && abs(mid.y - 0.75) < 0.002, "\(mid)"))
        if let pip = MixEdit.pipRects(s).last {
            let gp = m.point(x: pip.x + pip.w, y: pip.y + pip.h), back = m.normalized(x: gp.x, y: gp.y)
            out.append(("2x editor round-trips the grip corner", abs(back.x - (pip.x + pip.w)) < 1e-6 && abs(back.y - (pip.y + pip.h)) < 1e-6, ""))
        }
        _ = render()
        if let a = outFit, let b = frame(s) {
            let probes = [(960, 540), (100, 100), (1800, 1000)]
            let diff = probes.filter { p in let x = pixel(a, p.0, p.1), y = pixel(b, p.0, p.1); return x.r != y.r || x.g != y.g || x.b != y.b }
            out.append(("editor magnifier never reaches the output", diff.isEmpty, ""))
        }
        o.editorZoom = EditorZoom()
        out.append(("Fit Editor restores the full frame", o.map.frame == MixViewMap(width: 960, height: 540).frame, ""))
        // A simulated source labels itself and never claims to be a camera.
        let sim = SimulatedSource(index: 1)
        out.append(("simulated source is labelled", sim.id.hasPrefix("sim:") && sim.status.contains("rehearsal"), sim.status))
        return out
    }

    static func gripChecks(width: Double, height: Double) -> [(String, Bool, String)] {
        var out: [(String, Bool, String)] = []
        func base() -> MixScene {
            var s = MixScene(); s.transition = .cut; s.layout = .pip; s.slots[0] = "a"; s.slots[1] = "b"
            var look = TileLook(); look.zoom = 1.5; look.panX = 0.1; look.brightness = 0.2
            s.setLook(1, look)
            return s
        }
        var s = base()
        var commits = 0
        let o = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: width, height: height))
        o.scene = { s }
        o.onChange = { new, done in s = new; if done { commits += 1 } }
        o.snapPoints = { 0 }
        let m = o.map, f = m.fitted
        guard let g = PipEditor.grips(s, scale: o.scale).first else { return [("grip shown", false, "no grip")] }
        let gp = m.point(x: g.rect.x + g.rect.w / 2, y: g.rect.y + g.rect.h / 2)
        let gc = NSPoint(x: gp.x, y: gp.y)
        out.append(("grip is at least 20 pt tall", g.rect.h / o.scale.y >= 20, String(format: "%.0f pt", g.rect.h / o.scale.y)))

        // 1. Mouse-only move by the grip.
        let before = s.tiles()[1].rect, look = s.look(1)
        o.pointerMoved(gc)
        let hoverMove: Bool = { if case .pipMove? = o.hover { return true }; return false }()
        o.pointerDown(gc)
        o.pointerDragged(NSPoint(x: gc.x - 50, y: gc.y - 30))
        o.pointerDragged(NSPoint(x: gc.x - 60, y: gc.y - 35))
        o.pointerUp(NSPoint(x: gc.x - 60, y: gc.y - 35))
        let after = s.tiles()[1].rect
        let wantDX = -60 / f.w * 1920, wantDY = -35 / f.h * 1080
        out.append(("hovering the grip offers a move", hoverMove, ""))
        out.append(("grip drag moves the whole window", abs((after.x - before.x) - wantDX) < 3 && abs((after.y - before.y) - wantDY) < 3,
                    "dx=\(Int(after.x - before.x)) want \(Int(wantDX)), dy=\(Int(after.y - before.y)) want \(Int(wantDY))"))
        out.append(("grip drag keeps the size", abs(after.w - before.w) <= 1 && abs(after.h - before.h) <= 1, ""))
        out.append(("grip drag leaves framing and look alone", s.look(1) == look, ""))
        out.append(("one commit per drag", commits == 1, "commits=\(commits)"))
        out.append(("moved tile is selected", o.selectedSlot == 1, "selected=\(o.selectedSlot ?? -1)"))

        // 2. A plain drag on the picture still frames it (pan), not move.
        let r2 = s.tiles()[1].rect
        let pic = m.point(x: (r2.x + r2.w / 2) / 1920, y: (r2.y + r2.h * 0.8) / 1080)
        let pp = NSPoint(x: pic.x, y: pic.y)
        o.pointerDown(pp); o.pointerDragged(NSPoint(x: pp.x + 20, y: pp.y)); o.pointerUp(NSPoint(x: pp.x + 20, y: pp.y))
        out.append(("picture drag pans, the window stays", s.tiles()[1].rect == r2 && s.look(1).panX != look.panX, "panX=\(s.look(1).panX)"))

        // 3. Escape mid-drag restores the pre-drag scene; nothing is committed.
        let beforeCancel = s, commitsBefore = commits
        guard let g3 = PipEditor.grips(s, scale: o.scale).first else { return out + [("grip after move", false, "")] }
        let c3 = m.point(x: g3.rect.x + g3.rect.w / 2, y: g3.rect.y + g3.rect.h / 2)
        o.pointerDown(NSPoint(x: c3.x, y: c3.y)); o.pointerDragged(NSPoint(x: c3.x + 40, y: c3.y + 20))
        let movedDuring = s != beforeCancel
        _ = o.cancelGesture()
        o.pointerUp(NSPoint(x: c3.x + 40, y: c3.y + 20))
        out.append(("Escape cancels and restores", movedDuring && s == beforeCancel && commits == commitsBefore, ""))

        // 4. A click (under the movement threshold) changes nothing and selects the tile.
        o.selectedSlot = nil
        o.pointerDown(NSPoint(x: c3.x, y: c3.y)); o.pointerDragged(NSPoint(x: c3.x + 1, y: c3.y + 1)); o.pointerUp(NSPoint(x: c3.x + 1, y: c3.y + 1))
        out.append(("a click on the grip only selects", s == beforeCancel && o.selectedSlot == 1, ""))

        // 5. Locked tile: no grip, no move, no pan.
        s.setLocked(1, true)
        let locked = s
        o.pointerDown(NSPoint(x: c3.x, y: c3.y)); o.pointerDragged(NSPoint(x: c3.x + 40, y: c3.y + 20)); o.pointerUp(NSPoint(x: c3.x + 40, y: c3.y + 20))
        o.pointerDown(pp); o.pointerDragged(NSPoint(x: pp.x + 30, y: pp.y)); o.pointerUp(NSPoint(x: pp.x + 30, y: pp.y))
        out.append(("locked tile can't be moved or reframed", s == locked && PipEditor.grips(s, scale: o.scale).isEmpty, ""))
        s.setLocked(1, false)

        // 6. Be Right Back on air: no accidental edits.
        o.showsBRB = true
        let brb = s
        o.pointerDown(NSPoint(x: c3.x, y: c3.y)); o.pointerDragged(NSPoint(x: c3.x + 40, y: c3.y + 20)); o.pointerUp(NSPoint(x: c3.x + 40, y: c3.y + 20))
        out.append(("no edits while Be Right Back is on", s == brb, ""))
        o.showsBRB = false

        // 7. Studio Mode: the grip edits the draft; the live scene is untouched until Go Live.
        var studio = StudioModeState(scene: base())
        studio.setEnabled(true)
        let live = studio.liveScene
        o.scene = { studio.draftScene }
        o.onChange = { new, _ in studio.edit(new) }
        if let g7 = PipEditor.grips(studio.draftScene, scale: o.scale).first {
            let c7 = m.point(x: g7.rect.x + g7.rect.w / 2, y: g7.rect.y + g7.rect.h / 2)
            o.pointerDown(NSPoint(x: c7.x, y: c7.y)); o.pointerDragged(NSPoint(x: c7.x - 80, y: c7.y - 40)); o.pointerUp(NSPoint(x: c7.x - 80, y: c7.y - 40))
        }
        out.append(("Studio Mode: grip edits only the draft", studio.liveScene == live && studio.draftScene != live && studio.hasPendingChanges, ""))
        return out
    }

    /// Editing chrome (grip, selection, guides, toolbar) lives in the overlay view; the output picture under the
    /// grip is the camera, the same with the chrome shown or hidden.
    static func gripOutputChecks(check: (String, Bool, String) -> Void, frame: (MixScene) -> CVPixelBuffer?, green: RGB) {
        var s = MixScene(); s.transition = .cut; s.layout = .pip; s.slots[0] = "a"; s.slots[1] = "b"
        let o = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        o.scene = { s }
        guard let g = PipEditor.grips(s, scale: o.scale).first, let hidden = frame(s) else { check("output under the grip", false, "no grip/frame"); return }
        let gx = Int((g.rect.x + g.rect.w / 2) * 1920), gy = Int((g.rect.y + g.rect.h / 2) * 1080)
        o.selectedSlot = 1
        o.pointerMoved(NSPoint(x: o.map.point(x: g.rect.midX, y: g.rect.midY).x, y: o.map.point(x: g.rect.midX, y: g.rect.midY).y))
        o.display()                                          // draw the chrome into the view
        guard let shown = frame(s) else { check("output under the grip", false, "no frame"); return }
        let probes = [(gx, gy), (gx - 20, gy), (gx + 20, gy + 8), (Int(MixEdit.pipRects(s)[0].x * 1920) + 4, gy)]
        let same = probes.allSatisfy { p in
            let a = pixel(hidden, p.0, p.1), b = pixel(shown, p.0, p.1)
            return a.r == b.r && a.g == b.g && a.b == b.b
        }
        let cam = pixel(shown, gx, gy)
        check("output pixels identical with editing chrome shown or hidden", same, "")
        check("output under the grip is the camera, not the grip", near(cam, green), "got \(cam.r),\(cam.g),\(cam.b)")
        o.selectedSlot = nil
    }

    /// The Edit menu sends undo: with no target. The window must route it to the undo manager its delegate gives.
    static func undoRouting() -> (Bool, String) {
        let probe = UndoRoutingProbe()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        w.delegate = probe
        probe.um.groupsByEvent = false                       // no event loop here: group explicitly
        probe.um.beginUndoGrouping()
        probe.um.registerUndo(withTarget: probe) { $0.value = 0 }
        probe.um.endUndoGrouping()
        let routed = w.undoManager === probe.um
        let sent = NSApp.sendAction(Selector(("undo:")), to: w, from: nil)
        w.delegate = nil
        return (routed && sent && probe.value == 0, "routed=\(routed) sent=\(sent) value=\(probe.value)")
    }

    /// Scenes as if the user dragged things in the preview (two cameras "a" and "b").
    static func draggedScenes() -> [(String, MixScene)] {
        func two(_ l: MixLayout) -> MixScene { var s = MixScene(); s.transition = .cut; s.layout = l; s.slots[0] = "a"; s.slots[1] = "b"; return s }
        var sbs = two(.sideBySide); MixEdit.drag(&sbs, .splitX, x: 0.3, y: 0.5)
        var st = two(.stacked); MixEdit.drag(&st, .splitY, x: 0.5, y: 0.7)
        var side = two(.sidebar); MixEdit.drag(&side, .splitX, x: 0.55, y: 0.5)
        var diag = two(.diagonal); MixEdit.drag(&diag, .diagTop, x: 0.3, y: 0); MixEdit.flipDiagonal(&diag)
        var pip = two(.pip); MixEdit.drag(&pip, .pipMove(index: 0, dx: 0, dy: 0), x: 0.05, y: 0.05)
        MixEdit.drag(&pip, .pipResize(index: 0), x: 0.45, y: 0.45)
        return [("side by side 30/70", sbs), ("stacked 70/30", st), ("sidebar 55/45", side),
                ("diagonal moved + flipped", diag), ("PiP moved to top-left + resized", pip)]
    }

    /// A picture split into four colour quadrants (top-left origin): TL red, TR green, BL blue, BR yellow.
    static func quadrants(_ w: Int, _ h: Int) -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        let p = pb!
        CVPixelBufferLockBaseAddress(p, [])
        let base = CVPixelBufferGetBaseAddress(p)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(p)
        for y in 0..<h {
            for x in 0..<w {
                let c: (UInt8, UInt8, UInt8) = y < h / 2 ? (x < w / 2 ? (0, 0, 255) : (0, 255, 0)) : (x < w / 2 ? (255, 0, 0) : (0, 255, 255))
                let px = base + y * stride + x * 4
                px[0] = c.0; px[1] = c.1; px[2] = c.2; px[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(p, [])
        return p
    }

    /// v8.8: renders quadrant pictures through the mixer with per-feed looks and checks pixels (top-left origin).
    static func lookChecks(check: (String, Bool, String) -> Void, frame outer: (MixScene) -> CVPixelBuffer?) {
        let red = RGB(r: 255, g: 0, b: 0), green = RGB(r: 0, g: 255, b: 0), blue = RGB(r: 0, g: 0, b: 255)
        let yellow = RGB(r: 255, g: 255, b: 0), black = RGB(r: 0, g: 0, b: 0)
        let q = quadrants(1280, 720)
        let e = MixerEngine()
        var t = 0.0
        func render(_ s: MixScene, _ src: CVPixelBuffer = q) -> CVPixelBuffer? {
            t += 1; e.setScene(s, now: t)
            return e.render(e.compose(now: t) { $0 == "q" ? (src, true) : nil })
        }
        func at(_ pb: CVPixelBuffer?, _ x: Int, _ y: Int) -> RGB { pb.map { pixel($0, x, y) } ?? RGB(r: -999, g: 0, b: 0) }
        func expect(_ name: String, _ pb: CVPixelBuffer?, _ pts: [(Int, Int, RGB)], tol: Int = 40) {
            guard let pb = pb else { check(name, false, "no frame"); return }
            var ok = true, detail: [String] = []
            for (x, y, want) in pts {
                let got = pixel(pb, x, y)
                if !near(got, want, tol) { ok = false }
                detail.append("@\(x),\(y)=\(got.r),\(got.g),\(got.b)")
            }
            check(name, ok, detail.joined(separator: " "))
        }
        var s = MixScene(); s.transition = .cut; s.layout = .single; s.slots[0] = "q"
        let tl = (480, 270), tr = (1440, 270), bl = (480, 810), br = (1440, 810)
        expect("0.8.8 default look = plain picture", render(s), [(tl.0, tl.1, red), (tr.0, tr.1, green), (bl.0, bl.1, blue), (br.0, br.1, yellow)])

        var z = s; var l = TileLook(); l.zoom = 2; z.setLook(0, l)
        expect("0.8.8 zoom 2x: each quadrant grows (point near centre shows the corner colour)", render(z), [(700, 400, red), (1220, 400, green), (700, 680, blue), (1220, 680, yellow)])

        var o = s; l = TileLook(); l.zoom = 0.5; o.setLook(0, l)
        expect("0.8.8 pull out (zoom 50 %): smaller picture with black around", render(o), [(20, 20, black), (1900, 1060, black), (720, 400, red), (1200, 680, yellow)])

        var pn = s; l = TileLook(); l.panX = 0.25; pn.setLook(0, l)   // move right by a quarter of the width
        expect("0.8.8 pan right: the picture moves right (black appears on the left)", render(pn), [(300, 540, black), (1400, 270, red), (1500, 270, green)])

        var bw = s; l = TileLook(); l.saturation = 0; bw.setLook(0, l)
        if let pb = render(bw) {
            let p = pixel(pb, tl.0, tl.1), g = pixel(pb, tr.0, tr.1)
            check("0.8.8 saturation 0 = black and white", abs(p.r - p.g) < 12 && abs(p.g - p.b) < 12 && abs(g.r - g.b) < 12, "red->\(p.r),\(p.g),\(p.b) green->\(g.r),\(g.g),\(g.b)")
        } else { check("0.8.8 saturation 0 = black and white", false, "no frame") }

        var dk = s; l = TileLook(); l.brightness = -0.5; dk.setLook(0, l)
        let d = at(render(dk), tr.0, tr.1)
        check("0.8.8 brightness −0.5 darkens", d.g < 190 && d.g > 30, "green channel \(d.g)")

        var gm = s; l = TileLook(); l.gamma = 2; gm.setLook(0, l)
        let mid = solid(640, 480, RGB(r: 100, g: 100, b: 100))
        let g0 = at(render(s, mid), 960, 540), g1 = at(render(gm, mid), 960, 540)
        check("0.8.8 gamma 2 lightens mid-tones", g1.g > g0.g + 20, "\(g0.g) -> \(g1.g)")

        var hu = s; l = TileLook(); l.hue = 120; hu.setLook(0, l)
        let hp = at(render(hu), tl.0, tl.1)
        check("0.8.8 hue +120° turns red towards green", hp.g > hp.r + 60, "got \(hp.r),\(hp.g),\(hp.b)")

        var wm = s; l = TileLook(); l.warmth = 1; wm.setLook(0, l)
        let grey = solid(640, 480, RGB(r: 128, g: 128, b: 128))
        let w0 = at(render(s, grey), 960, 540), w1 = at(render(wm, grey), 960, 540)
        check("0.8.8 warmth +1 makes grey warmer (red up vs blue)", (w1.r - w1.b) > (w0.r - w0.b) + 15, "\(w0.r),\(w0.g),\(w0.b) -> \(w1.r),\(w1.g),\(w1.b)")

        var op = s; l = TileLook(); l.opacity = 0.5; op.setLook(0, l)
        let opp = at(render(op), tl.0, tl.1)
        check("0.8.8 opacity 50 % blends towards black", opp.r > 80 && opp.r < 180, "red \(opp.r)")

        var hd = s; l = TileLook(); l.hidden = true; hd.setLook(0, l)
        expect("0.8.8 hidden feed = black tile", render(hd), [(960, 540, black), (20, 20, black)])

        var fh = s; l = TileLook(); l.flipH = true; fh.setLook(0, l)
        expect("0.8.8 flip horizontal swaps left and right", render(fh), [(tl.0, tl.1, green), (tr.0, tr.1, red), (bl.0, bl.1, yellow), (br.0, br.1, blue)])
        var fv = s; l = TileLook(); l.flipV = true; fv.setLook(0, l)
        expect("0.8.8 flip vertical swaps top and bottom", render(fv), [(tl.0, tl.1, blue), (tr.0, tr.1, yellow), (bl.0, bl.1, red), (br.0, br.1, green)])
        var r180 = s; l = TileLook(); l.rotation = 180; r180.setLook(0, l)
        expect("0.8.8 rotate 180°", render(r180), [(tl.0, tl.1, yellow), (tr.0, tr.1, blue), (bl.0, bl.1, green), (br.0, br.1, red)])
        // Clockwise 90°: source top-left (red) goes to top-right; source top-right (green) goes to bottom-right.
        var r90 = s; l = TileLook(); l.rotation = 90; r90.setLook(0, l)
        expect("0.8.8 rotate 90° clockwise", render(r90), [(tl.0, tl.1, blue), (tr.0, tr.1, red), (bl.0, bl.1, yellow), (br.0, br.1, green)])

        // Crop the right half away: only the left column (red / blue) remains, stretched by fill across the frame.
        var cr = s; l = TileLook(); l.cropRight = 0.45; cr.setLook(0, l)
        let cp = render(cr)
        expect("0.8.8 crop right removes the right side", cp, [(300, 270, red), (1600, 270, red), (300, 810, blue), (1600, 810, blue)])

        // Stretch: a 4:3 picture in 16:9 fill would crop; stretch keeps all of it and squashes instead.
        var st = s; l = TileLook(); l.fit = .stretch; st.setLook(0, l)
        expect("0.8.8 stretch keeps every corner", render(st, quadrants(800, 600)), [(8, 8, red), (1912, 8, green), (8, 1072, blue), (1912, 1072, yellow)])

        // Per-feed: in side by side, grading slot B leaves slot A alone.
        var two = MixScene(); two.transition = .cut; two.layout = .sideBySide; two.slots[0] = "q"; two.slots[1] = "q"
        l = TileLook(); l.saturation = 0; two.setLook(1, l)
        if let pb = render(two) {
            let a = pixel(pb, 240, 270), b = pixel(pb, 1200, 270)
            check("0.8.8 colour applies to one feed only", near(a, red) && abs(b.r - b.g) < 12 && abs(b.g - b.b) < 12, "A \(a.r),\(a.g),\(a.b) B \(b.r),\(b.g),\(b.b)")
        } else { check("0.8.8 colour applies to one feed only", false, "no frame") }

        // Saved scene keeps looks, and an old scene without looks still loads.
        var sv = s; l = TileLook(); l.zoom = 1.7; l.brightness = 0.2; l.rotation = 270; sv.setLook(0, l)
        if let data = try? JSONEncoder().encode(sv), let back = try? JSONDecoder().decode(MixScene.self, from: data) {
            check("0.8.8 looks survive save + load", back == sv && back.look(0).zoom == 1.7, "")
        } else { check("0.8.8 looks survive save + load", false, "encode/decode failed") }

        // Dragging the picture in the preview moves it; a plain drag on a PiP no longer moves the window.
        var ds = MixScene(); ds.transition = .cut; ds.layout = .sideBySide; ds.slots[0] = "q"; ds.slots[1] = "q"
        let ov = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        ov.scene = { ds }
        ov.onChange = { new, _ in ds = new }
        let m = ov.map, f = m.fitted
        let p0 = m.point(x: 0.25, y: 0.5)
        ov.pointerDown(NSPoint(x: p0.x, y: p0.y))
        ov.pointerDragged(NSPoint(x: p0.x + 48, y: p0.y + 27))
        ov.pointerUp(NSPoint(x: p0.x + 48, y: p0.y + 27))
        let wantX = 48 / f.w * 1920 / 960, wantY = 27 / f.h * 1080 / 1080
        let got = ds.look(0)
        check("0.8.8 drag the picture moves that feed only", abs(got.panX - wantX) < 0.01 && abs(got.panY - wantY) < 0.01 && ds.look(1).isDefault,
              String(format: "pan %.3f,%.3f want %.3f,%.3f", got.panX, got.panY, wantX, wantY))
        var ps = MixScene(); ps.transition = .cut; ps.layout = .pip; ps.slots[0] = "q"; ps.slots[1] = "q"
        let po = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        po.scene = { ps }
        po.onChange = { new, _ in ps = new }
        let pipBefore = ps.tiles()[1].rect
        let pc = po.map.point(x: (pipBefore.x + pipBefore.w / 2) / 1920, y: (pipBefore.y + pipBefore.h / 2) / 1080)
        po.pointerDown(NSPoint(x: pc.x, y: pc.y))
        po.pointerDragged(NSPoint(x: pc.x - 20, y: pc.y - 10))
        po.pointerUp(NSPoint(x: pc.x - 20, y: pc.y - 10))
        check("0.8.8 plain drag inside a PiP moves its picture, not the window", ps.tiles()[1].rect == pipBefore && !ps.look(1).isDefault,
              "window moved=\(ps.tiles()[1].rect != pipBefore) picture moved=\(!ps.look(1).isDefault)")
        var zs = MixScene(); zs.transition = .cut; zs.layout = .single; zs.slots[0] = "q"
        let zo = MixerEditOverlay(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        zo.scene = { zs }
        var zoomCalls: [(Int, Double)] = []
        zo.onZoom = { slot, f, _, _, _ in zoomCalls.append((slot, f)) }
        zo.zoomAt(NSPoint(x: 480, y: 270), factor: 1.25, done: true)
        check("0.8.8 zoom request targets the feed under the pointer", zoomCalls.count == 1 && zoomCalls[0].0 == 0 && zoomCalls[0].1 == 1.25, "")
    }

    enum Loop { case ok(RGB), skipped(String), failed(String) }

    static var lastAnnexB: Data?

    static func decodeLoopback(_ input: CVPixelBuffer) -> Loop {
        var enc: VTCompressionSession?
        let st = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: 1280, height: 720, codecType: kCMVideoCodecType_H264,
                                            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &enc)
        guard st == noErr, let session = enc else { return .skipped("no H.264 encoder on this machine (\(st))") }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var encoded: CMSampleBuffer?
        let props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        let est = VTCompressionSessionEncodeFrame(session, imageBuffer: input, presentationTimeStamp: .zero, duration: .invalid,
                                                  frameProperties: props, infoFlagsOut: nil) { status, _, sb in
            if status == noErr { encoded = sb }
        }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        guard est == noErr, let sb = encoded else { return .skipped("encoder produced no frame (\(est))") }
        guard let annexB = annexB(sb) else { return .failed("couldn't convert to Annex B") }
        lastAnnexB = annexB

        let out = LatestFrame()
        let pixels = PixelDecoder(out: out)
        let dec = ViewerDecoder(layer: AVSampleBufferDisplayLayer())
        dec.codec = .h264
        dec.sampleTap = { pixels.decode($0) }
        dec.decode(annexB)
        pixels.flush()
        for _ in 0..<50 where out.get() == nil { usleep(20_000) }
        guard let pb = out.get() else { return .failed("decoder produced no picture") }
        return .ok(pixel(pb, 640, 360))
    }

    /// What the phone sends: parameter sets + NAL units with 4-byte start codes.
    static func annexB(_ sb: CMSampleBuffer) -> Data? {
        guard let fd = CMSampleBufferGetFormatDescription(sb), let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
        var out = Data()
        let start: [UInt8] = [0, 0, 0, 1]
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                           parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                               parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if let p = ptr { out.append(contentsOf: start); out.append(p, count: size) }
        }
        let len = CMBlockBufferGetDataLength(bb)
        var bytes = [UInt8](repeating: 0, count: len)
        guard CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: &bytes) == noErr else { return nil }
        var i = 0
        while i + 4 <= len {
            let n = Int(bytes[i]) << 24 | Int(bytes[i + 1]) << 16 | Int(bytes[i + 2]) << 8 | Int(bytes[i + 3])
            i += 4
            guard n > 0, i + n <= len else { break }
            out.append(contentsOf: start)
            out.append(contentsOf: bytes[i..<(i + n)])
            i += n
        }
        return out
    }
}
#endif
