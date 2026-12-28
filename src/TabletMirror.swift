import SwiftUI
import Combine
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
    @Published var statusLine = "Not connected"
    @Published var clientName = ""
    @Published private(set) var pendingShare: UUID?
    @Published private(set) var sharing = false
    @Published private(set) var startingShare = false
    private var shareRequestInFlight: UUID?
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
    /// Connect only; never starts screen/audio capture. Existing explicit preferences keep their value.
    @Published var autoStart = UserDefaults.standard.object(forKey: "tabletAutoStart") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoStart, forKey: "tabletAutoStart") }
    }
    /// nil = whole display; otherwise the CGWindowID being cast.
    @Published var castWindowID: Int? = nil
    @Published var castWindowName = ""
    @Published var recording = false
    @Published var recordingNote = ""
    @Published var accessibilityGranted = AXIsProcessTrusted()
    @Published private(set) var screenAccessGranted = CGPreflightScreenCaptureAccess()

    func refreshScreenAccess() {
        screenAccessGranted = CGPreflightScreenCaptureAccess()
    }

    /// Only reached from an explicit setup action. Never starts sharing.
    func requestScreenAccess() {
        refreshScreenAccess()
        guard !screenAccessGranted else { return }
        screenAccessGranted = CGRequestScreenCaptureAccess()
        if !screenAccessGranted { CaptureSetup.openScreenSettings() }
    }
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
        guard sharing else { recordingNote = "Start sharing before recording."; return }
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

    /// Called only by the local Start Sharing button, never by startup, a routine, or network status.
    func startSharing() {
        guard let request = pendingShare, !sharing, !startingShare else { return }
        refreshScreenAccess()
        guard screenAccessGranted else {
            lastError = "Screen Recording is off. Request it above, then choose Start Sharing again."
            return
        }
        pendingShare = nil
        startingShare = true
        shareRequestInFlight = request
        statusLine = "Starting share to \(clientName)…"
        sendCommand("share approve \(request.uuidString)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.shareRequestInFlight == request, self.startingShare else { return }
            // A dead or slow startup must not turn into a late unexpected share.
            self.stopSharing()
            self.lastError = "Sharing did not start in time. Reconnect and try again."
        }
    }

    func stopSharing() {
        guard sharing || startingShare else { return }
        shareRequestInFlight = nil
        statusLine = "Stopping sharing…"
        sendCommand("share stop")
    }

    func start() {
        guard process == nil else { return }
        guard let path = helperPath else {
            lastError = "Tablet host isn't built. Run scripts/build.zsh again."
            statusLine = "Not built"
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        // The extra capability flag guarantees a legacy helper fails closed instead of immediately starting capture.
        var args = ["--managed", "--connect-first", "--codec", codec]
        if let wid = castWindowID { args += ["--window", String(wid)] }
        else if extend { args.append("--extend") }
        if !sendAudio { args.append("--no-audio") }
        p.arguments = args
        let out = Pipe()
        let inp = Pipe()
        p.standardInput = inp
        stdinPipe = inp
        p.standardOutput = out
        // Keep the host's Status.log messages (written to stderr) in ~/Library/Logs/dexcast.log.
        let err = Pipe()
        let errLog = ChildStderrLog(label: "tablet host")
        p.standardError = err
        out.fileHandleForReading.readabilityHandler = { [weak self, weak p] h in
            let d = h.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self, let p, self.process === p else { return }
                self.consume(d)
            }
        }
        // Drain stderr continuously so a chatty host can never block on a full pipe.
        err.fileHandleForReading.readabilityHandler = { h in
            errLog.receive(h.availableData, from: h)
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                guard let self, self.process === proc else { return }
                self.process = nil
                self.buffer.removeAll(keepingCapacity: true)
                self.stdinPipe = nil
                self.recording = false
                self.running = false
                self.clientName = ""
                self.pendingShare = nil
                self.shareRequestInFlight = nil
                self.startingShare = false
                self.sharing = false
                self.streamLines = []
                self.pairCode = "—"
                if proc.terminationStatus != 0 && self.lastError.isEmpty {
                    self.lastError = "Tablet host exited (code \(proc.terminationStatus))."
                }
                self.statusLine = "Not connected"
            }
        }
        do {
            lastError = ""
            try p.run()
            buffer.removeAll(keepingCapacity: true)
            process = p
            running = true
            statusLine = "Opening a connection. Nothing is being shared."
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
            statusLine = "Waiting for the tablet. Nothing is being shared."
        case "client-authenticated":
            guard !sharing, let raw = j["approvalID"] as? String, let request = UUID(uuidString: raw) else { return }
            clientName = j["name"] as? String ?? "Tablet"
            pendingShare = request
            startingShare = false
            lastError = ""
            statusLine = "Connected to \(clientName). Not sharing."
        case "share-starting":
            guard shareRequestInFlight != nil else { return }
            statusLine = "Starting share to \(clientName)…"
        case "client-connected":
            // An unrequested success is not an authorization, even if a buggy helper reports it.
            guard shareRequestInFlight != nil else { stop(); return }
            shareRequestInFlight = nil
            pendingShare = nil
            startingShare = false
            sharing = true
            clientName = j["name"] as? String ?? "Tablet"
            statusLine = "Share started. Waiting for tablet frames."
        case "client-disconnected":
            clientName = ""
            pendingShare = nil
            shareRequestInFlight = nil
            startingShare = false
            sharing = false
            recording = false
            viewerLine = ""
            streamLines = []
            statusLine = "Waiting for the tablet. Nothing is being shared."
            if j["reason"] as? String == "approval-expired" {
                lastError = "The connection timed out before sharing started. Connect again on the tablet."
            }
        case "pairing-rejected":
            lastError = j["reason"] as? String == "unknown device"
                ? "This device needs to pair again. Enter the code shown here on the Android device."
                : "The pairing code didn't match. Enter the code shown here."
        case "needs-permission":
            if (j["permission"] as? String) == "accessibility" {
                accessibilityGranted = false
                if (j["soft"] as? Bool) != true {
                    lastError = "To control the Mac from the tablet (touch, S Pen, gestures), allow DexCast in System Settings → Privacy & Security → Accessibility."
                }
            } else {
                refreshScreenAccess()
                lastError = "Use Request Screen Recording above. After macOS grants access, reconnect if needed and choose Start Sharing."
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
            if sharing {
                statusLine = fps > 0 ? "Tablet reports receiving your share" : "Share started. Waiting for tablet frames."
            }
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
    @ObservedObject var devices = TabletViewers.shared
    @AppStorage("tabletDirection") private var direction = "macToTablet"
    @State private var confirmingForgetPairings = false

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
                TabletDevicesPanel(devices: devices)
            } else if direction == "webcam" {
                WebcamPanel()
            } else {
                mirrorPanel
            }
        }
    }

    private var destinationSummary: String {
        let what = tablet.castWindowID != nil ? "the window “\(tablet.castWindowName)”" : (tablet.extend ? "a new extended display" : "this Mac's screen")
        let to = tablet.trustedTabletName.isEmpty ? "the first tablet that enters this Mac's pairing code" : tablet.trustedTabletName
        let sound = tablet.sendAudio ? "with Mac sound" : "no sound"
        let input = tablet.accessibilityGranted ? "the tablet can click and type on the Mac" : "the tablet can't control the Mac"
        return "Sends \(what) to \(to) · \(sound) · \(input)."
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
                StatusCard(title: "Sharing", value: tablet.sharing ? (tablet.mode.isEmpty ? "Starting video" : tablet.mode) : "Off",
                           icon: "rectangle.split.2x1", status: tablet.sharing ? "ok" : "idle")
            }

            CaptureSetupPanel(showScreen: true, showCamera: false)

            // C22: name what goes where before starting.
            Text(destinationSummary)
                .font(.system(size: 12)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Before you start: " + destinationSummary)
            HStack(spacing: 8) {
                if !tablet.running {
                    Button(action: tablet.start) {
                        Label("Connect", systemImage: "link")
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderedProminent)
                    .help("Pair with an Android tablet without capturing the screen or audio")
                } else {
                    if tablet.sharing || tablet.startingShare {
                        Button(action: tablet.stopSharing) { Label("Stop Sharing", systemImage: "stop.fill") }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    } else {
                        Button(action: tablet.startSharing) {
                            Label("Start Sharing", systemImage: "play.fill")
                                .frame(minHeight: 36)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(tablet.pendingShare == nil || !tablet.screenAccessGranted)
                        .help("Requires an authenticated Android device and Mac Screen Recording access")
                    }
                    Button("Disconnect", action: tablet.stop)
                }
            }

            DisclosureGroup("Connection options") {
                VStack(alignment: .leading, spacing: 10) {
                    Button(action: tablet.prepareUSB) {
                        Label("Use USB cable", systemImage: "cable.connector")
                    }
                    .help("Prepare a USB connection to the Android device")
                    Picker("Video format", selection: $tablet.codec) {
                        Text("HEVC").tag("hevc")
                        Text("H.264").tag("h264")
                    }
                    .frame(maxWidth: 200)
                    .disabled(tablet.running)
                    Picker("Display mode", selection: Binding(get: { tablet.extend }, set: { tablet.setExtend($0) })) {
                        Text("Mirror").tag(false)
                        Text("Extend").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                    .disabled(tablet.castWindowID != nil)
                    .help("Extend makes the tablet a second display. Switching reconnects the tablet.")
                    Toggle("Include Mac audio", isOn: $tablet.sendAudio)
                        .disabled(tablet.running)
                }
                .padding(.top, 8)
            }

            HStack(spacing: 10) {
                Button {
                    CastableWindow.choose(using: tablet)
                } label: {
                    Label("Choose what to cast…", systemImage: "macwindow")
                }
                .help("Choose the whole screen or a window")
                Button(action: { tablet.toggleRecording() }) {
                    Label(tablet.recording ? "Stop Recording" : "Record", systemImage: tablet.recording ? "stop.circle.fill" : "record.circle")
                }
                .disabled(!tablet.sharing)
                Button("Show Recordings") { TabletMirrorController.openRecordings() }
                Toggle("Connect when DexCast opens (no sharing)", isOn: $tablet.autoStart)
                    .help("Wait for a paired tablet without capturing the desktop or audio.")
            }
            HStack(spacing: 10) {
                if tablet.accessibilityGranted {
                    Label("Tablet can control the Mac (Accessibility on)", systemImage: "checkmark.seal.fill").foregroundColor(.green)
                        .font(.system(size: 12))
                } else {
                    Button("Allow tablet touch & S Pen control (Accessibility)…") { tablet.requestAccessibility() }
                }
                if !tablet.trustedTabletName.isEmpty {
                    Text("Last paired: \(tablet.trustedTabletName)").font(.system(size: 12)).foregroundColor(.secondary)
                    Button("Forget Android pairings…") { confirmingForgetPairings = true }
                        .help("Remove the saved trust for all Android receivers")
                        .confirmationDialog("Forget all Android receivers?",
                                            isPresented: $confirmingForgetPairings, titleVisibility: .visible) {
                            Button("Forget all pairings", role: .destructive) { tablet.forgetTablet() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Each Android device will need the Mac’s pairing code the next time it connects.")
                        }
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
                    Text("HOST STATS").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
                    ForEach(tablet.streamLines, id: \.self) { Text($0).font(.system(size: 11, design: .monospaced)) }
                }
            }

            Text("On your Android device, open DexCast → View my Mac. Choose this Mac and enter the pairing code.")
                .font(.system(size: 12))
                .foregroundColor(.secondary)
        }
        .padding(20)
    }
}

/// v8.3: one pairing record per phone/tablet, the same files the viewer helper writes
/// (~/Library/Application Support/DexCast/devices/<MODEL>.json, mode 0600). The DexCast app target
/// doesn't link DexMirrorProtocol, so this is a tight local copy of DeviceKey/DeviceTrustStore's shape.
fileprivate struct TrustedTabletRecord: Codable {
    var token: String
    var host: String?
    var bonjour: String?
    var name: String?
    var requiresPairing: Bool?
    static var base: URL {
        let b = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return b.appendingPathComponent("DexCast/devices", isDirectory: true)
    }
    static func url(_ key: String) -> URL {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(TabletViewers.model(key).map { allowed.contains($0) ? $0 : "_" }.prefix(80))
        return base.appendingPathComponent((cleaned.isEmpty ? "device" : cleaned) + ".json")
    }
    private static func read(_ u: URL) -> TrustedTabletRecord? {
        guard let d = try? Data(contentsOf: u),
              let t = try? JSONDecoder().decode(TrustedTabletRecord.self, from: d),
              t.token.count == 64,
              t.token.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else { return nil }
        return t
    }
    static func load(_ key: String) -> TrustedTabletRecord? { key.isEmpty ? nil : read(url(key)) }
    static func all() -> [TrustedTabletRecord] {
        let files = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap(read).filter { $0.bonjour?.isEmpty == false }
    }
    /// Forgets ONE device (user pressed Forget); every other device keeps its pairing.
    static func forget(_ key: String) { if !key.isEmpty { try? FileManager.default.removeItem(at: url(key)) } }
}

/// One share seen on the network. Mirrors ShareKind in DexMirrorProtocol (the app target doesn't link that package).
fileprivate struct VisibleShare {
    enum Kind { case screen, camera, unknown }
    let name: String
    let kind: Kind

    init?(_ r: NWBrowser.Result) {
        guard case .service(let name, _, _, _) = r.endpoint else { return nil }
        self.name = name
        var said: String?
        if case .bonjour(let txt) = r.metadata { said = txt["kind"]?.lowercased() }
        switch said {
        case "screen": kind = .screen
        case "camera": kind = .camera
        default: kind = TabletViewers.namesCamera(name) ? .camera : .unknown
        }
    }
}

/// "Tablet → Mac": runs `dexcast-tablet-host view`, which opens a window showing the tablet's
/// screen and sends clicks, drags, scrolls and typing back to it.
final class TabletViewerController: ObservableObject {
    /// The device picked in the dashboard (menu bar "View Tablet" uses it). v8.3: one controller per device.
    static var shared: TabletViewerController { TabletViewers.shared.current }

    /// v8.3: this controller's device ("DexCast <MODEL>"): its own pairing, address, process and window.
    let deviceKey: String
    var displayName: String { deviceKey.isEmpty ? "device" : TabletViewers.label(deviceKey) }
    private func k(_ base: String) -> String { base + "." + TabletViewers.model(deviceKey) }

    @Published var running = false
    @Published var statusLine = "Not viewing"
    @Published var lastError = ""
    @Published var logLines: [String] = []
    @Published var stats = ""
    @Published var host = ""
    @Published var code = ""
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
        didSet { UserDefaults.standard.set(autoConnect, forKey: k("tabletAutoConnect")); evaluateAutoConnect() }
    }
    @Published var tabletVisible = false
    private var browser: NWBrowser?
    private var visibleShares: [VisibleShare] = []
    private var suppressedUntilGone = false

    init(deviceKey: String) {
        self.deviceKey = deviceKey
        host = UserDefaults.standard.string(forKey: k("tabletViewerHost")) ?? ""
        code = ""
        if let a = UserDefaults.standard.object(forKey: k("tabletAutoConnect")) as? Bool { autoConnect = a }
        refreshPairing()
        if !deviceKey.isEmpty { DispatchQueue.main.async { self.startBrowsing() } }
    }

    private func startBrowsing() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_dexshare._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let shares = results.compactMap(VisibleShare.init)
            DispatchQueue.main.async { self?.visibleShares = shares; self?.evaluateAutoConnect() }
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
        let trusted = TrustedTabletRecord.load(deviceKey)
        let want: String? = deviceKey
        // v8.3: only THIS device's name counts; another phone/tablet appearing never triggers it.
        // A camera share is the Webcam Mixer's business and never opens this window.
        let matching = visibleShares.filter { $0.kind != .camera && TabletViewers.model($0.name) == TabletViewers.model(deviceKey) }
        let present = !deviceKey.isEmpty && matching.count == 1
        tabletVisible = present
        if !present { if matching.isEmpty { suppressedUntilGone = false }; return }
        // The camera and the screen are separate shares, so the Webcam Mixer keeps the camera while this shows the
        // screen. An older app has one share for both: never auto-open while the mixer is watching that device.
        if autoConnect, let trusted, trusted.requiresPairing != true, process == nil, !suppressedUntilGone,
           matching[0].kind == .screen || !WebcamMixerController.shared.uses(deviceKey) {
            appendLog("auto-connect: \(want ?? "tablet") is sharing")
            start()
        }
    }

    func refreshPairing() {
        if let t = TrustedTabletRecord.load(deviceKey), t.requiresPairing != true {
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
        TrustedTabletRecord.forget(deviceKey)          // this device only
        UserDefaults.standard.removeObject(forKey: k("tabletViewerLastIP"))
        UserDefaults.standard.removeObject(forKey: k("tabletViewerHost"))
        UserDefaults.standard.removeObject(forKey: k("tabletViewerCode"))
        TabletViewers.shared.refresh()
        host = ""; code = ""
        paired = false; pairedName = ""
        showSetupFields = true
        statusLine = "Forgot \(displayName). Pair it once more with the code it shows. Other devices are unchanged."
        lastError = ""
        appendLog("forgot trusted tablet")
    }

    func toggle() { running ? stop() : start() }

    func start() {
        guard process == nil else { return }
        guard !deviceKey.isEmpty else {
            lastError = "Pick your phone or tablet above first. If it isn't listed, open DexCast on it and start sharing (or Camera)."
            return
        }
        refreshPairing()
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = TrustedTabletRecord.load(deviceKey)
        let hasCode = c.count == 6 && c.allSatisfy(\.isNumber)
        if (saved == nil || saved?.requiresPairing == true) && !hasCode {
            lastError = "First time: type the 6-digit code shown on the tablet. After that, View Tablet is enough."
            showSetupFields = true
            return
        }
        let typed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let remembered = saved?.host ?? UserDefaults.standard.string(forKey: k("tabletViewerLastIP")) ?? ""
        let h = typed.isEmpty ? remembered : typed
        UserDefaults.standard.set(typed, forKey: k("tabletViewerHost"))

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
        if hasCode && (saved == nil || saved?.requiresPairing == true) { args += ["--pair-code", c] }
        // The helper loads the device token from Application Support itself so it isn't on the command line.
        if !h.isEmpty { args += ["--host", h] }
        args += ["--bonjour", deviceKey]                 // v8.3: always this device, never "whichever answers"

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
        buffer.removeAll(); errBuffer.removeAll()
        generation += 1
        let gen = generation
        let q = DispatchQueue(label: "dexcast.viewer.stdio")
        func pump(_ fh: FileHandle, errStream: Bool) {
            fh.readabilityHandler = { [weak self] h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; return }
                q.async { DispatchQueue.main.async {
                    guard let self, self.generation == gen, self.process != nil else { return }
                    self.consume(d, stderr: errStream)
                } }
            }
        }
        pump(out.fileHandleForReading, errStream: false)
        pump(err.fileHandleForReading, errStream: true)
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
            case "viewer-authenticated":
                statusLine = "Paired — waiting for screen video…"
                lastError = ""
                code = ""
                refreshPairing()
            case "viewer-connected":
                statusLine = "Viewing \(j["name"] as? String ?? "tablet")"
                lastError = ""
                code = ""
                refreshPairing()
            case "viewer-trusted":
                refreshPairing()
                TabletViewers.shared.refresh()
                appendLog("this Mac and tablet are paired; next time just press View Tablet")
            case "viewer-resolved":
                if let ip = j["host"] as? String, !ip.isEmpty {
                    UserDefaults.standard.set(ip, forKey: k("tabletViewerLastIP"))
                    host = ip
                    UserDefaults.standard.set(ip, forKey: k("tabletViewerHost"))
                }
                if let b = j["bonjour"] as? String, !b.isEmpty { /* helper also saved it */ _ = b }
                refreshPairing()
            case "viewer-fallback":
                if let ip = j["host"] as? String {
                    statusLine = "Couldn't use Bonjour; trying \(ip)…"
                    appendLog("fallback to \(ip) (\(j["reason"] as? String ?? ""))")
                }
            case "viewer-waiting":
                stats = ""
                lastError = ""
                statusLine = j["message"] as? String ?? "Waiting for the tablet"
            case "viewer-disconnected":
                stats = ""
                lastError = ""
                statusLine = "Reconnecting… (\(j["reason"] as? String ?? "lost connection"))"
            case "viewer-replaced":
                statusLine = "\(displayName) is now showing on \(j["by"] as? String ?? "another viewer")"
                stopping = true
            case "viewer-wrong-device":
                lastError = "Another device answered at \(displayName)'s old address. Press View again; DexCast finds it by name."
                stopping = true
            case "pairing-rejected":
                let reason = (j["reason"] as? String ?? "")
                if reason.contains("unknown") {
                    refreshPairing()
                    code = ""
                    lastError = "Pair \(displayName) again. Enter the new code shown on the device."
                } else {
                    lastError = "Wrong pairing code. The viewer stopped so it doesn't lock the tablet out. Check the code and try again."
                }
                statusLine = "Pairing failed — stopped"
                showSetupFields = true
                stopping = true
            case "error":
                if !statusLine.hasPrefix("Pairing failed") {
                    lastError = j["message"] as? String ?? "Error"
                    statusLine = lastError
                }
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
                         ? "Paired with \(viewer.displayName). Press View; DexCast finds it and reconnects automatically. No Wireless debugging."
                         : "First time: share \(viewer.displayName), type the code it shows once, then View. After that it's just the button.")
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
                Toggle("Open automatically when \(viewer.displayName) starts sharing", isOn: $viewer.autoConnect)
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
                    Label(viewer.running ? "Stop Viewing" : "View \(viewer.displayName)",
                          systemImage: viewer.running ? "stop.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .padding(.vertical, 10).padding(.horizontal, 16)
                        .background(RoundedRectangle(cornerRadius: 10).fill(viewer.running ? Color.red.opacity(0.7) : Color.cyan.opacity(0.7)))
                }
                .buttonStyle(.plain)
                if viewer.paired {
                    Button("Forget this device") { viewer.forgetDevice() }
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
                    Text("VIEWER LOG").font(.system(size: 11, weight: .bold)).foregroundColor(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(viewer.logLines, id: \.self) { Text($0).font(.system(size: 11, design: .monospaced)) }
                        }
                    }
                    .frame(maxHeight: 120)
                }
            }
            Text("On the tablet, open DexCast → Share this screen → Start sharing (approve Entire screen). Pair once with its DexCast code. After a network drop, leave this window open: DexCast reconnects on its own. If Android ends capture, grant screen sharing again. Esc or right-click = Back, ⌘⇧H = Home, ⌘⇧R = Recents.")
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

    static func choose(using tablet: TabletMirrorController) {
        let windows = list()
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
        // Distinct titles keep windows with the same name independently selectable.
        picker.addItem(withTitle: "Whole screen")
        picker.menu?.autoenablesItems = false
        for (index, window) in windows.enumerated() {
            let count = windows.filter { $0.title == window.title }.count
            let label = count > 1 ? "\(window.title) (window \(index + 1))" : window.title
            picker.addItem(withTitle: label)
        }
        picker.setAccessibilityLabel("Screen or window to cast")
        picker.toolTip = "Select what DexCast sends to the Android device"
        if let selection = windows.firstIndex(where: { Int($0.id) == tablet.castWindowID }) {
            picker.selectItem(at: selection + 1)
        }
        let alert = NSAlert()
        alert.messageText = "Choose what to cast"
        alert.accessoryView = picker
        alert.addButton(withTitle: "Cast")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = picker
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let index = picker.indexOfSelectedItem - 1
        tablet.castWindow(windows.indices.contains(index) ? windows[index] : nil)
    }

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


/// v8.3: the separate channels. One TabletViewerController (pairing, address, process, window) per
/// phone/tablet, keyed by the device's own Bonjour name. The tablet and the phone can be viewed at the
/// same time, and forgetting or switching off one never touches the other.
final class TabletViewers: ObservableObject {
    static let shared = TabletViewers()

    @Published private(set) var keys: [String] = []
    @Published var selected: String = UserDefaults.standard.string(forKey: "viewerSelectedDevice") ?? "" {
        didSet { UserDefaults.standard.set(selected, forKey: "viewerSelectedDevice"); objectWillChange.send() }
    }
    private var controllers: [String: TabletViewerController] = [:]
    private var watchers: [String: Any] = [:]
    private var visible: [String] = []
    private var browser: NWBrowser?

    /// "DexCast SM-X910 (2)" or "DexCast SM-X910 camera" -> "SM-X910" (mirrors DeviceKey.model(fromBonjour:)).
    static func model(_ key: String) -> String {
        let t = withoutClash(key)
        return namesCamera(key) ? String(t.dropLast(7)).trimmingCharacters(in: .whitespaces) : t
    }

    /// The camera share of a device is advertised as "DexCast <MODEL> camera".
    static func namesCamera(_ key: String) -> Bool { withoutClash(key).lowercased().hasSuffix(" camera") }

    private static func withoutClash(_ key: String) -> String {
        var t = key.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("DexCast ") { t = String(t.dropFirst(8)) }
        if t.hasSuffix(")"), let open = t.range(of: " (", options: .backwards),
           t[open.upperBound..<t.index(before: t.endIndex)].allSatisfy(\.isNumber) { t = String(t[..<open.lowerBound]) }
        return t
    }

    /// Samsung tablets are SM-X / SM-T / SM-P; everything else is shown as a phone.
    static func label(_ key: String) -> String {
        let m = model(key)
        let tablet = m.hasPrefix("SM-X") || m.hasPrefix("SM-T") || m.hasPrefix("SM-P")
        return (tablet ? "Tablet" : "Phone") + " (\(m))"
    }

    init() {
        // Startup-crash fix (0.9.1): init must not run migrate()/refresh() itself. migrate() waits for the
        // `DexCastViewer devices` helper with waitUntilExit(), which spins the main run loop; SwiftUI can then
        // build CommandBar while `static let shared` is still initializing, and CommandBar's
        // `@ObservedObject var devices = TabletViewers.shared` re-enters the once-token
        // ("BUG IN CLIENT OF LIBDISPATCH: trying to lock recursively", SIGTRAP at launch).
        // Everything below runs only after initialization has finished.
        DispatchQueue.main.async { [weak self] in self?.startUp() }
    }

    private var startedUp = false

    private func startUp() {
        guard !startedUp else { return }
        startedUp = true
        migrateInBackground { [weak self] in
            guard let self else { return }
            self.refresh()
            self.browse()
        }
    }

    /// Views ask for the device list; if startup has not run yet it is queued, never done inline.
    private func ensureStarted() {
        if !startedUp { DispatchQueue.main.async { [weak self] in self?.startUp() } }
    }

    /// Old single-device files -> per-device files, once (the helper owns that logic; nothing deleted).
    /// Runs the helper off the main thread and calls `done` on the main queue, so the UI never blocks or re-enters.
    private func migrateInBackground(done: @escaping () -> Void) {
        guard let app = TabletMirrorController.shared.viewerAppPath else { done(); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: app + "/Contents/MacOS/DexCastViewer")
            p.arguments = ["devices"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch {}
            DispatchQueue.main.async { done() }
        }
    }

    func refresh() {
        var seen: [String: String] = [:]   // model -> key
        for r in TrustedTabletRecord.all() { if let b = r.bonjour { seen[Self.model(b)] = b } }
        for v in visible where seen[Self.model(v)] == nil { seen[Self.model(v)] = "DexCast " + Self.model(v) }
        keys = seen.values.sorted { Self.label($0) > Self.label($1) }   // "Tablet …" before "Phone …"
        for key in keys where TrustedTabletRecord.load(key) != nil { _ = controller(key) }   // each paired device auto-connects on its own
        if selected.isEmpty || !keys.contains(where: { Self.model($0) == Self.model(selected) }) { selected = keys.first ?? "" }
    }

    func controller(_ key: String) -> TabletViewerController {
        let m = Self.model(key)
        if let c = controllers[m] { return c }
        let c = TabletViewerController(deviceKey: key)
        controllers[m] = c
        watchers[m] = c.objectWillChange.sink { [weak self] _ in DispatchQueue.main.async { self?.objectWillChange.send() } }
        return c
    }

    var current: TabletViewerController {
        ensureStarted()
        return controller(selected)
    }

    /// v8.3.2: models of the devices open in a View window right now.
    var viewingModels: [String] { controllers.filter { $0.value.running }.map { $0.key } }

    var viewingNow: [String] {
        controllers.values.filter { $0.running }.map { $0.displayName }.sorted()
    }

    private func browse() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: "_dexshare._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { r -> String? in
                if case .service(let name, _, _, _) = r.endpoint { return name }
                return nil
            }
            DispatchQueue.main.async { self?.visible = names; self?.refresh() }
        }
        b.stateUpdateHandler = { [weak self] st in
            if case .failed = st { DispatchQueue.main.async { self?.browser = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self?.browse() } } }
        }
        b.start(queue: .main)
        browser = b
    }
}

struct TabletDevicesPanel: View {
    @ObservedObject var devices: TabletViewers

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if devices.keys.isEmpty {
                Text("No phone or tablet yet. On it, open DexCast → \"Share this screen to my Mac\" (or Camera) → Start; it appears here.")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            } else {
                Picker("Device", selection: $devices.selected) {
                    ForEach(devices.keys, id: \.self) { Text(TabletViewers.label($0)).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 420)
                Text("Each phone and tablet has its own pairing and its own window, so they work at the same time or on their own." +
                     (devices.viewingNow.isEmpty ? "" : " Viewing now: " + devices.viewingNow.joined(separator: ", ") + "."))
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            TabletViewerPanel(viewer: devices.current)
                .id(TabletViewers.model(devices.selected))
        }
    }
}

/// Appends lines from a child process's stderr (the helpers' Status.log messages, e.g.
/// "bad control message", "audio capture failed") to ~/Library/Logs/dexcast.log, which the app's log view shows.
/// Without this the messages were sent to /dev/null and lost.
final class ChildStderrLog {
    private static let writeLock = NSLock()
    private let lock = NSLock()
    private let label: String
    private var pending = Data()

    init(label: String) { self.label = label }

    /// Call from the pipe's readabilityHandler. An empty chunk means end of file.
    func receive(_ d: Data, from h: FileHandle) {
        if d.isEmpty {
            h.readabilityHandler = nil
            lock.lock()
            let rest = pending
            pending.removeAll()
            lock.unlock()
            if !rest.isEmpty { write(String(decoding: rest, as: UTF8.self)) }
            return
        }
        var lines: [String] = []
        lock.lock()
        pending.append(d)
        while let nl = pending.firstIndex(of: 0x0A) {
            lines.append(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
            pending.removeSubrange(pending.startIndex...nl)
        }
        // Guard against a child that writes endlessly without a newline.
        if pending.count > 16_384 {
            lines.append(String(decoding: pending, as: UTF8.self))
            pending.removeAll()
        }
        lock.unlock()
        for line in lines { write(line) }
    }

    func write(_ raw: String) {
        let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = Data("[\(stamp)] [\(label)] \(line)\n".utf8)
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
        let url = dir.appendingPathComponent("dexcast.log")
        Self.writeLock.lock()
        defer { Self.writeLock.unlock() }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            try? text.write(to: url)
        } else if let fh = try? FileHandle(forWritingTo: url) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: text)
        }
    }
}
