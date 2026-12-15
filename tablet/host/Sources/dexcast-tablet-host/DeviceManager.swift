#if os(macOS)
import AppKit
import DexMirrorProtocol

/// M04: every camera and device the mixer knows, the roles each has actually shown, and its pairing state.
/// Pairing a new device stays deliberate (the code shown on the device); Forget Pairing asks first and
/// affects that one device only.
final class DeviceManagerWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    struct Hooks {
        var rows: () -> [DeviceRow]
        var rename: (String) -> Void
        var toggleFavorite: (String) -> Void
        var forgetPairing: (String) -> Void
        var reconnect: (String) -> Void
        /// Targeted re-pair: asks for this device's code; other pairings are untouched.
        var pairAgain: (String) -> Void
    }
    private var hooks: Hooks
    private var window: NSWindow?
    private let table = NSTableView()
    private var rows: [DeviceRow] = []
    private var timer: Timer?
    private let renameButton = NSButton(title: "Rename…", target: nil, action: nil)
    private let favButton = NSButton(title: "Favorite", target: nil, action: nil)
    private let reconnectButton = NSButton(title: "Reconnect", target: nil, action: nil)
    private let forgetButton = NSButton(title: "Forget Pairing…", target: nil, action: nil)
    private let pairButton = NSButton(title: "Pair Again…", target: nil, action: nil)

    init(hooks: Hooks) { self.hooks = hooks }

    func show() {
        if window == nil { build() }
        reload()
        window?.makeKeyAndOrderFront(nil)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.reload() }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 360), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        w.title = "Devices"; w.isReleasedWhenClosed = false; w.delegate = self
        for (id, title, width) in [("name", "Name", 180.0), ("roles", "Can be used for", 220.0), ("status", "Status", 280.0)] {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id)); c.title = title; c.width = CGFloat(width); table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("Devices")
        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        for (b, sel) in [(renameButton, #selector(rename)), (favButton, #selector(favorite)), (reconnectButton, #selector(reconnect)), (pairButton, #selector(pairAgain)), (forgetButton, #selector(forget))] {
            b.target = self; b.action = sel; b.bezelStyle = .rounded
        }
        let note = NSTextField(wrappingLabelWithString: "To add an Android camera, open DexCast on it and enter the code it shows (tile menu ▸ Add Android camera…). Roles are listed only once a device has offered them. Screen viewing, input and files are in DexCast Viewer.")
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [renameButton, favButton, reconnectButton, pairButton, NSView(), forgetButton])
        buttons.orientation = .horizontal
        let col = NSStackView(views: [scroll, buttons, note])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 8
        col.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        scroll.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -24).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true
        buttons.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        note.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        w.contentView = col
        w.center()
        window = w
    }

    private func reload() {
        let sel = selected?.id
        rows = hooks.rows()
        table.reloadData()
        if let sel, let i = rows.firstIndex(where: { $0.id == sel }) { table.selectRowIndexes([i], byExtendingSelection: false) }
        updateButtons()
    }

    private var selected: DeviceRow? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    private func updateButtons() {
        let r = selected
        renameButton.isEnabled = r != nil
        favButton.isEnabled = r != nil
        favButton.title = r?.favorite == true ? "Unfavorite" : "Favorite"
        reconnectButton.isEnabled = r?.connected == true
        pairButton.isEnabled = r?.kind == .android
        pairButton.title = r?.pairing == .needsPairing ? "Pair Again Now…" : "Pair Again…"
        forgetButton.isEnabled = r?.kind == .android && (r?.pairing == .paired || r?.pairing == .needsPairing)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = rows[row]
        let text: String
        switch tableColumn?.identifier.rawValue {
        case "name": text = (r.favorite ? "★ " : "") + r.name
        case "roles": text = r.roles.isEmpty ? "— (not paired)" : r.roles.joined(separator: ", ")
        default: text = r.statusText
        }
        let f = NSTextField(labelWithString: text)
        f.font = .systemFont(ofSize: 13); f.lineBreakMode = .byTruncatingTail; f.toolTip = text
        return f
    }
    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    @objc private func rename() { if let r = selected { hooks.rename(r.id) } }
    @objc private func favorite() { if let r = selected { hooks.toggleFavorite(r.id); reload() } }
    @objc private func pairAgain() { if let r = selected, r.kind == .android { hooks.pairAgain(String(r.id.dropFirst("android:".count))); reload() } }
    @objc private func reconnect() { if let r = selected { hooks.reconnect(r.id) } }
    @objc private func forget() {
        guard let r = selected, r.kind == .android, let w = window else { return }
        let a = NSAlert()
        a.messageText = "Forget the pairing with “\(r.name)”?"
        a.informativeText = "This Mac stops trusting this device. To use it again, enter the code it shows. Other devices are not affected."
        a.addButton(withTitle: "Forget Pairing"); a.addButton(withTitle: "Cancel")
        a.buttons.first?.hasDestructiveAction = true
        a.beginSheetModal(for: w) { [weak self] resp in
            guard resp == .alertFirstButtonReturn else { return }
            self?.hooks.forgetPairing(String(r.id.dropFirst("android:".count)))
            self?.reload()
        }
    }

    func windowWillClose(_ notification: Notification) { timer?.invalidate(); timer = nil }
}
#endif
