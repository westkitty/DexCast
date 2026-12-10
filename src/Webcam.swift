import SwiftUI
import Foundation

/// v8: DexCast → Webcam. Launches the Webcam Mixer (nested DexCastViewer.app, `mixer` mode) and shows
/// whether its output camera is ready for Zoom / Brave Talk / Jitsi.
final class WebcamMixerController: ObservableObject {
    static let shared = WebcamMixerController()

    @Published var running = false
    @Published var output = "Not running"
    @Published var outputReady = false
    @Published var needsSetup = false
    @Published var lastError = ""
    private var process: Process?

    func toggle() { running ? stop() : start() }

    /// v8.3: Android devices the mixer has been given (the helper keeps them in its own preferences).
    static func mixerUses(_ bonjour: String) -> Bool {
        let list = UserDefaults(suiteName: "local.andrew.dexcast.viewer")?.stringArray(forKey: "mixerAndroidCameras") ?? []
        return list.contains { TabletViewers.model($0) == TabletViewers.model(bonjour) }
    }

    func start() {
        guard process == nil else { return }
        guard let app = TabletMirrorController.shared.viewerAppPath else {
            lastError = "The mixer isn't in this copy of DexCast. Install the CI-built DexCast.app."
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
        p.arguments = ["mixer"]
        var env = ProcessInfo.processInfo.environment
        env["DEXCAST_VIEWER"] = "1"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(text) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                out.fileHandleForReading.readabilityHandler = nil
                self?.process = nil
                self?.running = false
                self?.output = "Not running"
                self?.outputReady = false
            }
        }
        do {
            try p.run()
            process = p
            running = true
            lastError = ""
            output = "Starting…"
        } catch {
            lastError = "Couldn't open the mixer: \(error.localizedDescription)"
        }
    }

    func stop() {
        process?.terminate()
    }

    private func consume(_ text: String) {
        for line in text.split(separator: "\n") where line.hasPrefix("DEXSTATUS ") {
            guard let d = line.dropFirst(10).data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  o["event"] as? String == "mixer-output" else { continue }
            let ok = o["connected"] as? Bool ?? false
            outputReady = ok
            needsSetup = !ok && (o["error"] as? String) == "no-virtual-camera"
            output = ok ? "Ready: choose “\(o["device"] as? String ?? "")” as the camera in your call"
                        : (needsSetup ? "No virtual camera yet (one-time setup below)"
                           : (o["error"] as? String ?? "error").replacingOccurrences(of: "busy: ", with: ""))
        }
    }
}

/// v8.3.2: keeps one phone/tablet camera in "OBS Virtual Camera" with NO window open (a headless
/// `DexCastViewer webcam` process). It steps aside while the Webcam Mixer or a View window is open
/// (those feed the camera themselves) and comes back when they close.
final class ZoomCameraFeeder: ObservableObject {
    static let shared = ZoomCameraFeeder()

    /// Bonjour name of the chosen device ("DexCast SM-G996U"), or "" = off.
    @Published var device: String = UserDefaults.standard.string(forKey: "zoomCameraDevice") ?? "" {
        didSet { UserDefaults.standard.set(device, forKey: "zoomCameraDevice"); retryAfter = .distantPast; reconcile() }
    }
    @Published private(set) var status = "Off"
    @Published private(set) var feeding = false
    private var process: Process?
    private var retryAfter = Date.distantPast
    private var timer: Timer?

    init() {
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reconcile() }
        DispatchQueue.main.async { self.reconcile() }
    }

    /// True while the background feeder is using this phone/tablet.
    func owns(_ key: String) -> Bool {
        process != nil && !device.isEmpty && TabletViewers.model(device) == TabletViewers.model(key)
    }

    /// Why the background feeder must not run right now (nil = it may). The mixer always wins: it is the
    /// deliberate "combine cameras" mode.
    private var blocker: String? {
        if WebcamMixerController.shared.running { return "the Webcam Mixer is open (it feeds the camera)" }
        // A phone/tablet streams to one viewer at a time: if ITS View window is open, that window has it.
        // (A View window of the other device, e.g. the tablet's screen, doesn't stop the Zoom camera.)
        if TabletViewers.shared.viewingModels.contains(TabletViewers.model(device)) {
            return TabletViewers.label(device) + " is open in its View window (that window feeds the camera)"
        }
        return nil
    }

    func reconcile() {
        if device.isEmpty {
            if process != nil { process?.terminate() } else { status = "Off"; feeding = false }
            return
        }
        if let b = blocker {
            if process != nil { process?.terminate() }
            status = "Paused: " + b; feeding = false
            return
        }
        guard process == nil, Date() >= retryAfter else { return }
        launch()
    }

    private func launch() {
        guard let app = TabletMirrorController.shared.viewerAppPath else { status = "This copy of DexCast has no viewer helper"; return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
        p.arguments = ["webcam", "--bonjour", device]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let text = String(decoding: d, as: UTF8.self)
            DispatchQueue.main.async { self?.consume(text) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                out.fileHandleForReading.readabilityHandler = nil
                guard let self = self, self.process === proc else { return }
                self.process = nil
                self.feeding = false
                switch proc.terminationStatus {
                case 3: self.status = "Pair \(TabletViewers.label(self.device)) first: open it once in Tablet → Mac → View and type its code"
                        self.retryAfter = Date().addingTimeInterval(30)
                case 4: self.status = "\(TabletViewers.label(self.device)) is showing somewhere else; trying again in 30 s"
                        self.retryAfter = Date().addingTimeInterval(30)
                default: self.retryAfter = Date().addingTimeInterval(3)
                }
            }
        }
        do {
            try p.run()
            process = p
            status = "Starting \(TabletViewers.label(device))…"
        } catch {
            status = "Couldn't start: \(error.localizedDescription)"
            retryAfter = Date().addingTimeInterval(10)
        }
    }

    private func consume(_ text: String) {
        for line in text.split(separator: "\n") where line.hasPrefix("DEXSTATUS ") {
            guard let d = line.dropFirst(10).data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  o["event"] as? String == "feed" else { continue }
            let label = TabletViewers.label(device)
            if let st = o["state"] as? String {
                switch st {
                case "feeding": feeding = true; status = "On: \(label) is “\(o["detail"] as? String ?? "OBS Virtual Camera")” in Zoom"
                case "waiting":
                    feeding = false
                    let why = (o["detail"] as? String ?? "").replacingOccurrences(of: "busy: ", with: "")
                    status = why == "no-virtual-camera" ? "No virtual camera yet (one-time setup below)" : "Waiting: " + why
                default: break
                }
            } else if let pic = o["picture"] as? Bool, feeding {
                status = pic ? "On: \(label) is “OBS Virtual Camera” in Zoom"
                             : "On, but no picture from \(label) yet: on it, open DexCast → Camera → Start"
            }
        }
    }
}

struct WebcamPanel: View {
    @ObservedObject var mixer = WebcamMixerController.shared
    @ObservedObject var feeder = ZoomCameraFeeder.shared
    @ObservedObject var devices = TabletViewers.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(systemName: "web.camera")
                    .font(.system(size: 40))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Webcam Mixer")
                        .font(.system(size: 22, weight: .black))
                    Text("Mix your phone and tablet cameras, this Mac's camera and the Mac screen into one camera for Zoom, Brave Talk and Jitsi. Ten layouts (single, side by side, stacked, picture-in-picture, 2×2, 3×3, big + strip, main + sidebar, spotlight, diagonal), with cut or fade.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            HStack(spacing: 12) {
                StatusCard(title: "Output camera", value: mixer.output, icon: "video.fill",
                           status: mixer.outputReady ? "ok" : (mixer.running ? "warn" : "idle"))
            }
            Button(action: { mixer.toggle() }) {
                Label(mixer.running ? "Close Webcam Mixer" : "Open Webcam Mixer",
                      systemImage: mixer.running ? "stop.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .padding(.vertical, 10).padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: 10).fill(mixer.running ? Color.red.opacity(0.7) : Color.cyan.opacity(0.7)))
            }
            .buttonStyle(.plain)
            if !mixer.lastError.isEmpty {
                Text(mixer.lastError).font(.system(size: 12)).foregroundColor(.orange)
            }
            Divider()
            Text("Zoom camera (no window needed)").font(.system(size: 15, weight: .bold))
            Picker("Camera for Zoom", selection: $feeder.device) {
                Text("Off").tag("")
                ForEach(devices.keys, id: \.self) { Text(TabletViewers.label($0)).tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 460)
            StatusCard(title: "OBS Virtual Camera", value: feeder.status, icon: "video.badge.checkmark",
                       status: feeder.feeding ? "ok" : (feeder.device.isEmpty ? "idle" : "warn"))
            Text("Pick the phone or tablet here and leave DexCast running: it stays “OBS Virtual Camera” in Zoom, Brave Talk and Jitsi with no window open. While the Webcam Mixer or a View window is open, that window feeds the camera instead. Only one DexCast window feeds the camera at a time.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .font(.system(size: 12))
                .foregroundColor(.secondary)
            if mixer.needsSetup || !mixer.outputReady {
                Text("One-time setup for the output camera (free): install OBS Studio, open it, click “Start Virtual Camera”, allow it in System Settings → General → Login Items & Extensions → Camera Extensions, then stop it and quit OBS. DexCast feeds that camera directly; OBS doesn't need to run. In your call, pick “OBS Virtual Camera”.")
                    .font(.system(size: 12))
                    .foregroundColor(.orange)
            }
        }
        .padding(20)
    }
}
