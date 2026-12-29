#if os(macOS)
import AppKit
import DexMirrorProtocol
import UniformTypeIdentifiers

final class OverlaySheet: NSObject {
    private let titleField = NSTextField(string: "")
    private let subtitle = NSTextField(string: "")
    private let lowerCorner = NSPopUpButton()
    private let markCorner = NSPopUpButton()
    private let markFile = NSTextField(labelWithString: "No watermark selected")
    private let opacity = NSSlider(value: 0.8, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let scale = NSSlider(value: 0.16, minValue: 0.04, maxValue: 0.4, target: nil, action: nil)
    private let headline = NSTextField(string: "")
    private let subtext = NSTextField(string: "")
    private let alert = NSAlert()
    private var pngPath: String?

    func show(in window: NSWindow, overlays: MixOverlays?, completion: @escaping (MixOverlays) -> Void) {
        alert.messageText = "Effects & Overlays · Static & BRB"
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "Cancel")

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 9
        root.frame = NSRect(x: 0, y: 0, width: 430, height: 440)
        root.autoresizingMask = [.width, .height]

        titleField.stringValue = overlays?.lowerThird?.title ?? ""
        subtitle.stringValue = overlays?.lowerThird?.subtitle ?? ""
        configureCorner(lowerCorner, selected: overlays?.lowerThird?.corner ?? .bottomLeft)
        configureCorner(markCorner, selected: overlays?.watermark?.corner ?? .topRight)
        headline.stringValue = overlays?.brbCard?.headline ?? ""
        headline.placeholderString = "Be right back"
        subtext.stringValue = overlays?.brbCard?.subtext ?? ""
        opacity.doubleValue = overlays?.watermark?.opacity ?? 0.8
        scale.doubleValue = overlays?.watermark?.scale ?? 0.16
        pngPath = overlays?.watermark?.path
        showFile()

        let choose = NSButton(title: "Choose PNG…", target: self, action: #selector(pickFile))
        configure(choose, label: "Choose PNG", help: "Choose a watermark image up to 4096 pixels per side")
        let clear = NSButton(title: "Remove", target: self, action: #selector(removeFile))
        configure(clear, label: "Remove watermark", help: "Remove the watermark from this scene")
        let fileButtons = NSStackView(views: [choose, clear])
        fileButtons.spacing = 8

        root.addArrangedSubview(heading("Lower third"))
        root.addArrangedSubview(row("Title", titleField, help: "Name shown on the picture. Leave both lines blank to hide."))
        root.addArrangedSubview(row("Subtitle", subtitle, help: "Optional line below the title"))
        root.addArrangedSubview(row("Corner", lowerCorner, help: "Place the lower third in this corner"))
        root.addArrangedSubview(heading("Watermark"))
        root.addArrangedSubview(row("PNG file", fileButtons))
        markFile.font = .systemFont(ofSize: 12)
        markFile.lineBreakMode = .byTruncatingMiddle
        markFile.widthAnchor.constraint(lessThanOrEqualToConstant: 410).isActive = true
        root.addArrangedSubview(markFile)
        root.addArrangedSubview(row("Corner", markCorner, help: "Place the watermark in this corner"))
        root.addArrangedSubview(row("Opacity", opacity, help: "How visible the watermark is"))
        root.addArrangedSubview(row("Size", scale, help: "How much of the picture the watermark covers"))
        root.addArrangedSubview(heading("Be right back"))
        root.addArrangedSubview(row("Headline", headline, help: "Title on the Be Right Back card"))
        root.addArrangedSubview(row("Subtext", subtext, help: "Optional sentence below the headline"))
        alert.accessoryView = root

        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn else { return }
            let title = self.value(self.titleField)
            let subtitle = self.value(self.subtitle)
            let lower: MixOverlays.LowerThird? = title == nil && subtitle == nil ? nil :
                MixOverlays.LowerThird(title: title, subtitle: subtitle, corner: self.corner(self.lowerCorner))
            let watermark = self.pngPath.map {
                MixOverlays.Watermark(path: $0, corner: self.corner(self.markCorner),
                                      opacity: self.opacity.doubleValue, scale: self.scale.doubleValue)
            }
            completion(MixOverlays(lowerThird: lower, watermark: watermark, brbCard: .init(
                headline: self.value(self.headline), subtext: self.value(self.subtext), enabled: overlays?.brbCard?.enabled), facade: overlays?.facade))
        }
    }

    private func heading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func row(_ title: String, _ view: NSView, help: String? = nil) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.widthAnchor.constraint(equalToConstant: 95).isActive = true
        if let control = view as? NSControl { configure(control, label: title, help: help) }
        if view is NSTextField || view is NSSlider { view.widthAnchor.constraint(equalToConstant: 296).isActive = true }
        let row = NSStackView(views: [label, view])
        row.spacing = 8
        return row
    }

    private func configure(_ control: NSControl, label: String, help: String?) {
        control.font = .systemFont(ofSize: 12)
        control.setAccessibilityLabel(label)
        control.toolTip = help
    }

    private func configureCorner(_ popup: NSPopUpButton, selected: PipCorner) {
        popup.addItems(withTitles: ["Top left", "Top right", "Bottom left", "Bottom right"])
        popup.selectItem(at: PipCorner.allCases.firstIndex(of: selected) ?? 0)
    }

    private func corner(_ popup: NSPopUpButton) -> PipCorner {
        PipCorner.allCases[max(0, popup.indexOfSelectedItem)]
    }

    private func value(_ field: NSTextField) -> String? {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(240))
    }

    @objc private func pickFile() {
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = [.png]
        dialog.allowsMultipleSelection = false
        dialog.canChooseDirectories = false
        dialog.prompt = "Use PNG"
        dialog.begin { result in
            guard result == .OK, let url = dialog.url else { return }
            guard MixerOverlays.png(url.path) != nil else {
                self.markFile.stringValue = "Use a PNG up to 4096 × 4096 pixels and 16 MB."
                return
            }
            self.pngPath = url.path
            self.showFile()
        }
    }

    @objc private func removeFile() { pngPath = nil; showFile() }

    private func showFile() {
        markFile.stringValue = pngPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "No watermark selected"
        markFile.toolTip = pngPath
    }
}
#endif
