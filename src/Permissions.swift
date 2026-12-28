import SwiftUI
import AppKit
import CoreGraphics
import AVFoundation

/// Camera sources and screen sharing are independent. An output-only OBS
/// extension must never be presented as a physical camera facing the user.
enum CaptureSetup {
    enum CameraState: Equatable {
        case noCamera, request, allowed, denied, restricted
    }
    struct CameraChoice: Equatable {
        let name: String
        let model: String
    }
    static func isPhysical(_ camera: CameraChoice) -> Bool {
        let identity = (camera.name + " " + camera.model).lowercased()
        return !identity.contains("virtual camera")
            && !identity.contains("camera extension") && !identity.contains("obs-camera")
    }
    static func cameraState(choices: [CameraChoice], authorization: AVAuthorizationStatus) -> CameraState {
        guard choices.contains(where: isPhysical) else { return .noCamera }
        switch authorization {
        case .authorized: return .allowed
        case .notDetermined: return .request
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .restricted
        }
    }
    static func cameraChoices() -> [CameraChoice] {
        var types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera]
        if #available(macOS 14, *) {
            types += [.external, .continuityCamera]
        } else {
            types += [.externalUnknown]
        }
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified)
            .devices.map { CameraChoice(name: $0.localizedName, model: $0.modelID) }
    }
    static func openScreenSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
    static func openCameraSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct CaptureSetupPanel: View {
    var showScreen = true
    var showCamera = true
    var openMixer: (() -> Void)?
    @ObservedObject private var tablet = TabletMirrorController.shared
    @State private var cam: CaptureSetup.CameraState = .noCamera
    @State private var screenAsked = false
    @State private var cameraBusy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Camera and sharing setup", systemImage: "checklist").font(.headline)
                .accessibilityAddTraits(.isHeader)
            if showCamera {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Show yourself in a call").font(.subheadline.weight(.semibold))
                    Text(cameraHint).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 12) {
                        if cam == .request {
                            Button(cameraBusy ? "Waiting for macOS…" : "Request Camera Access") { requestCamera() }
                                .disabled(cameraBusy)
                        } else if cam == .denied {
                            Button("Open Camera Settings") { CaptureSetup.openCameraSettings() }
                        }
                        if let openMixer { Button("Open Mixer") { openMixer() } }
                        Button("Check Again") { refresh() }
                    }
                    if cam == .noCamera {
                        Text("Android: DexCast → Use as a webcam → Start front camera (selfie). Mac: open the mixer and choose Add Android camera. No Mac camera permission is needed for an Android feed.")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if showScreen {
                if showCamera { Divider() }
                VStack(alignment: .leading, spacing: 5) {
                    Text("Share this Mac’s screen").font(.subheadline.weight(.semibold))
                    Text(tablet.screenAccessGranted ? "Screen Recording is allowed. Connect first, then choose Start Sharing when you’re ready."
                        : "Pairing doesn’t need permission. To send the Mac’s screen, macOS needs Screen Recording access.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !tablet.screenAccessGranted {
                        HStack(spacing: 12) {
                            Button("Request Screen Recording") {
                                screenAsked = true
                                tablet.requestScreenAccess()
                            }
                            Button("Open Screen Recording Settings") { CaptureSetup.openScreenSettings() }
                            Button("Check Again") { refresh() }
                        }
                        if screenAsked {
                            Text("If DexCast isn’t listed, click + in Screen & System Audio Recording and pick Applications → DexCast. If macOS asks, quit and reopen DexCast. The app won’t share automatically.")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.08)))
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var cameraHint: String {
        switch cam {
        case .noCamera: return "macOS sees no physical camera. OBS Virtual Camera is the output for calls, not a webcam. Use an Android camera or plug in a USB webcam."
        case .request: return "A camera is available. Request access once; this won’t start recording or sharing."
        case .allowed: return "Camera access is allowed. Choose the camera as a mixer input."
        case .denied: return "Camera access is off. Turn on DexCast or DexCast Viewer in Privacy & Security → Camera."
        case .restricted: return "macOS is restricting camera access. Check any device restrictions, or use an Android camera as the mixer input."
        }
    }

    private func refresh() {
        tablet.refreshScreenAccess()
        if showCamera {
            cam = CaptureSetup.cameraState(choices: CaptureSetup.cameraChoices(), authorization: AVCaptureDevice.authorizationStatus(for: .video))
        }
    }

    private func requestCamera() {
        refresh()
        guard cam == .request, !cameraBusy else { return }
        cameraBusy = true
        AVCaptureDevice.requestAccess(for: .video) { _ in
            DispatchQueue.main.async {
                cameraBusy = false
                refresh()
            }
        }
    }
}
