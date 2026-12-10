#if os(macOS)
import Foundation
import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import Network
import QuartzCore
import VideoToolbox
import DexMirrorProtocol

// v8 Webcam Mixer window: `DexCastViewer mixer` (launched from DexCast → Webcam).
// Inputs: paired Android cameras, Mac cameras, the Mac screen. Output: one virtual camera.

enum MixerMain {
    static var delegate: MixerAppDelegate?

    static let usage = """
    dexcast-tablet-host mixer — DexCast Webcam Mixer.
      (no options)   open the mixer window
      --selftest     headless check: layouts, fade, decode loopback, output discovery (prints DEXSTATUS, exit 0 = pass)
    """

    static func run(_ args: [String]) {
        setvbuf(stdout, nil, _IOLBF, 0)
        if args.contains("-h") || args.contains("--help") { print(usage); exit(0) }
        if args.contains("--selftest") { exit(MixerSelfTest.run() ? 0 : 1) }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let d = MixerAppDelegate()
        delegate = d
        app.delegate = d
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
    private var frameNo = 0
    var onPreview: ((CVPixelBuffer) -> Void)?
    var onOutput: ((String?, String) -> Void)?                      // device name or nil, error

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

    func drop(_ id: String) {
        sources[id]?.stop()
        sources[id] = nil
        sync()
    }

    func setScene(_ s: MixScene) {
        q.async { self.engine.setScene(s, now: CACurrentMediaTime()) }
    }

    private func sync() {
        let snap = sources.mapValues { ($0.frame, $0.fills) }
        q.async { self.snapshot = snap }
    }

    private func tick() {
        let img = engine.compose(now: CACurrentMediaTime()) { id in
            guard let e = snapshot[id], let pb = e.0.get() else { return nil }
            return (pb, e.1)
        }
        guard let pb = engine.render(img) else { return }
        if !sink.isConnected && Date().timeIntervalSince(lastSinkTry) > 3 {
            lastSinkTry = Date()
            let ok = sink.connect()
            let name = sink.deviceName, err = sink.lastError
            Status.emit(["event": "mixer-output", "connected": ok, "device": name ?? "", "error": err])
            DispatchQueue.main.async { self.onOutput?(name, err) }
        }
        sink.send(pb)
        frameNo += 1
        if frameNo % 2 == 0 { DispatchQueue.main.async { self.onPreview?(pb) } }   // 15 fps preview is plenty
    }
}

/// What can go in a slot (started only while a slot uses it).
struct MixerChoice {
    let id: String
    let label: String
    let make: () -> MixerSource
}

final class MixerAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private let mixer = MixerController()
    private var scene = MixScene()
    private let preview = NSView()
    private let layoutPicker = NSPopUpButton(frame: .zero, pullsDown: false)     // v8.4: ten layouts
    private let cornerPicker = NSSegmentedControl(labels: PipCorner.allCases.map { $0.label }, trackingMode: .selectOne, target: nil, action: nil)
    private var framingPopups: [NSPopUpButton] = []
    private let transitionPicker = NSSegmentedControl(labels: ["Cut", "Fade"], trackingMode: .selectOne, target: nil, action: nil)
    private static let slotNames = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
    private let programPicker = NSSegmentedControl(labels: MixerAppDelegate.slotNames, trackingMode: .selectOne, target: nil, action: nil)
    private var slotPopups: [NSPopUpButton] = []
    private let outputLabel = NSTextField(wrappingLabelWithString: "Looking for the virtual camera…")
    private let sourcesLabel = NSTextField(wrappingLabelWithString: "")
    private var choices: [MixerChoice] = []
    private var androids: [String: AndroidCameraSource] = [:]
    private var discovered: Set<String> = []
    private var browser: NWBrowser?
    private var statusTimer: Timer?

    private static let sceneKey = "mixerScene"
    private static let androidKey = "mixerAndroidCameras"

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let d = UserDefaults.standard.data(forKey: Self.sceneKey), let s = try? JSONDecoder().decode(MixScene.self, from: d) { scene = s }
        buildWindow()
        browseAndroid()
        rebuildChoices()
        if scene.usedSources.isEmpty { defaultScene() }
        // v8.4: every phone/tablet added to the mixer gets a slot (0.8.3.2 and older dropped the first one
        // when a second was added); two or more cameras on Single switch to Side by side.
        if !UserDefaults.standard.bool(forKey: "mixerSlotsFixed084") {
            for ch in choices where ch.id.hasPrefix("android:") { scene.add(ch.id) }
            UserDefaults.standard.set(true, forKey: "mixerSlotsFixed084")
        }
        applyScene(save: false)
        mixer.onPreview = { [weak self] pb in
            guard let self = self, let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
            self.preview.layer?.contents = surface
        }
        mixer.onOutput = { [weak self] name, err in self?.showOutput(name, err) }
        mixer.start()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.refreshSources() }
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { mixer.stop(); browser?.cancel() }

    // MARK: window

    private func buildWindow() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "DexCast Webcam Mixer"
        window.delegate = self
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)

        preview.wantsLayer = true
        preview.layer?.backgroundColor = NSColor.black.cgColor
        preview.layer?.contentsGravity = .resizeAspect
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.widthAnchor.constraint(equalToConstant: 960).isActive = true
        preview.heightAnchor.constraint(equalToConstant: 540).isActive = true
        root.addArrangedSubview(preview)

        layoutPicker.addItems(withTitles: MixLayout.allCases.map { $0.label })
        layoutPicker.target = self; layoutPicker.action = #selector(layoutChanged)
        cornerPicker.target = self; cornerPicker.action = #selector(cornerChanged)
        transitionPicker.target = self; transitionPicker.action = #selector(transitionChanged)
        programPicker.target = self; programPicker.action = #selector(programChanged)
        root.addArrangedSubview(row([label("Layout"), layoutPicker, label("Corner (PiP)"), cornerPicker, label("Switch"), transitionPicker]))
        root.addArrangedSubview(row([label("Main / on air"), programPicker]))

        // Nine slots (A–I) in three rows; each has Auto / Fill / Fit framing (Fit = whole picture, bars if needed).
        for rowStart in stride(from: 0, to: MixScene.slotCount, by: 3) {
            var slotViews: [NSView] = []
            for i in rowStart..<(rowStart + 3) {
                let p = NSPopUpButton(frame: .zero, pullsDown: false)
                p.tag = i
                p.target = self; p.action = #selector(slotChanged(_:))
                p.widthAnchor.constraint(equalToConstant: 190).isActive = true
                slotPopups.append(p)
                let f = NSPopUpButton(frame: .zero, pullsDown: false)
                f.addItems(withTitles: ["Auto", "Fill", "Fit"])
                f.tag = i
                f.target = self; f.action = #selector(framingChanged(_:))
                framingPopups.append(f)
                slotViews += [label(Self.slotNames[i]), p, f]
            }
            root.addArrangedSubview(row(slotViews))
        }

        let add = NSButton(title: "Add Android camera…", target: self, action: #selector(addAndroid(_:)))
        let flip = NSButton(title: "Flip Android camera (front/back)", target: self, action: #selector(flipAndroid(_:)))
        let refresh = NSButton(title: "Refresh cameras", target: self, action: #selector(refreshChoices))
        root.addArrangedSubview(row([add, flip, refresh]))

        outputLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        outputLabel.preferredMaxLayoutWidth = 960
        sourcesLabel.font = .systemFont(ofSize: 12)
        sourcesLabel.textColor = .secondaryLabelColor
        sourcesLabel.preferredMaxLayoutWidth = 960
        root.addArrangedSubview(outputLabel)
        root.addArrangedSubview(sourcesLabel)

        window.contentView = root
        window.center()
        window.makeKeyAndOrderFront(nil)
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

    private func rebuildChoices() {
        var c: [MixerChoice] = []
        for name in savedAndroid() {
            let src = androids[name] ?? makeAndroid(name)
            c.append(MixerChoice(id: src.id, label: "Android: \(src.name)", make: { src }))
        }
        for d in MacCameraSource.devices() {
            c.append(MixerChoice(id: "mac-cam:" + d.uniqueID, label: "Mac: \(d.localizedName)", make: { MacCameraSource(device: d) }))
        }
        c.append(MixerChoice(id: "screen", label: "Mac screen", make: { ScreenSource() }))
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

    private func syncControls() {
        layoutPicker.selectItem(at: MixLayout.allCases.firstIndex(of: scene.layout) ?? 0)
        cornerPicker.selectedSegment = PipCorner.allCases.firstIndex(of: scene.corner) ?? 3
        cornerPicker.isEnabled = scene.layout == .pip
        for (i, f) in framingPopups.enumerated() { f.selectItem(at: MixFraming.allCases.firstIndex(of: scene.framing[i] ?? .auto) ?? 0) }
        transitionPicker.selectedSegment = scene.transition == .cut ? 0 : 1
        programPicker.selectedSegment = scene.program
        programPicker.isEnabled = scene.layout.hasMain
        for (i, p) in slotPopups.enumerated() {
            let want = i < scene.slots.count ? scene.slots[i] : nil
            let idx = p.itemArray.firstIndex { ($0.representedObject as? String) == want } ?? 0
            p.selectItem(at: idx)
        }
    }

    /// Starts the inputs the visible slots need, stops the rest (camera lights go off when unused).
    private func applyScene(save: Bool = true) {
        guard UIGuard.check("applyScene") else { return }
        let needed = Set(scene.visible().compactMap { $0 })
        for id in needed where mixer.sources[id] == nil {
            if let ch = choices.first(where: { $0.id == id }) { mixer.ensure(ch.make()) }
        }
        for id in mixer.sources.keys where !needed.contains(id) { mixer.drop(id) }
        mixer.setScene(scene)
        syncControls()
        if save, let d = try? JSONEncoder().encode(scene) { UserDefaults.standard.set(d, forKey: Self.sceneKey) }
        Status.emit(["event": "mixer-scene", "layout": scene.layout.rawValue, "program": scene.program])
    }

    @objc private func layoutChanged() {
        scene.layout = MixLayout.allCases[max(0, layoutPicker.indexOfSelectedItem)]
        applyScene()
    }

    @objc private func cornerChanged() {
        scene.corner = PipCorner.allCases[max(0, cornerPicker.selectedSegment)]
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
        a.accessoryView = field
        a.addButton(withTitle: "Pair")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return false }
        let code = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard code.count == 6, code.allSatisfy(\.isNumber) else { return false }
        src.pairCode = code
        if mixer.sources[src.id] != nil { src.start() }
        return true
    }

    @objc private func flipAndroid(_ sender: NSButton) {
        let live = mixer.sources.values.compactMap { $0 as? AndroidCameraSource }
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
        guard let id = item.representedObject as? String else { return }
        (mixer.sources[id] as? AndroidCameraSource)?.camera("flip")
    }

    // MARK: status

    private func showOutput(_ name: String?, _ err: String) {
        guard UIGuard.check("showOutput") else { return }
        if let n = name {
            outputLabel.stringValue = "✅ Output camera: “\(n)”. In Zoom, Brave Talk or Jitsi choose “\(n)” as the camera."
            outputLabel.textColor = .systemGreen
        } else if err == "no-virtual-camera" {
            outputLabel.stringValue = """
            ⚠️ No virtual camera on this Mac yet, so only this preview shows the mix. One-time setup (free): \
            install OBS Studio, open it, click “Start Virtual Camera”, allow it in System Settings → General → \
            Login Items & Extensions → Camera Extensions, then stop it and quit OBS. DexCast finds it by itself (OBS doesn't need to run).
            """
            outputLabel.textColor = .systemOrange
        } else {
            outputLabel.stringValue = "⚠️ Output: \(err)"
            outputLabel.textColor = .systemOrange
        }
    }

    private func refreshSources() {
        let lines = mixer.sources.values.sorted { $0.name < $1.name }.map { "• \($0.name): \($0.status)" }
        sourcesLabel.stringValue = lines.isEmpty ? "Pick a camera for slot A." : lines.joined(separator: "\n")
    }
}

// MARK: - headless self-test (CI)

/// Synthetic frames through the real mixer: every layout, cut and fade, the Android decode path
/// (Annex B → ViewerDecoder → VideoToolbox → pixels) and output discovery. No camera or window needed.
enum MixerSelfTest {
    struct RGB { let r: Int, g: Int, b: Int }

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

        switch viewTabletWebcam(solid(1280, 720, red)) {
        case .skipped(let why): check("View Tablet camera -> virtual camera", true, "SKIPPED/partial: \(why)")
        case .ok(let n): check("View Tablet camera -> virtual camera", true, "\(n.r) frames reached the camera")
        case .failed(let why): check("View Tablet camera -> virtual camera", false, why)
        }

        // v8.3.1: the pairing-code request starts on a network/session queue; the UI callback must arrive on MAIN
        // (it shows an NSAlert) and must not block that queue.
        let (codeOnMain, codeBlocked, codeMs) = codeRequestFromBackgroundQueue()
        check("pairing-code request is delivered on the main thread", codeOnMain == true,
              codeOnMain == nil ? "callback never arrived" : "main=\(codeOnMain!)")
        check("pairing-code request doesn't block the network queue", !codeBlocked, String(format: "%.0f ms", codeMs))
        check("no UI call ran off the main thread", UIGuard.violations.isEmpty, UIGuard.violations.joined(separator: ", "))

        // Output discovery must never crash; on CI there is no camera extension.
        let names = VirtualCameraSink.deviceNames()
        let sink = VirtualCameraSink()
        sink.owner = "the DexCast self-test"
        let ok = sink.connect()
        check("virtual camera discovery runs", true, ok ? "connected to \(sink.deviceName ?? "?")" :
              "no virtual camera here (\(sink.lastError)); devices: \(names.joined(separator: ", "))")
        if ok {
            // Real Mac with the camera extension: feed 2 s of 30 fps frames and check it takes them.
            let pb = solid(1920, 1080, blue)
            for _ in 0..<60 { sink.send(pb); Thread.sleep(forTimeInterval: 1.0 / 30) }
            Thread.sleep(forTimeInterval: 0.3)
            check("virtual camera takes frames", sink.framesSent >= 50 && sink.queued < 8,
                  "\(sink.framesSent) sent, \(sink.queued) still queued")
            // v8.3.2: read back what apps (Zoom) receive: it must be OUR picture, not the OBS placeholder.
            let rb = sink.readBack(seconds: 2) { sink.send(pb) }
            let ours = rb.centers.filter { near(RGB(r: Int($0.2), g: Int($0.1), b: Int($0.0)), blue) }.count
            layoutReadBack(sink: sink, check: check)
            check("Zoom's view of the camera shows DexCast's picture", rb.frames >= 20 && ours * 10 >= rb.centers.count * 9 && !rb.centers.isEmpty,
                  rb.error.isEmpty ? "\(rb.frames) frames out, \(ours)/\(rb.centers.count) ours" : rb.error)
            sink.disconnect()
        }

        Status.emit(["event": "mixer-selftest", "pass": allOK, "checks": checks.count, "msPerFrame": ms,
                     "failed": checks.filter { ($0["ok"] as? Bool) == false }.map { $0["name"] as? String ?? "" }])
        return allOK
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

    /// v8.4, real Mac only: every layout with two synthetic cameras, rendered, sent to the virtual camera and
    /// read back from its app-facing stream (what Zoom gets). Both tiles must be there in every layout.
    static func layoutReadBack(sink: VirtualCameraSink, check: (String, Bool, String) -> Void) {
        let red = RGB(r: 255, g: 0, b: 0), green = RGB(r: 0, g: 255, b: 0)
        let a = solid(1280, 720, red), b = solid(1080, 1920, green)     // a landscape tablet + a portrait phone
        let e = MixerEngine()
        for l in MixLayout.allCases {
            var s = MixScene(); s.transition = .cut; s.layout = l; s.slots[0] = "a"; s.slots[1] = "b"
            e.setScene(s, now: 0)
            let rb = sink.readBack(seconds: 0.8) {
                if let pb = e.render(e.compose(now: CACurrentMediaTime()) { id in id == "a" ? (a, true) : id == "b" ? (b, true) : nil }) { sink.send(pb) }
            }
            guard let last = rb.last else { check("Zoom read-back \(l.label)", false, rb.error.isEmpty ? "no frame came out" : rb.error); continue }
            let tiles = s.tiles()
            let want = l == .single ? [red] : [red, green]
            var detail: [String] = []
            var ok = true
            for i in want.indices {
                guard let p = MixGeometry.probe(tiles, i) else { ok = false; continue }
                let got = pixel(last, p.x, p.y)
                if !near(got, want[i]) { ok = false }
                detail.append("\(i == 0 ? "A" : "B")@\(p.x),\(p.y)=\(got.r),\(got.g),\(got.b)")
            }
            check("Zoom read-back \(l.label): both cameras", ok, detail.joined(separator: " "))
        }
    }

    enum Loop { case ok(RGB), skipped(String), failed(String) }

    /// v8.2: View Tablet of a camera -> WebcamOut -> virtual camera. On CI (no virtual camera) it checks
    /// the picture reaches WebcamOut; on a Mac with the camera extension, that frames reach the camera.
    static func viewTabletWebcam(_ input: CVPixelBuffer) -> Loop {
        guard case .ok = decodeLoopback(input) else { return .skipped("no H.264 encoder here") }
        guard let annexB = lastAnnexB else { return .failed("no encoded frame") }
        let w = WebcamOut()
        let dec = ViewerDecoder(layer: AVSampleBufferDisplayLayer())
        dec.codec = .h264
        var layerStillFed = false
        dec.copyTap = { sb in w.feed(sb); layerStillFed = true }
        w.start()
        for _ in 0..<45 { dec.decode(annexB); usleep(33_000) }   // ~1.5 s at 30 fps
        let pic = w.hasPicture, sent = w.framesSent, cam = w.cameraName
        w.stop()
        guard layerStillFed, pic else { return .failed("camera picture didn't reach the webcam output") }
        if let cam = cam { return sent >= 20 ? .ok(RGB(r: sent, g: 0, b: 0)) : .failed("\(cam) took only \(sent) frames") }
        return .skipped("picture reached the webcam output; no virtual camera on this machine")
    }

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
