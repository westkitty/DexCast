import SwiftUI
import AppKit

// Confidence release C01 (landing), C02 (command bar), M10 (routines), C18 (versions), C21 (recovery notices).
// The routine model (steps, progress, retry) is Routines.swift, shared with the tablet host and tested on Linux.

/// Runs one routine at a time. Each step is checked first (already true → skipped) and then confirmed by
/// watching the real state it changes, within the step's timeout. Nothing here records or shares.
final class RoutineRunner: ObservableObject {
    static let shared = RoutineRunner()
    @Published private(set) var run: RoutineRun?
    @Published var library: RoutineLibrary
    private var timer: Timer?
    private var stepStarted = Date()
    private static let key = "routineLibrary"

    init() {
        library = (UserDefaults.standard.data(forKey: Self.key)).flatMap { try? JSONDecoder().decode(RoutineLibrary.self, from: $0) } ?? RoutineLibrary()
    }
    private func save() { if let d = try? JSONEncoder().encode(library) { UserDefaults.standard.set(d, forKey: Self.key) } }

    var busy: Bool { run.map { !$0.finished && $0.failure == nil && !$0.states.contains(.canceled) } ?? false }

    /// Double clicks and repeated hotkeys can't start a second run.
    func start(_ r: Routine) {
        guard !busy else { return }
        run = RoutineRun(r)
        advance()
    }
    func cancel() { timer?.invalidate(); timer = nil; run?.cancel() }
    func retry() { guard var r = run, r.retryFailed() else { return }; run = r; advance() }

    private func advance() {
        guard var r = run else { return }
        guard let step = r.next() else {
            run = r
            if r.succeeded { library.lastSuccessful = r.routine.id; save() }
            return
        }
        run = r
        if isTrue(step) { run?.complete(alreadyTrue: true); advance(); return }
        perform(step)
        stepStarted = Date()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if self.isTrue(step) {
                t.invalidate(); self.run?.complete(); self.advance()
            } else if Date().timeIntervalSince(self.stepStarted) > step.timeout {
                t.invalidate(); self.run?.fail(self.whyNot(step))
            }
        }
    }

    private var webcam: WebcamMixerController { WebcamMixerController.shared }
    private var tablet: TabletMirrorController { TabletMirrorController.shared }

    private func isTrue(_ s: RoutineStep) -> Bool {
        switch s {
        case .startWebcam: return webcam.running && webcam.mode != "off"
        case .openMixer: return webcam.windowOpen
        case .waitForLiveOutput: return webcam.outputState == OutputState.sendingFresh.rawValue
        case .castScreen: return tablet.running
        case .viewDevice(let k): return TabletViewers.shared.controller(k).running
        case .privacy(let on): return webcam.running && webcam.privacyOn == on
        case .legacy: return false
        }
    }
    private func perform(_ s: RoutineStep) {
        switch s {
        case .startWebcam: if webcam.mode == "off" { webcam.setMode("mixer") } else { webcam.reconcile() }
        case .openMixer: webcam.openWindow()
        case .waitForLiveOutput: break
        case .castScreen: tablet.start()
        case .viewDevice(let k): TabletViewers.shared.controller(k).start()
        case .privacy(let on): webcam.setPrivacy(on)
        case .legacy(let a):
            AppState.shared.runAction(a)
            // A legacy script can't report back; it counts as started, and its own log says how it went.
            DispatchQueue.main.async { self.timer?.invalidate(); self.run?.complete(); self.advance() }
        }
    }
    private func whyNot(_ s: RoutineStep) -> String {
        switch s {
        case .waitForLiveOutput:
            return webcam.lastError.isEmpty ? "the call isn't getting fresh frames yet (\(webcam.output))" : webcam.lastError
        case .startWebcam, .openMixer: return webcam.lastError.isEmpty ? "the mixer didn't start" : webcam.lastError
        case .castScreen: return tablet.lastError.isEmpty ? "casting didn't start" : tablet.lastError
        case .viewDevice(let k): return TabletViewers.shared.controller(k).lastError.isEmpty ? "the View window didn't open" : TabletViewers.shared.controller(k).lastError
        case .privacy: return "the mixer didn't confirm the change"
        case .legacy: return "the script didn't finish"
        }
    }
}

/// C01: “What do you want to do?”
struct HomeView: View {
    @ObservedObject var webcam = WebcamMixerController.shared
    @ObservedObject var tablet = TabletMirrorController.shared
    @ObservedObject var devices = TabletViewers.shared
    @ObservedObject var runner = RoutineRunner.shared
    @Binding var selectedTab: Int
    @AppStorage("tabletDirection") private var direction = "macToTablet"

    private var phone: String? { devices.keys.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("What do you want to do?").font(.system(size: 22, weight: .bold))
            HStack(spacing: 12) {
                IntentCard(title: "Prepare my call", detail: "Start the webcam mix, open the mixer and check the call gets a live picture.",
                           icon: "video.badge.checkmark", primary: true, disabled: runner.busy ? "A routine is already running" : nil) {
                    runner.start(.prepareCall)
                }
                IntentCard(title: "Cast this Mac's screen", detail: tablet.trustedTabletName.isEmpty ? "To a tablet running DexCast. It shows a pairing code the first time."
                                                                                                     : "To \(tablet.trustedTabletName).",
                           icon: "ipad.landscape", disabled: nil) {
                    direction = "macToTablet"; selectedTab = 4
                }
            }
            HStack(spacing: 12) {
                IntentCard(title: "View or control a device", detail: devices.keys.isEmpty ? "No phone or tablet found yet. Open DexCast on it." :
                            devices.keys.map(TabletViewers.label).joined(separator: ", "),
                           icon: "rectangle.on.rectangle", disabled: nil) {
                    direction = "tabletToMac"; selectedTab = 4
                }
                IntentCard(title: "Open the Webcam Mixer", detail: "Arrange cameras, picture-in-picture and scenes for calls.",
                           icon: "rectangle.3.group", disabled: nil) { webcam.openWindow() }
            }
            if let run = runner.run { RoutineProgress(run: run, runner: runner) }
            SetupReadinessView()
            DisclosureGroup("Routines") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(runner.library.all(phone: phone)) { r in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.name + (runner.library.lastSuccessful == r.id ? "  · last used" : "")).font(.system(size: 13, weight: .semibold))
                                Text("Changes: " + r.affects.joined(separator: "; ")).font(.system(size: 12)).foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Copy Link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(RoutineLink.link(for: r), forType: .string)
                            }
                            .help("Copy \(RoutineLink.link(for: r)) for Apple Shortcuts or a desktop button")
                            Button("Run") { runner.start(r) }.disabled(runner.busy)
                        }
                    }
                    Text("Routines never start recording or share anything by themselves.").font(.system(size: 12)).foregroundColor(.secondary)
                }
                .padding(.top, 6)
            }
            DisclosureGroup("Versions and updates") { UpdateCenterView().padding(.top, 6) }
        }
        .padding(20)
    }
}

struct IntentCard: View {
    let title: String, detail: String, icon: String
    var primary = false
    let disabled: String?
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).font(.system(size: 26)).foregroundColor(primary ? .accentColor : .secondary).frame(width: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundColor(.primary)
                    Text(disabled ?? detail).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(primary ? 0.08 : 0.04)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(primary ? Color.accentColor.opacity(0.6) : Color.clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled != nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(disabled ?? detail)
    }
}

struct RoutineProgress: View {
    let run: RoutineRun
    @ObservedObject var runner: RoutineRunner
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(run.summary).font(.system(size: 13, weight: .semibold))
            ForEach(Array(run.routine.steps.enumerated()), id: \.offset) { k, step in
                HStack(spacing: 8) {
                    Image(systemName: icon(run.states[k])).foregroundColor(color(run.states[k])).frame(width: 16)
                    Text(step.label + (run.states[k] == .alreadyDone ? " (already done)" : "")).font(.system(size: 12))
                }
            }
            HStack {
                if run.failure != nil || run.states.contains(.canceled) { Button("Retry the failed step") { runner.retry() } }
                if runner.busy { Button("Stop") { runner.cancel() } }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
    private func icon(_ s: RoutineRun.StepState) -> String {
        switch s {
        case .pending: return "circle"
        case .running: return "arrow.triangle.2.circlepath"
        case .done, .alreadyDone: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .canceled: return "xmark.circle"
        }
    }
    private func color(_ s: RoutineRun.StepState) -> Color {
        switch s {
        case .done, .alreadyDone: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }
}

/// C02: always visible. What is running, where it goes, and a Stop for each.
struct CommandBar: View {
    @ObservedObject var webcam = WebcamMixerController.shared
    @ObservedObject var tablet = TabletMirrorController.shared
    @ObservedObject var devices = TabletViewers.shared

    var body: some View {
        HStack(spacing: 14) {
            item(icon: webcam.privacyOn ? "eye.slash.fill" : "video.fill",
                 color: webcam.outputState == OutputState.sendingFresh.rawValue ? .red : .secondary,
                 text: webcamText)
            if webcam.running {
                Toggle("Privacy", isOn: Binding(get: { webcam.privacyOn }, set: { webcam.setPrivacy($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .help("The call sees a plain card while this is on")
                Button("Stop Webcam") { webcam.stopAll() }.controlSize(.small)
            }
            Divider().frame(height: 18)
            item(icon: "ipad.landscape", color: tablet.running ? .accentColor : .secondary,
                 text: tablet.running ? (tablet.clientName.isEmpty ? "Casting: waiting for the tablet" : "Casting to \(tablet.clientName)") : "Not casting")
            if tablet.recording { Label("Recording", systemImage: "record.circle.fill").foregroundColor(.red).font(.system(size: 12, weight: .semibold)) }
            if tablet.running { Button("Stop Casting") { tablet.stop() }.controlSize(.small) }
            let viewing = devices.keys.filter { devices.controller($0).running }
            if !viewing.isEmpty {
                Divider().frame(height: 18)
                item(icon: "rectangle.on.rectangle", color: .accentColor, text: "Viewing " + viewing.map(TabletViewers.label).joined(separator: ", "))
                Button("Stop Viewing") { viewing.forEach { devices.controller($0).stop() } }.controlSize(.small)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.primary.opacity(0.05))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Current activity")
    }

    private var webcamText: String {
        guard webcam.running else { return "Webcam: off" }
        switch webcam.outputState {
        case OutputState.sendingFresh.rawValue: return "Webcam: live — \(webcam.receiving.isEmpty ? "the mix" : webcam.receiving)"
        case OutputState.privacy.rawValue: return "Webcam: Privacy card"
        case OutputState.rehearsal.rawValue: return "Webcam: rehearsal (nothing real sent)"
        case OutputState.fallbackCard.rawValue: return "Webcam: camera stopped — card shown"
        default: return "Webcam: \(webcam.output)"
        }
    }
    private func item(icon: String, color: Color, text: String) -> some View {
        Label { Text(text).font(.system(size: 12, weight: .medium)).lineLimit(1) } icon: { Image(systemName: icon).foregroundColor(color) }
    }
}

/// C18: installed versions and safe update paths. Nothing updates by itself.
struct UpdateCenterView: View {
    @ObservedObject var webcam = WebcamMixerController.shared
    @ObservedObject var tablet = TabletMirrorController.shared

    private var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown" }
    private var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—" }
    private var helperVersion: String {
        guard let p = tablet.viewerAppPath, let b = Bundle(path: p) else { return "not installed" }
        return b.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
    }
    private var busy: Bool { webcam.outputState == OutputState.sendingFresh.rawValue || tablet.running }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("DexCast \(appVersion) (build \(build)) · Viewer/Mixer helper \(helperVersion)").font(.system(size: 12))
            Text("The Android app is updated from here over ADB with the APK that matches this Mac version; its data and pairing stay on the device. To roll back, install the previous release's DexCast.app and run Update Android again.")
                .font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Update Android App…") { Task { @MainActor in AndroidUpdater.shared.start() } }
                if busy { Text("A call or cast is live — updating asks first.").font(.system(size: 12)).foregroundColor(.orange) }
            }
        }
    }
}


/// C10: only what is still unresolved, checked against what the mixer and macOS report right now.
/// A step seen working before isn't nagged about while it can't be checked, but shows again if it fails.
struct SetupReadinessView: View {
    @ObservedObject var webcam = WebcamMixerController.shared
    @ObservedObject var tablet = TabletMirrorController.shared
    @AppStorage("setupSeenOK") private var seenRaw = ""

    private var checks: [SetupCheck] {
        let st = webcam.outputState
        return [
            SetupCheck(id: "virtual-camera", title: "Output camera for calls",
                       ok: webcam.needsSetup ? false : (webcam.outputReady ? true : nil),
                       nextStep: webcam.running ? "Install OBS Studio once and start its Virtual Camera one time (see the Webcam page)."
                                                : "Start the webcam mix once so DexCast can check."),
            SetupCheck(id: "mixer-camera-permission", title: "Camera permission for the Webcam Mixer",
                       ok: st == "waitingForPermission" ? false : (st == "sendingFresh" ? true : nil),
                       nextStep: "Allow DexCast Viewer in System Settings ▸ Privacy & Security ▸ Camera.",
                       settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"),
            SetupCheck(id: "accessibility", title: "Let a tablet click and type on this Mac (optional)",
                       ok: tablet.accessibilityGranted,
                       nextStep: "Allow DexCast in System Settings ▸ Privacy & Security ▸ Accessibility.",
                       settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
        ]
    }
    private var seen: Set<String> { Set(seenRaw.split(separator: ",").map(String.init)) }

    var body: some View {
        let open = SetupReadiness.unresolved(checks, seenOK: seen)
        Group {
            if !open.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Still to set up").font(.system(size: 15, weight: .semibold))
                    ForEach(open, id: \.id) { c in
                        HStack(alignment: .top) {
                            Image(systemName: c.ok == false ? "exclamationmark.triangle.fill" : "questionmark.circle")
                                .foregroundColor(c.ok == false ? .orange : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(c.title + (c.ok == nil ? " — not checked yet" : "")).font(.system(size: 13, weight: .semibold))
                                Text(c.nextStep).font(.system(size: 12)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer()
                            if let u = c.settingsURL, let url = URL(string: u) {
                                Button("Open Settings") { NSWorkspace.shared.open(url) }
                            }
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.06)))
            }
        }
        .onAppear { tablet.refreshAccessibility(); remember() }
        .onChange(of: webcam.outputState) { _ in remember() }
        .onChange(of: webcam.needsSetup) { _ in remember() }
    }

    private func remember() {
        let next = SetupReadiness.remember(checks, seenOK: seen)
        let raw = next.sorted().joined(separator: ",")
        if raw != seenRaw { seenRaw = raw }
    }
}
