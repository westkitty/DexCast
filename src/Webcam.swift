import SwiftUI
import Foundation

/// v8.5: DexCast → Webcam. The Webcam Mixer (nested DexCastViewer.app, `mixer` mode) is the ONE thing between
/// the cameras and "OBS Virtual Camera": DexCast keeps a single mixer process running (headless when its window
/// is closed), so Zoom always gets exactly what the mixer shows. The old background "Zoom camera" feeder is gone;
/// "just one camera" is a mixer preset (`--preset single:NAME`), not a second process fighting for the camera.
final class WebcamMixerController: ObservableObject {
    static let shared = WebcamMixerController()

    /// "off", "mixer" (the arranged mix) or "single:<bonjour>" (one phone/tablet full screen).
    @Published private(set) var mode: String
    @Published var running = false
    @Published var windowOpen = false
    @Published var output = "Not running"
    @Published var outputReady = false
    @Published var needsSetup = false
    @Published var lastError = ""
    /// Plain words for what Zoom gets, e.g. "Picture-in-picture — SM-G996U, SM-X910".
    @Published var receiving = ""
    /// Confidence release (C04): the mixer's own verdict (state + kind), not a guess from the process launching.
    @Published var outputState = "stopped"
    @Published var outputKind = "off"
    @Published var privacyOn = false
    /// Q45: when fresh frames started going out (nil = not live). Elapsed time in the menu bar comes from this.
    @Published var liveSince: Date?
    /// C09: one lifecycle for the mixer process (duplicate starts refused, late events ignored, bounded start).
    private(set) var lifecycle = SessionLifecycle(startTimeout: 20)
    private var processGeneration = 0
    private var usedNow: [String]?
    private var process: Process?
    private var processMode: String?
    private var retryAfter = Date.distantPast
    private var timer: Timer?
    private static let modeKey = "zoomCameraMode"

    init() {
        let d = UserDefaults.standard
        if let m = d.string(forKey: Self.modeKey) {
            mode = m
        } else {
            // From 0.8.4 and older: a chosen "Zoom camera" device now means "keep the mix running for Zoom"
            // (the user asked for the mixer to sit between the cameras and Zoom).
            mode = (d.string(forKey: "zoomCameraDevice") ?? "").isEmpty ? "off" : "mixer"
            d.set(mode, forKey: Self.modeKey)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reconcile() }
        DispatchQueue.main.async { self.reconcile() }
    }

    var modeLabel: String {
        if mode == "off" { return "Off" }
        if mode == "mixer" { return "The mix" }
        return "Only " + TabletViewers.label(String(mode.dropFirst("single:".count)))
    }

    /// v8.3: Android devices the mixer has been given (the helper keeps them in its own preferences).
    static func mixerUses(_ bonjour: String) -> Bool {
        let list = UserDefaults(suiteName: "local.andrew.dexcast.viewer")?.stringArray(forKey: "mixerAndroidCameras") ?? []
        return list.contains { TabletViewers.model($0) == TabletViewers.model(bonjour) }
    }

    /// True while the running mixer is showing this phone/tablet (its View window must not auto-open and take it).
    func uses(_ bonjour: String) -> Bool {
        guard running else { return false }
        guard let used = usedNow else { return Self.mixerUses(bonjour) }
        return used.contains { $0.hasPrefix("android:") && TabletViewers.model(String($0.dropFirst(8))) == TabletViewers.model(bonjour) }
    }

    func setMode(_ m: String) {
        guard m != mode else { return }
        mode = m
        UserDefaults.standard.set(m, forKey: Self.modeKey)
        retryAfter = .distantPast
        reconcile()
    }

    /// "Open Webcam Mixer": the same process shows its window (no second writer, no gap in Zoom's picture).
    func openWindow() {
        if mode != "mixer" {
            mode = "mixer"
            UserDefaults.standard.set(mode, forKey: Self.modeKey)
        }
        if let p = process, p.isRunning {
            processMode = "mixer"            // the helper drops a one-camera preset when its window opens
            kill(p.processIdentifier, SIGUSR1)
        } else {
            launch(window: true)
        }
    }

    /// "Stop camera": Zoom gets nothing from DexCast until it's switched on again.
    func stopAll() { setMode("off") }

    /// Q45 / C14: Privacy from the menu bar. Talks to the running mixer only; never starts one. The state shown
    /// changes when the mixer reports it (mixer-truth), not when the request is sent.
    func setPrivacy(_ on: Bool, done: ((Bool) -> Void)? = nil) {
        guard running, let app = TabletMirrorController.shared.viewerAppPath else { done?(false); return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
        p.arguments = ["mixer", "--control", "privacy", on ? "on" : "off"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { proc in
            let ok = proc.terminationStatus == 0
            DispatchQueue.main.async { done?(ok) }
        }
        do { try p.run() } catch { done?(false) }
    }

    func reconcile() {
        if lifecycle.checkTimeout(now: Date().timeIntervalSince1970) {
            lastError = "The mixer didn't report a picture within 20 seconds. It will try again."
            process?.terminate()
        }
        if mode == "off" {
            process?.terminate()
            if process == nil { output = "Off: DexCast isn't sending a camera"; receiving = "" }
            return
        }
        if let p = process {
            if processMode != mode { p.terminate() }     // relaunched with the new preset when it exits
            return
        }
        guard Date() >= retryAfter else { return }
        launch(window: false)
    }

    private func launch(window: Bool) {
        guard process == nil, let generation = lifecycle.requestStart(now: Date().timeIntervalSince1970) else { return }
        processGeneration = generation
        guard let app = TabletMirrorController.shared.viewerAppPath else {
            lastError = "The mixer isn't in this copy of DexCast. Install the CI-built DexCast.app."
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
        var args = ["mixer"]
        if !window {
            args.append("--headless")
            if mode.hasPrefix("single:") { args += ["--preset", mode] }
        }
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["DEXCAST_VIEWER"] = "1"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        // Keep the mixer's Status.log messages (written to stderr) in ~/Library/Logs/dexcast.log.
        let err = Pipe()
        let errLog = ChildStderrLog(label: "mixer")
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(text) }
        }
        // Drain stderr continuously so a chatty mixer can never block on a full pipe.
        err.fileHandleForReading.readabilityHandler = { h in
            errLog.receive(h.availableData, from: h)
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                guard let self = self, self.process === proc else { return }
                if let stop = self.lifecycle.requestStop() { self.lifecycle.confirmStopped(generation: stop) }
                self.outputState = "stopped"; self.outputKind = "off"
                self.liveSince = nil
                self.process = nil
                self.processMode = nil
                self.running = false
                self.windowOpen = false
                self.outputReady = false
                self.usedNow = nil
                self.output = "Not running"
                // Keep Zoom's camera alive: come back unless the user switched it off.
                self.retryAfter = Date().addingTimeInterval(proc.terminationStatus == 0 || proc.terminationReason == .uncaughtSignal ? 1 : 5)
                self.reconcile()
            }
        }
        do {
            try p.run()
            process = p
            processMode = window ? "mixer" : mode
            running = true
            windowOpen = window
            lastError = ""
            output = "Starting…"
        } catch {
            lifecycle.fail(generation: generation, error.localizedDescription)
            lastError = "Couldn't open the mixer: \(error.localizedDescription)"
            retryAfter = Date().addingTimeInterval(10)
        }
    }

    private func consume(_ text: String) {
        for line in text.split(separator: "\n") where line.hasPrefix("DEXSTATUS ") {
            guard let d = line.dropFirst(10).data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
            switch o["event"] as? String {
            case "mixer-output":
                let ok = o["connected"] as? Bool ?? false
                needsSetup = !ok && (o["error"] as? String) == "no-virtual-camera"
                // Connected is not live: "Ready" waits for the mixer-truth event (fresh frames actually going out).
                outputReady = false
                output = ok ? "Connected to “\(o["device"] as? String ?? "")”. Checking for fresh frames…"
                            : (needsSetup ? "No virtual camera yet (one-time setup below)"
                               : (o["error"] as? String ?? "error").replacingOccurrences(of: "busy: ", with: ""))
            case "mixer-truth":
                let state = o["state"] as? String ?? "stopped"
                outputState = state
                outputKind = o["kind"] as? String ?? "off"
                privacyOn = o["privacy"] as? Bool ?? false
                outputReady = state == OutputState.sendingFresh.rawValue
                if outputReady { if liveSince == nil { liveSince = Date() } } else { liveSince = nil }
                needsSetup = state == OutputState.noVirtualCamera.rawValue
                if let text = o["text"] as? String { output = text }
                lifecycle.confirmRunning(generation: processGeneration)
            case "mixer-receiving":
                receiving = o["text"] as? String ?? ""
                usedNow = (o["activeSources"] ?? o["sources"]) as? [String]
            case "mixer-window":
                windowOpen = o["open"] as? Bool ?? false
            default: break
            }
        }
    }
}

struct WebcamPanel: View {
    @ObservedObject var mixer = WebcamMixerController.shared
    @ObservedObject var devices = TabletViewers.shared

    private var modeBinding: Binding<String> {
        Binding(get: { mixer.mode }, set: { mixer.setMode($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(systemName: "web.camera")
                    .font(.system(size: 40))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Webcam Mixer")
                        .font(.system(size: 22, weight: .black))
                    Text("Choose what appears as your camera in video calls.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            CaptureSetupPanel(showScreen: false, showCamera: true, openMixer: { mixer.openWindow() })
            Text("What Zoom gets").font(.system(size: 15, weight: .bold))
            Picker("Camera for Zoom", selection: modeBinding) {
                Text("Off").tag("off")
                Text("The mix").tag("mixer")
                ForEach(devices.keys, id: \.self) { Text("Only " + TabletViewers.label($0)).tag("single:" + $0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 560)
            HStack(spacing: 12) {
                StatusCard(title: "Zoom receives", value: mixer.mode == "off" ? "Nothing from DexCast" : (mixer.receiving.isEmpty ? "Starting…" : mixer.receiving),
                           icon: "video.badge.checkmark",
                           status: mixer.mode == "off" ? "idle" : (mixer.outputReady && !mixer.receiving.isEmpty ? "ok" : "warn"))
                StatusCard(title: "Output camera", value: mixer.output, icon: "video.fill",
                           status: mixer.outputReady ? "ok" : (mixer.running ? "warn" : "idle"))
            }
            HStack(spacing: 12) {
                Button(action: { mixer.openWindow() }) {
                    Label(mixer.windowOpen ? "Mixer window is open" : "Open Webcam Mixer", systemImage: "slider.horizontal.3")
                        .font(.system(size: 14, weight: .bold))
                        .padding(.vertical, 10).padding(.horizontal, 16)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.cyan.opacity(0.7)))
                }
                .buttonStyle(.plain)
                if mixer.mode != "off" {
                    Button(action: { mixer.stopAll() }) {
                        Label("Stop camera", systemImage: "stop.fill")
                            .font(.system(size: 14, weight: .bold))
                            .padding(.vertical, 10).padding(.horizontal, 16)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.7)))
                    }
                    .buttonStyle(.plain)
                }
            }
            if !mixer.lastError.isEmpty {
                Text(mixer.lastError).font(.system(size: 12)).foregroundColor(.orange)
            }
            if mixer.needsSetup {
                Text("One-time setup for the output camera (free): install OBS Studio, open it, click “Start Virtual Camera”, allow it in System Settings → General → Login Items & Extensions → Camera Extensions, then stop it and quit OBS. DexCast feeds that camera directly; OBS doesn't need to run. In your call, pick “OBS Virtual Camera”.")
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
            }
            DisclosureGroup("Mixer tips") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Close the mixer window to keep the mix on air. Use Stop camera to turn off the output.")
                    Text("Choose an individual camera to send it full screen. Open the mixer to return to the mix.")
                    Text("Drag in the mixer to frame a shot. Press ⌘K for the selected tile’s options or ⌘1 through ⌘0 to change the layout.")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            }
            .frame(maxWidth: 520, alignment: .leading)
        }
        .padding(20)
    }
}
