#if os(macOS)
import AppKit
import DexMirrorProtocol

/// v8.8 (v8.10 regrouped): the small "Adjust this feed" window opened from a tile's ⋯ menu: colour grading / mixing and
/// transform numbers for ONE slot. Changes apply live (and go to Zoom); the scene is saved as they change.
final class LookPanelController: NSObject, NSWindowDelegate {
    private(set) var slot = 0
    private var panel: NSPanel?
    var look: (Int) -> TileLook = { _ in TileLook() }
    var matchColor: (Int) -> Void = { _ in }
    var canMatchColor: (Int) -> Bool = { _ in false }
    private let matchButton = NSButton(title: "Match color to main", target: nil, action: nil)
    var apply: (Int, TileLook) -> Void = { _, _ in }
    var onHueAnimation: (Int, HueMotion?) -> Void = { _, _ in }
    var title: (Int) -> String = { "Tile \($0)" }
    /// v8.10: the tile's framing, so this panel and the ⋯ menu show and set the same one Framing choice.
    var framing: (Int) -> MixFraming? = { _ in nil }
    var setFraming: (Int, TileFramingChoice) -> Void = { _, _ in }
    private var sliders: [String: NSSlider] = [:]
    private var values: [String: NSTextField] = [:]
    private let fitPicker = NSSegmentedControl(labels: TileFramingChoice.allCases.map { $0.title.components(separatedBy: " (").first ?? $0.title },
                                               trackingMode: .selectOne, target: nil, action: nil)
    private let rotateLabel = NSTextField(labelWithString: "0°")
    private let flipH = NSButton(checkboxWithTitle: "Flip horizontal (mirror)", target: nil, action: nil)
    private let flipV = NSButton(checkboxWithTitle: "Flip vertical", target: nil, action: nil)
    private let hidden = NSButton(checkboxWithTitle: "Hide this feed (black tile)", target: nil, action: nil)
    private let heading = NSTextField(labelWithString: "")

    private struct Row {
        let key: String; let name: String; let lo: Double; let hi: Double; let neutral: Double; let readout: LookReadout
        init(key: String, name: String, lo: Double, hi: Double, neutral: Double, percent: Bool, readout: LookReadout? = nil) {
            self.key = key; self.name = name; self.lo = lo; self.hi = hi; self.neutral = neutral
            self.readout = readout ?? (percent ? .percent : .degrees)
        }
    }
    private static let colorRows: [Row] = [
        Row(key: "brightness", name: "Brightness", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "contrast", name: "Contrast", lo: 0, hi: 2, neutral: 1, percent: true),
        Row(key: "saturation", name: "Saturation", lo: 0, hi: 2, neutral: 1, percent: true),
        Row(key: "gamma", name: "Gamma", lo: 0.25, hi: 4, neutral: 1, percent: false, readout: .factor),
        Row(key: "hue", name: "Hue", lo: -180, hi: 180, neutral: 0, percent: false),
        Row(key: "warmth", name: "Warmth", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "opacity", name: "Opacity", lo: 0, hi: 1, neutral: 1, percent: true),
    ]
    private static let positionRows: [Row] = [
        Row(key: "zoom", name: "Zoom", lo: TileLook.minZoom, hi: 4, neutral: 1, percent: true),
        Row(key: "panX", name: "Move left / right", lo: -1, hi: 1, neutral: 0, percent: true),
        Row(key: "panY", name: "Move up / down", lo: -1, hi: 1, neutral: 0, percent: true),
    ]
    private static let cropRows: [Row] = [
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
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 680),
                        styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        p.title = "Adjust this feed"
        p.isFloatingPanel = true
        p.isReleasedWhenClosed = false
        p.delegate = self
        panel = p

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false

        heading.font = .systemFont(ofSize: 14, weight: .semibold)
        root.addArrangedSubview(heading)
        let tip = NSTextField(wrappingLabelWithString: "Drag the picture in the mixer to move it; scroll or pinch to zoom. Double-click puts zoom and position back.")
        tip.font = .systemFont(ofSize: 12); tip.textColor = .secondaryLabelColor; tip.preferredMaxLayoutWidth = 380
        root.addArrangedSubview(tip)

        // v8.10: four clear groups, each with its own reset; every slider has a ↺ to put just that one back.
        group(root, "Color and mixing", rows: Self.colorRows, reset: ("Reset color", #selector(resetColor)))
        root.addArrangedSubview(line([fixed(label("Hue motion · Draft")), buttons([
            ("Slow Drift", #selector(slowHue)), ("Keyframes…", #selector(editHueMotion)),
            ("Stop / Reset", #selector(stopHueMotion)),
        ])]))
        matchButton.target = self
        matchButton.action = #selector(matchColorClicked)
        matchButton.font = .systemFont(ofSize: 12)
        matchButton.setAccessibilityLabel("Match color to main")
        matchButton.toolTip = "Match brightness, contrast, and warmth to the main camera"
        root.addArrangedSubview(line([fixed(label("")), matchButton]))

        group(root, "Framing and rotation", rows: [], reset: nil)
        fitPicker.target = self; fitPicker.action = #selector(fitChanged)
        fitPicker.setAccessibilityLabel("Framing")
        fitPicker.toolTip = "Auto picks for you · Fill crops the edges · Fit shows the whole picture · Stretch fills without cropping"
        root.addArrangedSubview(line([fixed(label("Framing")), fitPicker]))
        let rotL = NSButton(title: "Rotate left", target: self, action: #selector(rotateLeft))
        let rotR = NSButton(title: "Rotate right", target: self, action: #selector(rotateRight))
        rotL.image = Symbols.image("rotate.left", .labelColor, pointSize: 12, label: "Rotate left"); rotL.imagePosition = .imageLeading
        rotR.image = Symbols.image("rotate.right", .labelColor, pointSize: 12, label: "Rotate right"); rotR.imagePosition = .imageLeading
        rotateLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        root.addArrangedSubview(line([fixed(label("Rotate")), rotL, rotR, rotateLabel]))
        flipH.target = self; flipH.action = #selector(flipChanged)
        flipV.target = self; flipV.action = #selector(flipChanged)
        root.addArrangedSubview(line([fixed(label("")), flipH, flipV]))
        hidden.target = self; hidden.action = #selector(hiddenChanged)
        root.addArrangedSubview(line([fixed(label("")), hidden]))

        group(root, "Position and zoom", rows: Self.positionRows, reset: ("Reset position and zoom", #selector(resetPosition)))
        group(root, "Crop", rows: Self.cropRows, reset: ("Reset crop", #selector(resetCrop)))

        root.addArrangedSubview(separator())
        root.addArrangedSubview(buttons([("Reset everything for this feed", #selector(resetAll))]))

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
    private func fixed(_ l: NSTextField) -> NSTextField { l.widthAnchor.constraint(equalToConstant: 130).isActive = true; return l }
    private func separator() -> NSBox {
        let b = NSBox(); b.boxType = .separator
        b.widthAnchor.constraint(equalToConstant: 430).isActive = true
        return b
    }
    /// A titled group: separator, heading, slider rows, and an optional group reset button.
    private func group(_ root: NSStackView, _ title: String, rows: [Row], reset: (String, Selector)?) {
        if let last = root.arrangedSubviews.last { root.setCustomSpacing(14, after: last) }
        root.addArrangedSubview(separator())
        let h = section(title)
        root.addArrangedSubview(h)
        root.setCustomSpacing(6, after: h)
        for r in rows { root.addArrangedSubview(sliderRow(r)) }
        if let reset = reset { root.addArrangedSubview(line([fixed(label("")), buttons([reset])])) }
    }
    private func line(_ v: [NSView]) -> NSStackView { let s = NSStackView(views: v); s.orientation = .horizontal; s.spacing = 8; return s }
    private func buttons(_ items: [(String, Selector)]) -> NSStackView {
        line(items.map { t, a in let b = NSButton(title: t, target: self, action: a); b.bezelStyle = .rounded; return b })
    }

    private func sliderRow(_ r: Row) -> NSView {
        let name = fixed(label(r.name))
        let s = NSSlider(value: r.neutral, minValue: r.lo, maxValue: r.hi, target: self, action: #selector(sliderChanged(_:)))
        s.isContinuous = true
        s.identifier = NSUserInterfaceItemIdentifier(r.key)
        s.widthAnchor.constraint(equalToConstant: 190).isActive = true
        s.setAccessibilityLabel(r.name)
        let v = NSTextField(labelWithString: "")
        v.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        v.alignment = .right
        v.widthAnchor.constraint(equalToConstant: 56).isActive = true
        v.setAccessibilityLabel("\(r.name) value")
        let undo = NSButton(title: "", target: self, action: #selector(resetOne(_:)))
        undo.bezelStyle = .inline; undo.isBordered = false
        undo.image = Symbols.image("arrow.counterclockwise", .secondaryLabelColor, pointSize: 12, label: "Reset \(r.name)")
        if undo.image == nil { undo.title = "↺" }
        undo.identifier = NSUserInterfaceItemIdentifier(r.key)
        undo.toolTip = "Put \(r.name.lowercased()) back to normal"
        undo.setAccessibilityLabel("Reset \(r.name)")
        undo.widthAnchor.constraint(equalToConstant: 24).isActive = true
        sliders[r.key] = s; values[r.key] = v
        return line([name, s, v, undo])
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

    @objc private func slowHue() { onHueAnimation(slot, .slowDrift); sync() }
    @objc private func stopHueMotion() { onHueAnimation(slot, nil); sync() }

    @objc private func editHueMotion() {
        guard let panel else { return }
        let selectedSlot = slot
        let current = look(slot).hueMotion ?? .slowDrift
        let keyField = NSTextField(string: current.keys.map { "\($0.fraction):\($0.degrees)" }.joined(separator: ", "))
        let durationField = NSTextField(string: String(current.duration))
        keyField.setAccessibilityLabel("Fraction and angle pairs")
        durationField.setAccessibilityLabel("Duration in seconds")
        let repeatBox = NSButton(checkboxWithTitle: "Repeat", target: nil, action: nil)
        repeatBox.state = current.repeating ? .on : .off
        let curve = NSPopUpButton()
        curve.addItems(withTitles: ["Smooth", "Linear"])
        curve.selectItem(at: current.curve == .smooth ? 0 : 1)
        curve.setAccessibilityLabel("Easing")
        let controls = NSStackView(views: [
            label("Keyframes: fraction:degrees (0–1, up to ±30°)"), keyField,
            label("Duration: 2–120 seconds"), durationField, repeatBox, curve,
        ])
        controls.orientation = .vertical; controls.alignment = .leading
        keyField.widthAnchor.constraint(equalToConstant: 340).isActive = true
        durationField.widthAnchor.constraint(equalToConstant: 110).isActive = true
        let sheet = NSAlert()
        sheet.messageText = "Program hue in Draft"
        sheet.informativeText = "Start at 0 and end at 1. Repeating curves need matching endpoint angles. Go Live is separate."
        sheet.accessoryView = controls
        sheet.addButton(withTitle: "Preview"); sheet.addButton(withTitle: "Cancel")
        sheet.beginSheetModal(for: panel) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn, self.slot == selectedSlot else { return }
            let fields = keyField.stringValue.split(separator: ",", omittingEmptySubsequences: false)
            let keys = fields.compactMap { part -> HueMotion.Key? in
                let values = part.split(separator: ":", omittingEmptySubsequences: false)
                guard values.count == 2,
                      let time = Double(values[0].trimmingCharacters(in: .whitespaces)),
                      let angle = Double(values[1].trimmingCharacters(in: .whitespaces)) else { return nil }
                return HueMotion.Key(time, angle)
            }
            guard let duration = Double(durationField.stringValue.trimmingCharacters(in: .whitespaces)),
                  keys.count == fields.count,
                  let motion = HueMotion(duration: duration, repeating: repeatBox.state == .on,
                                         curve: curve.indexOfSelectedItem == 1 ? .linear : .smooth, keys: keys) else {
                DispatchQueue.main.async {
                    let problem = NSAlert()
                    problem.messageText = "Hue keyframes not applied"
                    problem.informativeText = "Use increasing fractions from 0 to 1, angles within ±30°, and a duration of 2–120 seconds."
                    if panel.attachedSheet == nil { problem.beginSheetModal(for: panel) }
                }
                return
            }
            self.onHueAnimation(selectedSlot, motion); self.sync()
        }
    }

    @objc private func matchColorClicked() { matchColor(slot) }

    func sync() {
        matchButton.isEnabled = canMatchColor(slot)
        let l = look(slot)
        heading.stringValue = title(slot)
        for r in Self.allRows {
            let v = get(l, r.key)
            sliders[r.key]?.doubleValue = v
            values[r.key]?.stringValue = r.readout.text(v)
        }
        fitPicker.selectedSegment = TileFramingChoice.allCases.firstIndex(of: TileFramingChoice.current(look: l, framing: framing(slot))) ?? 0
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
    @objc private func fitChanged() {
        let c = TileFramingChoice.allCases[max(0, fitPicker.selectedSegment)]
        setFraming(slot, c)
        sync()
    }
    private static var allRows: [Row] { colorRows + positionRows + cropRows }
    @objc private func resetOne(_ b: NSButton) {
        guard let key = b.identifier?.rawValue, let r = Self.allRows.first(where: { $0.key == key }) else { return }
        change { self.set(&$0, key, r.neutral) }
    }
    @objc private func resetPosition() { change { $0.resetZoomPan() } }
    @objc private func resetCrop() { change { $0.resetCrop() } }
    @objc private func rotateLeft() { change { $0.rotation = ($0.rotation + 270) % 360 } }
    @objc private func rotateRight() { change { $0.rotation = ($0.rotation + 90) % 360 } }
    @objc private func flipChanged() { change { $0.flipH = self.flipH.state == .on; $0.flipV = self.flipV.state == .on } }
    @objc private func hiddenChanged() { change { $0.hidden = self.hidden.state == .on } }
    @objc private func resetColor() { change { $0.resetColor() } }
    @objc private func resetTransform() { change { $0.resetTransform() } }
    @objc private func resetAll() { change { $0 = TileLook() } }
}
#endif
