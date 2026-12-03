import SwiftUI
import AppKit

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

    private var process: Process?
    private var buffer = Data()

    /// Looks for the helper next to the app binary first, then in the source checkout.
    var helperPath: String? {
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/dexcast-tablet-host").path,
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("DexCast/tablet/host/.build/release/dexcast-tablet-host").path,
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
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
        p.arguments = ["--codec", codec]
        let out = Pipe()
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
            lastError = "Allow Screen Recording for DexCast in System Settings → Privacy & Security, then start again."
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
            }
            .pickerStyle(.segmented)
            .frame(width: 320)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            if direction == "tabletToMac" {
                TabletViewerPanel(viewer: viewer)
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
                .disabled(tablet.running)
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

/// "Tablet → Mac": runs `dexcast-tablet-host view`, which opens a window showing the tablet's
/// screen and sends clicks, drags, scrolls and typing back to it.
final class TabletViewerController: ObservableObject {
    static let shared = TabletViewerController()

    @Published var running = false
    @Published var statusLine = "Not viewing"
    @Published var lastError = ""
    @Published var stats = ""
    @Published var host = UserDefaults.standard.string(forKey: "tabletViewerHost") ?? ""
    @Published var code = ""

    private var process: Process?
    private var buffer = Data()

    func toggle() { running ? stop() : start() }

    func start() {
        guard process == nil else { return }
        guard let path = TabletMirrorController.shared.helperPath else {
            lastError = "Tablet helper isn't built. Use the CI-built DexCast.app or run scripts/build.zsh."
            return
        }
        let c = code.trimmingCharacters(in: .whitespaces)
        guard c.count == 6, c.allSatisfy(\.isNumber) else {
            lastError = "Type the 6-digit code shown on the tablet."
            return
        }
        let h = host.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(h, forKey: "tabletViewerHost")
        var args = ["view", "--pair-code", c]
        if !h.isEmpty { args += ["--host", h] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let d = fh.availableData
            guard !d.isEmpty else { return }
            DispatchQueue.main.async { self?.consume(d) }
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                out.fileHandleForReading.readabilityHandler = nil
                self.process = nil
                self.running = false
                self.stats = ""
                self.statusLine = "Not viewing"
            }
        }
        do {
            lastError = ""
            try p.run()
            process = p
            running = true
            statusLine = h.isEmpty ? "Looking for the tablet…" : "Connecting to \(h)…"
        } catch {
            lastError = "Couldn't start the viewer: \(error.localizedDescription)"
        }
    }

    func stop() { process?.terminate() }

    private func consume(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...nl)
            guard line.hasPrefix("DEXSTATUS "),
                  let j = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(10).utf8)) as? [String: Any],
                  let event = j["event"] as? String else { continue }
            switch event {
            case "viewer-browsing": statusLine = "Looking for the tablet on this Wi-Fi…"
            case "viewer-connected": statusLine = "Viewing \(j["name"] as? String ?? "tablet")"; lastError = ""
            case "viewer-disconnected": statusLine = "Reconnecting…"
            case "pairing-rejected": lastError = "Wrong pairing code. Check the code on the tablet."
            case "error": lastError = j["message"] as? String ?? "Error"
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
                    Text("Show the Galaxy Tab's screen in a window on this Mac. Click to tap, drag to swipe, scroll, and type.")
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
            HStack(spacing: 10) {
                TextField("Pairing code from the tablet", text: $viewer.code)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 220)
                    .disabled(viewer.running)
                TextField("Tablet IP (blank = find automatically)", text: $viewer.host)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .disabled(viewer.running)
            }
            Button(action: { viewer.toggle() }) {
                Label(viewer.running ? "Stop Viewing" : "View Tablet",
                      systemImage: viewer.running ? "stop.fill" : "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .padding(.vertical, 10).padding(.horizontal, 16)
                    .background(RoundedRectangle(cornerRadius: 10).fill(viewer.running ? Color.red.opacity(0.7) : Color.cyan.opacity(0.7)))
            }
            .buttonStyle(.plain)
            if !viewer.lastError.isEmpty {
                Text(viewer.lastError)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.orange)
            }
            Text("On the tablet: open DexCast Tablet → Share this tablet to the Mac, turn on the DexCast input service in Accessibility settings, tap Start sharing and choose \"Entire screen\". Then type the code shown there. In the viewer window: Esc or right-click = Back, ⌘⇧H = Home, ⌘⇧R = Recent apps. Untested on real devices.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
        .padding(20)
    }
}
