#if os(macOS)
import AppKit
import DexMirrorProtocol

/// v8.8: the small "Adjust this feed" window opened from a tile's ⋯ menu: colour grading / mixing and
/// transform numbers for ONE slot. Changes apply live (and go to Zoom); the scene is saved as they change.
final class LookPanelController: NSObject, NSWindowDelegate {
    private(set) var slot = 0
    private var panel: NSPanel?
    var look: (Int) -> TileLook = { _ in TileLook() }
    var apply: (Int, TileLook) -> Void = { _, _ in }
    var title: (Int) -> String = { "Tile \($0)" }
    private var sliders: [String: NSSlider] = [:]
    private var values: [String: NSTextField] = [:]
    private let fitPicker = NSSegmentedControl(labels: ["Auto", "Fill", "Fit", "Stretch"], trackingMode: .selectOne, target: nil, action: nil)
    private let rotateLabel = NSTextField(labelWithString: "0°")
    private let flipH = NSButton(checkboxWithTitle: "Flip horizontal (mirror)", target: nil, action: nil)
    private let flipV = NSButton(checkboxWithTitle: "Flip vertical", target: nil, action: nil)
    private let hidden = NSButton(checkboxWithTitle: "Hide this feed (black tile)", target: nil, action: nil)
    private let heading = NSTextField(labelWithString: "")

    private struct Row { let key: String; let name: String; let lo: Double; let hi: Double; let neutral: Double; let percent: Bool }
    private static let colorRows: [Row] = [
        Row(key: "brightness", name: "Brightness", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "contrast", name: "Contrast", lo: 0, hi: 2, neutral: 1, percent: true),
        Row(key: "saturation", name: "Saturation", lo: 0, hi: 2, neutral: 1, percent: true),
        Row(key: "gamma", name: "Gamma", lo: 0.25, hi: 4, neutral: 1, percent: true),
        Row(key: "hue", name: "Hue", lo: -180, hi: 180, neutral: 0, percent: false),
        Row(key: "warmth", name: "Warmth", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "opacity", name: "Opacity", lo: 0, hi: 1, neutral: 1, percent: true),
    ]
    private static let transformRows: [Row] = [
        Row(key: "zoom", name: "Zoom", lo: TileLook.minZoom, hi: 4, neutral: 1, percent: true),
        Row(key: "panX", name: "Move left / right", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "panY", name: "Move up / down", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "cropLeft", name: "Crop left", lo: 0, hi: 0.45, neutral: 0, percent: true),
        Row(key: "cropRight", name: "Crop right", lo: 0, hi: 0.45, neutral: 0, percent: true),
        Row(key: "cropTop", name: "Crop top", lo: 0, hi: 0.45, neutral: 0, percent: true),
        Row(key: "cropBottom", name: "Crop bottom", lo: 0, hi: 0.45, neutral: 0, percent: true),
    ]

    func show(slot: Int, near window: NSWindow?) {
        self.slot = slot
        if panel == nil { build() }
        sync()
        if let p = panel {
            if !p.isVisible, let w = window { p.setFrameTopLeftPoint(NSPoint(x: w.frame.maxX - p.frame.width - 20, y: w.frame.maxY - 40)) }
            p.makeKeyAndOrderFront(nil)
        }
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    func refreshIfShowing() { if isVisible { sync() } }

    private func build() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Adjust this feed"
        p.isFloatingPanel = true
        p.isReleasedWhenClosed = false
        p.delegate = self
        panel = p

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 6
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        root.addArrangedSubview(heading)
        let tip = NSTextField(wrappingLabelWithString: "Drag the picture in the mixer to move it; scroll or pinch to zoom. Double-click puts zoom and position back.")
        tip.font = .systemFont(ofSize: 11); tip.textColor = .secondaryLabelColor; tip.preferredMaxLayoutWidth = 380
        root.addArrangedSubview(tip)

        root.addArrangedSubview(section("Colour"))
        for r in Self.colorRows { root.addArrangedSubview(sliderRow(r)) }
        root.addArrangedSubview(buttons([("Reset colour", #selector(resetColor))]))

        root.addArrangedSubview(section("Transform"))
        fitPicker.target = self; fitPicker.action = #selector(fitChanged)
        root.addArrangedSubview(line([label("Fit"), fitPicker]))
        let rotL = NSButton(title: "⟲ Rotate left", target: self, action: #selector(rotateLeft))
        let rotR = NSButton(title: "⟳ Rotate right", target: self, action: #selector(rotateRight))
        root.addArrangedSubview(line([label("Rotate"), rotL, rotR, rotateLabel]))
        flipH.target = self; flipH.action = #selector(flipChanged)
        flipV.target = self; flipV.action = #selector(flipChanged)
        root.addArrangedSubview(line([flipH, flipV]))
        for r in Self.transformRows { root.addArrangedSubview(sliderRow(r)) }
        hidden.target = self; hidden.action = #selector(hiddenChanged)
        root.addArrangedSubview(hidden)
        root.addArrangedSubview(buttons([("Reset transform", #selector(resetTransform)), ("Reset everything for this feed", #selector(resetAll))]))

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = root
        let content = NSView()
        p.contentView = content
        content.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: content.topAnchor), scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: scroll.contentView.topAnchor), root.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
        ])
        // Top-down scrolling.
        scroll.contentView = FlippedClipView()
        scroll.documentView = root
        root.topAnchor.constraint(equalTo: scroll.contentView.topAnchor).isActive = true
        root.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor).isActive = true
    }

    private func section(_ s: String) -> NSTextField {
        let l = NSTextField(labelWithString: s); l.font = .systemFont(ofSize: 13, weight: .bold); return l
    }
    private func label(_ s: String) -> NSTextField { let l = NSTextField(labelWithString: s); l.font = .systemFont(ofSize: 12); return l }
    private func line(_ v: [NSView]) -> NSStackView { let s = NSStackView(views: v); s.orientation = .horizontal; s.spacing = 8; return s }
    private func buttons(_ items: [(String, Selector)]) -> NSStackView {
        line(items.map { t, a in let b = NSButton(title: t, target: self, action: a); b.bezelStyle = .rounded; return b })
    }

    private func sliderRow(_ r: Row) -> NSView {
        let name = label(r.name)
        name.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let s = NSSlider(value: r.neutral, minValue: r.lo, maxValue: r.hi, target: self, action: #selector(sliderChanged(_:)))
        s.isContinuous = true
        s.identifier = NSUserInterfaceItemIdentifier(r.key)
        s.widthAnchor.constraint(equalToConstant: 190).isActive = true
        let v = NSTextField(labelWithString: "")
        v.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        v.alignment = .right
        v.widthAnchor.constraint(equalToConstant: 52).isActive = true
        sliders[r.key] = s; values[r.key] = v
        return line([name, s, v])
    }

    private func get(_ l: TileLook, _ key: String) -> Double {
        switch key {
        case "brightness": return l.brightness
        case "contrast": return l.contrast
        case "saturation": return l.saturation
        case "gamma": return l.gamma
        case "hue": return l.hue
        case "warmth": return l.warmth
        case "opacity": return l.opacity
        case "zoom": return l.zoom
        case "panX": return l.panX
        case "panY": return l.panY
        case "cropLeft": return l.cropLeft
        case "cropRight": return l.cropRight
        case "cropTop": return l.cropTop
        case "cropBottom": return l.cropBottom
        default: return 0
        }
    }

    private func set(_ l: inout TileLook, _ key: String, _ v: Double) {
        switch key {
        case "brightness": l.brightness = v
        case "contrast": l.contrast = v
        case "saturation": l.saturation = v
        case "gamma": l.gamma = v
        case "hue": l.hue = v
        case "warmth": l.warmth = v
        case "opacity": l.opacity = v
        case "zoom": l.zoom = v
        case "panX": l.panX = v
        case "panY": l.panY = v
        case "cropLeft": l.cropLeft = v
        case "cropRight": l.cropRight = v
        case "cropTop": l.cropTop = v
        case "cropBottom": l.cropBottom = v
        default: break
        }
    }

    func sync() {
        let l = look(slot)
        heading.stringValue = title(slot)
        for r in Self.colorRows + Self.transformRows {
            let v = get(l, r.key)
            sliders[r.key]?.doubleValue = v
            values[r.key]?.stringValue = r.percent ? "\(Int((v * 100).rounded())) %" : "\(Int(v.rounded()))°"
        }
        fitPicker.selectedSegment = LookFit.allCases.firstIndex(of: l.fit) ?? 0
        rotateLabel.stringValue = "\(l.rotation)°"
        flipH.state = l.flipH ? .on : .off
        flipV.state = l.flipV ? .on : .off
        hidden.state = l.hidden ? .on : .off
    }

    private func change(_ f: (inout TileLook) -> Void) {
        var l = look(slot)
        f(&l)
        apply(slot, l)
        sync()
    }

    @objc private func sliderChanged(_ s: NSSlider) {
        guard let key = s.identifier?.rawValue else { return }
        change { self.set(&$0, key, s.doubleValue) }
    }
    @objc private func fitChanged() { change { $0.fit = LookFit.allCases[max(0, self.fitPicker.selectedSegment)] } }
    @objc private func rotateLeft() { change { $0.rotation = ($0.rotation + 270) % 360 } }
    @objc private func rotateRight() { change { $0.rotation = ($0.rotation + 90) % 360 } }
    @objc private func flipChanged() { change { $0.flipH = self.flipH.state == .on; $0.flipV = self.flipV.state == .on } }
    @objc private func hiddenChanged() { change { $0.hidden = self.hidden.state == .on } }
    @objc private func resetColor() { change { $0.resetColor() } }
    @objc private func resetTransform() { change { $0.resetTransform() } }
    @objc private func resetAll() { change { $0 = TileLook() } }
}
#endif
