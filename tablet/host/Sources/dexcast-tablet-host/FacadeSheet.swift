#if os(macOS)
import AppKit
import DexMirrorProtocol
import UniformTypeIdentifiers

/// Native controls for the portable Facade design. Explicit opt-in and local media only.
final class FacadeSheet: NSObject {
    private let alert = NSAlert()
    private let enabled = NSButton(checkboxWithTitle: "Enable Dex Facade for this session", target: nil, action: nil)
    private let faceSafe = NSButton(checkboxWithTitle: "Face-safe: keep the central area clear", target: nil, action: nil)
    private let paused = NSButton(checkboxWithTitle: "Pause cue and breathing animation", target: nil, action: nil)
    private let stage = NSPopUpButton()
    private let cue = NSPopUpButton()
    private let file = NSTextField(labelWithString: "")
    private var imagePath: String?

    func show(in window: NSWindow, settings: FacadeSettings?, isDraft: Bool,
              completion: @escaping (FacadeSettings) -> Void) {
        let current = settings ?? FacadeSettings()
        enabled.state = current.enabled ? .on : .off
        faceSafe.state = current.faceSafe ? .on : .off
        paused.state = current.paused ? .on : .off
        stage.addItems(withTitles: FacadeSettings.Stage.allCases.map(\.title))
        stage.selectItem(at: FacadeSettings.Stage.allCases.firstIndex(of: current.stage) ?? 0)
        cue.addItems(withTitles: ["Automatic cues"] + FacadeSettings.ManualCue.allCases.map(\.title))
        cue.selectItem(at: current.manualCue.flatMap { FacadeSettings.ManualCue.allCases.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
        imagePath = current.imagePath
        updateFile()
        alert.messageText = "Dex Facade · Effects & Overlays"
        alert.informativeText = isDraft ? "Changes appear in the draft preview. Go Live applies them to the call." :
            "Changes will appear in the mixer output. Hide Facade Now removes this layer immediately."
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.frame = NSRect(x: 0, y: 0, width: 380, height: 275)
        root.addArrangedSubview(enabled)
        root.addArrangedSubview(faceSafe)
        root.addArrangedSubview(paused)
        let stageLabel = NSTextField(labelWithString: "Sequence stage")
        stage.setAccessibilityLabel("Facade sequence stage")
        root.addArrangedSubview(NSStackView(views: [stageLabel, stage]))
        cue.setAccessibilityLabel("Facade manual cue")
        root.addArrangedSubview(NSStackView(views: [NSTextField(labelWithString: "Visual cue"), cue]))
        let pick = NSButton(title: "Choose PNG…", target: self, action: #selector(pickImage))
        let remove = NSButton(title: "Use procedural CRT", target: self, action: #selector(removeImage))
        root.addArrangedSubview(NSStackView(views: [pick, remove]))
        file.lineBreakMode = .byTruncatingMiddle
        file.widthAnchor.constraint(lessThanOrEqualToConstant: 370).isActive = true
        root.addArrangedSubview(file)
        alert.accessoryView = root
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            completion(FacadeSettings(enabled: self.enabled.state == .on,
                                      stage: FacadeSettings.Stage.allCases[max(0, self.stage.indexOfSelectedItem)],
                                      faceSafe: self.faceSafe.state == .on,
                                      paused: self.paused.state == .on, imagePath: self.imagePath,
                                      manualCue: self.cue.indexOfSelectedItem > 0 ? FacadeSettings.ManualCue.allCases[self.cue.indexOfSelectedItem - 1] : nil))
        }
    }

    @objc private func pickImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "Use PNG"
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            guard MixerOverlays.png(url.path) != nil else {
                self.file.stringValue = "Choose a readable PNG up to 4096 × 4096 and 16 MB."
                return
            }
            self.imagePath = url.path
            self.updateFile()
        }
    }

    @objc private func removeImage() { imagePath = nil; updateFile() }

    private func updateFile() {
        file.stringValue = imagePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Procedural CRT (no external assets needed)"
        file.toolTip = imagePath
    }
}
#endif
