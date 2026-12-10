import SwiftUI
import AppKit
import Network
import ApplicationServices
import CoreGraphics

/// Runs the low-latency tablet mirror host (dexcast-tablet-host) as a child process
/// and shows its status. Separate from the Fire Stick / Sunshine path, which is unchanged.
final class TabletMirrorController: ObservableObject {
    static let shared = TabletMirrorController()

    @Published var running = false
    @Published var pairCode = "—"
    @Published var statusLine = "Stopped"
    @Published var clientName = ""
    @Published var mode = ""
    @Published var streamLines: [String] = []
    @Published var lastError = ""
    @Published var codec = "hevc"
    /// v4: "Extend" makes the tablet a second Mac display (virtual display; experimental). Off = mirror.
    @Published var extend = UserDefaults.standard.bool(forKey: "tabletExtend") {
        didSet { UserDefaults.standard.set(extend, forKey: "tabletExtend") }
    }
    @Published var sendAudio = UserDefaults.standard.object(forKey: "tabletSendAudio") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sendAudio, forKey: "tabletSendAudio") }
    }

    // ---- v5
    /// Start "Cast to Tablet" when DexCast opens, so the tablet can wake-and-connect any time.
    @Published var autoStart = UserDefaults.standard.object(forKey: "tabletAutoStart") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoStart, forKey: "tabletAutoStart") }
    }
    /// nil = whole display; otherwise the CGWindowID being cast.
    @Published var castWindowID: Int? = nil
    @Published var castWindowName = ""
    @Published var recording = false
    @Published var recordingNote = ""
    @Published var accessibilityGranted = AXIsProcessTrusted()
    @Published var trustedTabletName = ""
    @Published var viewerLine = ""
    @Published var autoLine = ""
    /// "mirror" | "extend" | "window" as reported by the host.
    @Published var hostMode = ""

    private var process: Process?
    private var stdinPipe: Pipe?
    private var buffer = Data()

    /// Live command to the running host (v5): window ID | display | extend on|off | record on|off | forget.
    func sendCommand(_ line: String) {
        guard let w = stdinPipe?.fileHandleForWriting else { return }
        try? w.write(contentsOf: Data((line + "\n").utf8))
    }

    func setExtend(_ on: Bool) {
        extend = on
        if running { sendCommand("extend \(on ? "on" : "off")") }
    }

    func castWindow(_ w: CastableWindow?) {
        castWindowID = w.map { Int($0.id) }
        castWindowName = w?.title ?? ""
        if running { sendCommand(w.map { "window \($0.id)" } ?? "display") }
    }

    func toggleRecording() {
        guard running else { recordingNote = "Start Cast to Tablet first."; return }
        sendCommand("record \(recording ? "off" : "on")")
    }

    func forgetTablet() {
        if running { sendCommand("forget") }
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DexCast/host-trust.json")
        try? FileManager.default.removeItem(at: url)
        trustedTabletName = ""
    }

    func refreshAccessibility() { accessibilityGranted = AXIsProcessTrusted() }

    /// Shows the system prompt (once) and opens the Accessibility pane.
    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        accessibilityGranted = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        if !accessibilityGranted, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func openRecordings() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies/DexCast")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// Looks for the helper next to the app binary first, then in the source checkout.
    /// `Bundle.main.bundleURL` is already the .app, so "Contents/MacOS/…" is appended to that,
    /// not to the parent of the .app (a previous typo that silently failed to find the helper
    /// when DexCast was launched as an application).
    var helperPath: String? {
        var candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dexcast-tablet-host").path,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("DexCast/tablet/host/.build/release/dexcast-tablet-host").path,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("DexCast/DexCast.app/Contents/MacOS/dexcast-tablet-host").path,
            "/Applications/DexCast.app/Contents/MacOS/dexcast-tablet-host",
        ]
        if let nextToBinary = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("dexcast-tablet-host").path {
            candidates.insert(nextToBinary, at: 1)
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The viewer as its own .app (own bundle id). Required when launching from the DexCast UI:
    /// a second AppKit binary that shares DexCast's bundle never gets its own window.
    var viewerAppPath: String? {
        var candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DexCastViewer.app").path,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("DexCast/DexCast.app/Contents/Helpers/DexCastViewer.app").path,
            "/Applications/DexCast.app/Contents/Helpers/DexCastViewer.app",
        ]
        if let nested = Bundle.main.executableURL?
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/DexCastViewer.app").path {
            candidates.insert(nested, at: 1)
        }
        return candidates.first {
            FileManager.default.isExecutableFile(atPath: $0 + "/Contents/MacOS/DexCastViewer")
        }
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard process == nil else { return }
        guard let path = helperPath else {
            lastError = "Tablet host isn't built. Run scripts/build.zsh again."
            statusLine = "Not built"
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        var args = ["--codec", codec]
        if let wid = castWindowID { args += ["--window", String(wid)] }
        else if extend { args.append("--extend") }
        if !sendAudio { args.append("--no-audio") }
        p.arguments = args
        let out = Pipe()
        let inp = Pipe()
        p.standardInput = inp
        stdinPipe = inp
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self = self else { return }
                out.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.stdinPipe = nil
                self.recording = false
                self.running = false
                self.clientName = ""
                self.streamLines = []
                if proc.terminationStatus != 0 && self.lastError.isEmpty {
                    self.lastError = "Tablet host exited (code \(proc.terminationStatus))."
                }
                self.statusLine = "Stopped"
            }
        }
        do {
            lastError = ""
            try p.run()
            process = p
            running = true
            statusLine = "Starting…"
        } catch {
            lastError = "Couldn't start tablet host: \(error.localizedDescription)"
        }
    }

    func stop() {
        process?.terminate()
    }

    /// Forwards the host ports over USB so the tablet can use the low-jitter cable path.
    func prepareUSB() {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", "adb reverse tcp:47100 tcp:47100 && adb reverse tcp:47101 tcp:47101"]
            let ok = (try? p.run()) != nil
            p.waitUntilExit()
            DispatchQueue.main.async {
                self.lastError = ok && p.terminationStatus == 0 ? "" :
                    "adb reverse failed. Plug in the tablet with USB debugging on, then try again."
                if self.lastError.isEmpty { self.statusLine = "USB ready: choose USB in the tablet app" }
            }
        }
    }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard line.hasPrefix("DEXSTATUS "),
                  let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(10).utf8)) as? [String: Any],
                  let event = json["event"] as? String else { continue }
            handle(event, json)
        }
    }

    private func handle(_ event: String, _ j: [String: Any]) {
        switch event {
        case "listening":
            pairCode = j["pairCode"] as? String ?? "—"
            statusLine = "Waiting for the tablet"
        case "client-connected":
            clientName = j["name"] as? String ?? "Tablet"
            statusLine = "Mirroring to \(clientName) (\(j["transport"] as? String ?? "udp"))"
        case "client-disconnected":
            clientName = ""
            streamLines = []
            statusLine = "Waiting for the tablet"
        case "pairing-rejected":
            lastError = "A device tried a wrong pairing code."
        case "needs-permission":
            if (j["permission"] as? String) == "accessibility" {
                accessibilityGranted = false
                if (j["soft"] as? Bool) != true {
                    lastError = "To control the Mac from the tablet (touch, S Pen, gestures), allow DexCast in System Settings → Privacy & Security → Accessibility."
                }
            } else {
                lastError = "Allow Screen Recording for DexCast in System Settings → Privacy & Security, then start again."
            }
        case "recording":
            recording = j["on"] as? Bool ?? false
            if let path = j["path"] as? String {
                recordingNote = recording ? "Recording to \((path as NSString).lastPathComponent)" : "Saved \((path as NSString).lastPathComponent) in Movies/DexCast"
            } else if let m = j["message"] as? String { recordingNote = m }
        case "record-armed":
            if (j["on"] as? Bool) == true && !recording { recordingNote = "Recording starts when the tablet is watching." }
        case "mode":
            hostMode = j["mode"] as? String ?? ""
            if hostMode == "extend" { extend = true } else if hostMode == "mirror" { extend = false }
        case "cast-target":
            let w = j["window"] as? Int ?? 0
            if w == 0 { castWindowID = nil; castWindowName = "" }
        case "trusted-tablet", "tablet-trusted":
            trustedTabletName = j["name"] as? String ?? ""
        case "tablet-forgotten":
            trustedTabletName = ""
        case "viewer-stats":
            let fps = j["fps"] as? Double ?? 0
            let lat = j["latencyMs"] as? Double ?? -1
            let loss = j["lossPct"] as? Double ?? 0
            viewerLine = String(format: "Tablet sees %.0f fps, %@, %.1f%% loss", fps, lat >= 0 ? String(format: "%.0f ms", lat) : "– ms", loss)
        case "autotune":
            autoLine = "Auto quality: \(j["mbps"] as? Int ?? 0) Mb/s @ \(j["fps"] as? Int ?? 60) fps"
        case "quality":
            let p = j["preset"] as? String ?? ""
            autoLine = p == "auto" ? "Auto quality" : "Quality: \(p)"
        case "woke-display":
            statusLine = "Tablet woke the Mac"
        case "error":
            lastError = j["message"] as? String ?? "Error"
        case "selected":
            mode = (j["mode"] as? String ?? "") == "both" ? "Both screens" : "Screen \(j["stream"] as? Int ?? 0)"
        case "stats":
            let streams = j["streams"] as? [[String: Any]] ?? []
            streamLines = streams.map { s in
                let name = s["name"] as? String ?? "Screen"
                let fps = s["sentFps"] as? Double ?? 0
                let enc = s["avgEncodeMs"] as? Double ?? 0
                let mbps = s["mbps"] as? Double ?? 0
                return String(format: "%@ — sent %.0f fps, encode %.1f ms, %.1f Mbps", name, fps, enc, mbps)
            }
        default:
            break
        }
    }
}

struct TabletView: View {
    @ObservedObject var tablet: TabletMirrorController
    @ObservedObject var viewer = TabletViewerController.shared
    @AppStorage("tabletDirection") private var direction = "macToTablet"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Direction", selection: $direction) {
                Text("Mac → Tablet").tag("macToTablet")
                Text("Tablet → Mac").tag("tabletToMac")
                Text("Webcam").tag("webcam")
            }
            .pickerStyle(.segmented)
            .frame(width: 420)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            if direction == "tabletToMac" {
                TabletViewerPanel(viewer: viewer)
            } else if direction == "webcam" {
                WebcamPanel()
            } else {
                mirrorPanel
            }
        }
    }

    private var mirrorPanel: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Image(systemName: "ipad.landscape")
                    .font(.system(size: 40))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Tablet Mirror")
                        .font(.system(size: 22, weight: .black))
                    Text("Show the MacBook screen or the external monitor on the Galaxy Tab, switch instantly, or show both.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }

            HStack(spacing: 12) {
                StatusCard(title: "Status", value: tablet.statusLine, icon: "dot.radiowaves.left.and.right",
                           status: tablet.running ? (tablet.clientName.isEmpty ? "warn" : "ok") : "idle")
                StatusCard(title: "Pairing code", value: tablet.running ? tablet.pairCode : "—", icon: "key.fill",
                           status: tablet.running ? "ok" : "idle")
                StatusCard(title: "Showing", value: tablet.mode.isEmpty ? "—" : tablet.mode, icon: "rectangle.split.2x1",
                           status: tablet.clientName.isEmpty ? "idle" : "ok")
            }

            HStack(spacing: 10) {
                Button(action: { tablet.toggle() }) {
                    Label(tablet.running ? "Stop Tablet Mirror" : "Start Tablet Mirror",
                          systemImage: tablet.running ? "stop.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .padding(.vertical, 10).padding(.horizontal, 16)
                        .background(RoundedRectangle(cornerRadius: 10).fill(tablet.running ? Color.red.opacity(0.7) : Color.cyan.opacity(0.7)))
                }
                .buttonStyle(.plain)
                Button(action: { tablet.prepareUSB() }) {
                    Label("Use USB cable (adb reverse)", systemImage: "cable.connector")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.vertical, 10).padding(.horizontal, 12)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.06)))
                }
                .buttonStyle(.plain)
                Picker("Codec", selection: $tablet.codec) {
                    Text("HEVC").tag("hevc")
                    Text("H.264").tag("h264")
                }
                .frame(width: 160)
                Picker("Mode", selection: Binding(get: { tablet.extend }, set: { tablet.setExtend($0) })) {
                    Text("Mirror").tag(false)
                    Text("Extend").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                .disabled(tablet.castWindowID != nil)
                .help("Extend makes the tablet a second display for this Mac (experimental). Switching reconnects the tablet.")
                Toggle("Mac audio", isOn: $tablet.sendAudio)
                    .disabled(tablet.running)
                .disabled(tablet.running)
            }

            HStack(spacing: 10) {
                Menu {
                    Button("Whole screen") { tablet.castWindow(nil) }
                    Divider()
                    ForEach(CastableWindow.list()) { w in
                        Button(w.title) { tablet.castWindow(w) }
                    }
                } label: {
                    Label(tablet.castWindowID == nil ? "Cast: whole screen" : "Cast: \(tablet.castWindowName)", systemImage: "macwindow")
                }
                .frame(width: 280)
                .help("Cast one window instead of the whole screen. The tablet reconnects when you switch.")
                Button(action: { tablet.toggleRecording() }) {
                    Label(tablet.recording ? "Stop Recording" : "Record", systemImage: tablet.recording ? "stop.circle.fill" : "record.circle")
                }
                Button("Show Recordings") { TabletMirrorController.openRecordings() }
                Toggle("Start when DexCast opens", isOn: $tablet.autoStart)
                    .help("Keeps Cast to Tablet ready so opening the tablet app wakes the Mac and connects.")
            }
            HStack(spacing: 10) {
                if tablet.accessibilityGranted {
                    Label("Tablet can control the Mac (Accessibility on)", systemImage: "checkmark.seal.fill").foregroundColor(.green)
                        .font(.system(size: 12))
                } else {
                    Button("Allow tablet touch & S Pen control (Accessibility)…") { tablet.requestAccessibility() }
                }
                if !tablet.trustedTabletName.isEmpty {
                    Text("Trusted tablet: \(tablet.trustedTabletName)").font(.system(size: 12)).foregroundColor(.secondary)
                    Button("Forget tablet") { tablet.forgetTablet() }
                }
            }
            .onAppear { tablet.refreshAccessibility() }
            ForEach([tablet.recordingNote, tablet.viewerLine, tablet.autoLine].filter { !$0.isEmpty }, id: \.self) {
                Text($0).font(.system(size: 11, design: .monospaced)).foregroundColor(.secondary)
            }

            if !tablet.lastError.isEmpty {
                Text(tablet.lastError)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
            }

            if !tablet.streamLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("HOST STATS").font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
                    ForEach(tablet.streamLines, id: \.self) { Text($0).font(.system(size: 11, design: .monospaced)) }
                }
            }

            Text("On the tablet, open DexCast Tablet, pick this Mac (or type its IP), and enter the pairing code. Latency and real-device behaviour are untested.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(20)
    }
}

/// Same on-disk record the viewer helper writes (protocol 1.2). The DexCast app target
/// doesn't link DexMirrorProtocol, so this is a tight local copy of that JSON shape.
/// Stored at ~/Library/Application Support/DexCast/viewer-trust.json (mode 0600).
fileprivate struct TrustedTabletRecord: Codable {
    var token: String
    var host: String?
    var bonjour: String?
    var name: String?
    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("DexCast/viewer-trust.json")
    }
    static func load() -> TrustedTabletRecord? {
        guard let d = try? Data(contentsOf: url),
              let t = try? JSONDecoder().decode(TrustedTabletRecord.self, from: d),
              t.token.count == 64,
              t.token.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        return t
    }
    static func forget() { try? FileManager.default.removeItem(at: url) }
}

/// "Tablet → Mac": runs `dexcast-tablet-host view`, which opens a window showing the tablet's
/// screen and sends clicks, drags, scrolls and typing back to it.
final class TabletViewerController: ObservableObject {
    static let shared = TabletViewerController()

    @Published var running = false
    @Published var statusLine = "Not viewing"
    @Published var lastError = ""
    @Published var logLines: [String] = []
    @Published var stats = ""
    @Published var host = UserDefaults.standard.string(forKey: "tabletViewerHost") ?? ""
    @Published var code = UserDefaults.standard.string(forKey: "tabletViewerCode") ?? ""
    @Published var pairedName = ""
    @Published var paired = false
    /// After the first pairing, the code and IP fields stay hidden unless the user wants to re-pair.
    @Published var showSetupFields = false

    private var process: Process?
    private var outPipe: Pipe?
    private var errPipe: Pipe?
    private var buffer = Data()
    private var errBuffer = Data()
    /// Prevents a stale terminationHandler from clearing a newer launch.
    private var generation = 0
    private var stopping = false

    // v4 auto-connect: when the trusted tablet starts sharing (its Bonjour name appears), open the
    // viewer by itself. Stopping the viewer by hand suppresses it until the tablet stops sharing.
    @Published var autoConnect = UserDefaults.standard.object(forKey: "tabletAutoConnect") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoConnect, forKey: "tabletAutoConnect"); evaluateAutoConnect() }
    }
    @Published var tabletVisible = false
    private var browser: NWBrowser?
    private var visibleNames: [String] = []
    private var suppressedUntilGone = false

    init() {
        refreshPairing()
        DispatchQueue.main.async { self.startBrowsing() }
    }

    private func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_dexshare._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint { return name }
                return nil
            }
            DispatchQueue.main.async { self?.visibleNames = names; self?.evaluateAutoConnect() }
        }
        b.stateUpdateHandler = { [weak self] st in
            if case .failed = st { DispatchQueue.main.async { self?.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.startBrowsing() } } }
        }
        b.start(queue: .main)
        browser = b
    }

    /// Mirrors AutoConnectPolicy in DexMirrorProtocol (the app target doesn't link that package).
    private func evaluateAutoConnect() {
        let trusted = TrustedTabletRecord.load()
        let want = trusted?.bonjour ?? trusted?.name
        let present: Bool = {
            guard let t = want, !t.isEmpty else { return visibleNames.count == 1 }
            return visibleNames.contains { $0 == t || $0.contains(t) || t.contains($0) }
        }()
        tabletVisible = present
        if !present { suppressedUntilGone = false; return }
        // v8.2: never auto-open View Tablet while the Webcam Mixer is watching the same phone/tablet
        // (one viewer at a time: they'd keep taking the stream from each other).
        if autoConnect, trusted != nil, process == nil, !suppressedUntilGone, !WebcamMixerController.shared.running {
            appendLog("auto-connect: \(want ?? "tablet") is sharing")
            start()
        }
    }

    func refreshPairing() {
        if let t = TrustedTabletRecord.load() {
            paired = true
            pairedName = t.name ?? t.bonjour ?? "tablet"
            if host.trimmingCharacters(in: .whitespaces).isEmpty, let h = t.host { host = h }
            showSetupFields = false
        } else {
            paired = false
            pairedName = ""
            showSetupFields = true
        }
    }

    func forgetDevice() {
        stop()
        TrustedTabletRecord.forget()
        UserDefaults.standard.removeObject(forKey: "tabletViewerLastIP")
        UserDefaults.standard.removeObject(forKey: "tabletViewerHost")
        UserDefaults.standard.removeObject(forKey: "tabletViewerCode")
        host = ""; code = ""
        paired = false; pairedName = ""
        showSetupFields = true
        statusLine = "Forgot this tablet. Pair once more with the code on the tablet."
        lastError = ""
        appendLog("forgot trusted tablet")
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard process == nil else { return }
        if WebcamMixerController.shared.running { WebcamMixerController.shared.stop() }   // one viewer at a time
        refreshPairing()
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = TrustedTabletRecord.load()
        let hasCode = c.count == 6 && c.allSatisfy(\.isNumber)
        if saved == nil && !hasCode {
            lastError = "First time: type the 6-digit code shown on the tablet. After that, View Tablet is enough."
            showSetupFields = true
            return
        }
        let typed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let remembered = saved?.host ?? UserDefaults.standard.string(forKey: "tabletViewerLastIP") ?? ""
        let h = typed.isEmpty ? remembered : typed
        UserDefaults.standard.set(typed, forKey: "tabletViewerHost")
        if hasCode { UserDefaults.standard.set(c, forKey: "tabletViewerCode") }

        // Prefer the nested DexCastViewer.app so the viewer has its own bundle id
        // (local.andrew.dexcast.viewer). Falling back to the bare binary only works
        // from Terminal, when DexCast itself is not already running.
        var exec: URL?
        var args: [String]
        if let app = TabletMirrorController.shared.viewerAppPath {
            exec = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
            args = ["view"]
        } else if let path = TabletMirrorController.shared.helperPath {
            exec = URL(fileURLWithPath: path)
            args = ["view"]
            lastError = "Viewer helper app missing; launching the bare binary. If no window appears, reinstall the CI-built DexCast.app."
        } else {
            lastError = "Tablet viewer isn't in this app. Use the CI-built DexCast.app (it includes Contents/Helpers/DexCastViewer.app)."
            return
        }
        if hasCode { args += ["--pair-code", c] }
        // The helper loads the device token from Application Support itself so it isn't on the command line.
        if !h.isEmpty { args += ["--host", h] }
        if let b = saved?.bonjour, !b.isEmpty { args += ["--bonjour", b] }

        let p = Process()
        p.executableURL = exec
        p.arguments = args
        // A clean environment avoids inheriting DexCast's unexpected vars; keep PATH.
        var env = ProcessInfo.processInfo.environment
        env["DEXCAST_VIEWER"] = "1"
        p.environment = env
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        // Read on a dedicated queue and hop to main, so a full pipe can't stall the helper.
        let q = DispatchQueue(label: "dexcast.viewer.stdio")
        func pump(_ fh: FileHandle, errStream: Bool) {
            fh.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                q.async { DispatchQueue.main.async { self?.consume(d, stderr: errStream) } }
            }
        }
        pump(out.fileHandleForReading, errStream: false)
        pump(err.fileHandleForReading, errStream: true)
        generation += 1
        let gen = generation
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                guard let self = self, self.generation == gen else { return }
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.outPipe = nil
                self.errPipe = nil
                self.running = false
                self.stats = ""
                // Closing the viewer window counts as "stop": don't auto-reopen until the tablet stops sharing.
                if self.tabletVisible { self.suppressedUntilGone = true }
                if !self.stopping && self.lastError.isEmpty && proc.terminationStatus != 0 {
                    self.lastError = "Viewer exited (code \(proc.terminationStatus))."
                }
                if !self.statusLine.hasPrefix("Wrong pairing") {
                    self.statusLine = self.stopping ? "Not viewing" : (self.lastError.isEmpty ? "Viewer closed" : self.lastError)
                }
                self.stopping = false
                self.appendLog("viewer exited (code \(proc.terminationStatus))")
            }
        }
        do {
            if lastError.hasPrefix("Viewer helper app missing") == false { lastError = "" }
            stopping = false
            try p.run()
            process = p
            outPipe = out
            errPipe = err
            running = true
            statusLine = h.isEmpty ? "Looking for the tablet…" : "Connecting to \(h)…"
            appendLog("started \(exec!.lastPathComponent) \(args.map { $0 == c ? "******" : $0 }.joined(separator: " "))")
        } catch {
            lastError = "Couldn't start the viewer: \(error.localizedDescription)"
            appendLog(lastError)
        }
    }

    func stop() {
        stopping = true
        if tabletVisible { suppressedUntilGone = true }
        process?.terminate()
    }

    private func appendLog(_ line: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logLines.append("\(stamp)  \(line)")
        if logLines.count > 40 { logLines.removeFirst(logLines.count - 40) }
    }

    private func consume(_ d: Data, stderr: Bool) {
        if stderr {
            errBuffer.append(d)
            while let nl = errBuffer.firstIndex(of: 0x0A) {
                let line = String(decoding: errBuffer[errBuffer.startIndex..<nl], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                errBuffer.removeSubrange(errBuffer.startIndex...nl)
                if !line.isEmpty { appendLog(line) }
            }
            return
        }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            appendLog(line)
            guard line.hasPrefix("DEXSTATUS "),
                  let j = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(10).utf8)) as? [String: Any],
                  let event = j["event"] as? String else { continue }
            switch event {
            case "viewer-starting":
                let dest = j["host"] as? String ?? ""
                statusLine = dest == "bonjour" || dest.isEmpty ? "Looking for the tablet…" : "Connecting to \(dest)…"
            case "viewer-browsing": statusLine = "Looking for the tablet on this Wi-Fi…"
            case "viewer-connected":
                statusLine = "Viewing \(j["name"] as? String ?? "tablet")"
                lastError = ""
                refreshPairing()
            case "viewer-trusted":
                refreshPairing()
                appendLog("this Mac and tablet are paired; next time just press View Tablet")
            case "viewer-resolved":
                if let ip = j["host"] as? String, !ip.isEmpty {
                    UserDefaults.standard.set(ip, forKey: "tabletViewerLastIP")
                    if host.trimmingCharacters(in: .whitespaces).isEmpty { host = ip }
                }
                if let b = j["bonjour"] as? String, !b.isEmpty { /* helper also saved it */ _ = b }
                refreshPairing()
            case "viewer-fallback":
                if let ip = j["host"] as? String {
                    statusLine = "Couldn't use Bonjour; trying \(ip)…"
                    appendLog("fallback to \(ip) (\(j["reason"] as? String ?? ""))")
                }
            case "viewer-waiting":
                statusLine = j["message"] as? String ?? "Waiting for the tablet"
            case "viewer-disconnected":
                statusLine = "Reconnecting… (\(j["reason"] as? String ?? "lost connection"))"
            case "pairing-rejected":
                let reason = (j["reason"] as? String ?? "")
                if reason.contains("unknown") {
                    lastError = "This Mac is no longer trusted (the tablet may have forgotten it). Tap Forget this tablet, then pair once with the code."
                } else {
                    lastError = "Wrong pairing code. The viewer stopped so it doesn't lock the tablet out. Check the code and try again."
                }
                statusLine = "Pairing failed — stopped"
                showSetupFields = true
                stopping = true
            case "error":
                lastError = j["message"] as? String ?? "Error"
                statusLine = lastError
            case "viewer-stats":
                let fps = j["fps"] as? Int ?? 0
                let mbps = j["mbps"] as? Double ?? 0
                let rtt = j["rttMs"] as? Double ?? -1
                stats = String(format: "%ld fps · %.1f Mbps", fps, mbps) + (rtt >= 0 ? String(format: " · RTT %.0f ms", rtt) : "")
            default: break
            }
        }
    }
}

struct TabletViewerPanel: View {
    @ObservedObject var viewer: TabletViewerController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 40))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 4) {
                    Text("View Tablet")
                        .font(.system(size: 22, weight: .black))
                    Text(viewer.paired
                         ? "Paired with \(viewer.pairedName). Press View Tablet — no code or IP needed, even after quitting DexCast."
                         : "First time: share the tablet, type the code once, then View Tablet. After that it's just the button.")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            HStack(spacing: 12) {
                StatusCard(title: "Status", value: viewer.statusLine, icon: "dot.radiowaves.left.and.right",
                           status: viewer.running ? (viewer.statusLine.hasPrefix("Viewing") ? "ok" : "warn") : "idle")
                StatusCard(title: "Stream", value: viewer.stats.isEmpty ? "—" : viewer.stats, icon: "speedometer",
                           status: viewer.stats.isEmpty ? "idle" : "ok")
            }
            if viewer.paired {
                Toggle("Open automatically when the tablet starts sharing", isOn: $viewer.autoConnect)
                    .font(.system(size: 12))
            }
            if viewer.showSetupFields || !viewer.paired {
                HStack(spacing: 10) {
                    TextField("Pairing code from the tablet (first time only)", text: $viewer.code)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 260)
                        .disabled(viewer.running)
                    TextField("Tablet IP (leave blank: found automatically)", text: $viewer.host)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .disabled(viewer.running)
                }
            }
            HStack(spacing: 10) {
                Button(action: { viewer.toggle() }) {
                    Label(viewer.running ? "Stop Viewing" : "View Tablet",
                          systemImage: viewer.running ? "stop.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .padding(.vertical, 10).padding(.horizontal, 16)
                        .background(RoundedRectangle(cornerRadius: 10).fill(viewer.running ? Color.red.opacity(0.7) : Color.cyan.opacity(0.7)))
                }
                .buttonStyle(.plain)
                if viewer.paired {
                    Button("Forget this tablet") { viewer.forgetDevice() }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                        .disabled(viewer.running)
                } else if !viewer.showSetupFields {
                    Button("Enter a pairing code") { viewer.showSetupFields = true }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                }
            }
            if !viewer.lastError.isEmpty {
                Text(viewer.lastError)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !viewer.logLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("VIEWER LOG").font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(viewer.logLines, id: \.self) { Text($0).font(.system(size: 10, design: .monospaced)) }
                        }
                    }
                    .frame(maxHeight: 120)
                }
            }
            Text("Tablet → Mac, step by step: 1) On the tablet open DexCast → \"Share this screen to my Mac\" → Start sharing (approve Entire screen). 2) Here, type the 6-digit code shown on the tablet (first time only), leave Tablet IP blank, press View Tablet. Do NOT type this Mac's own address. Want the Mac's screen on the tablet instead? Switch the picker above to Mac → Tablet. Esc or right-click = Back, ⌘⇧H = Home, ⌘⇧R = Recents.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(20)
    }
}


/// A window DexCast can cast on its own (v5). Listed with CGWindowList so the Mac app doesn't
/// need ScreenCaptureKit; the host resolves the ID to an SCWindow.
struct CastableWindow: Identifiable, Hashable {
    let id: UInt32
    let title: String

    static func list() -> [CastableWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        var out: [CastableWindow] = []
        for w in info {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? UInt32,
                  let owner = w[kCGWindowOwnerName as String] as? String,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me else { continue }
            if let b = w[kCGWindowBounds as String] as? [String: Any],
               let wd = b["Width"] as? Double, let ht = b["Height"] as? Double, wd < 120 || ht < 80 { continue }
            let name = (w[kCGWindowName as String] as? String) ?? ""
            let title = name.isEmpty ? owner : "\(owner) — \(name)"
            out.append(CastableWindow(id: id, title: String(title.prefix(60))))
        }
        return out
    }
}
