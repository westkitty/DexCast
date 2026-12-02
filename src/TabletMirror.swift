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

    var body: some View {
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
