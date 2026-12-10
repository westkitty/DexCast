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
                        : (needsSetup ? "No virtual camera yet (one-time setup below)" : (o["error"] as? String ?? "error"))
        }
    }
}

struct WebcamPanel: View {
    @ObservedObject var mixer = WebcamMixerController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(systemName: "web.camera")
                    .font(.system(size: 40))
                    .foregroundColor(.cyan)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Webcam Mixer")
                        .font(.system(size: 22, weight: .black))
                    Text("Mix your phone and tablet cameras, this Mac's camera and the Mac screen into one camera for Zoom, Brave Talk and Jitsi. Single, picture-in-picture, side by side or 2×2, with cut or fade.")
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
            Text("Quickest: on the phone/tablet open DexCast → Camera → Start, then on the Mac use Tablet → Mac → View Tablet. While it shows a camera, that camera is also “OBS Virtual Camera” in Zoom. Use this mixer to combine cameras and the Mac screen. Each phone/tablet shows in one place at a time: adding a device here moves it from its View window to the mixer.")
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
