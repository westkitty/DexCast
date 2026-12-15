#if os(macOS)
import AppKit
import AVFoundation
import DexMirrorProtocol

/// Q44: local list of recordings in Movies/DexCast. Reads only file attributes and the small JSON
/// manifests; durations of older movies are read lazily from the file header. Nothing is ever deleted here.
final class RecordingBrowser: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    static let shared = RecordingBrowser()
    static let movieExtensions: Set<String> = ["mov", "mp4", "m4v"]

    private var window: NSWindow?
    private let table = NSTableView()
    private let search = NSSearchField()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let summary = NSTextField(labelWithString: "")
    private var all: [RecordingEntry] = []
    private var rows: [RecordingEntry] = []
    private var lazyDurations: [String: Double] = [:]
    private var active: () -> Set<String> = { [] }
    private let scanQueue = DispatchQueue(label: "dexcast.recordings", qos: .utility)

    func show(active: @escaping () -> Set<String>) {
        self.active = active
        if window == nil { build() }
        window?.makeKeyAndOrderFront(nil)
        refresh()
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 480), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                         backing: .buffered, defer: true)
        w.title = "Recordings"; w.isReleasedWhenClosed = false
        search.placeholderString = "Search names, sources and markers"; search.delegate = self
        for (id, title, wd) in [("title", "Recording", 300.0), ("date", "Date", 150.0), ("duration", "Length", 70.0),
                                ("size", "Size", 80.0), ("markers", "Markers", 60.0), ("status", "Status", 150.0)] {
            let c = NSTableColumn(identifier: .init(id)); c.title = title; c.width = wd; table.addTableColumn(c)
        }
        table.dataSource = self; table.delegate = self; table.usesAlternatingRowBackgroundColors = true
        table.target = self; table.doubleAction = #selector(open)
        let sc = NSScrollView(); sc.documentView = table; sc.hasVerticalScroller = true
        sc.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        detail.font = .systemFont(ofSize: 12); detail.textColor = .secondaryLabelColor; detail.isSelectable = true
        summary.font = .systemFont(ofSize: 11); summary.textColor = .secondaryLabelColor
        let buttons = NSStackView(views: [NSButton(title: "Open", target: self, action: #selector(open)),
                                          NSButton(title: "Show in Finder", target: self, action: #selector(reveal)),
                                          NSButton(title: "Copy Markers", target: self, action: #selector(copyMarkers)),
                                          NSButton(title: "Refresh", target: self, action: #selector(refresh)), summary])
        let col = NSStackView(views: [search, sc, detail, buttons]); col.orientation = .vertical; col.alignment = .leading
        col.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        sc.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -24).isActive = true
        detail.widthAnchor.constraint(equalTo: col.widthAnchor, constant: -24).isActive = true
        w.contentView = col
        w.center()
        window = w
    }

    @objc func refresh() {
        let activePaths = active()
        scanQueue.async {
            let entries = Self.scan(folder: ClipRecorder.folder, active: activePaths)
            DispatchQueue.main.async {
                self.all = entries
                self.filter()
                self.loadDurations()
            }
        }
    }

    /// Top-level movies (with an optional sidecar) and session folders holding session.dexcast.json.
    static func scan(folder: URL, active: Set<String>) -> [RecordingEntry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        guard let items = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        var out: [RecordingEntry] = []
        func attrs(_ u: URL) -> (Int64, Date) {
            let v = try? u.resourceValues(forKeys: Set(keys))
            return (Int64(v?.fileSize ?? 0), v?.contentModificationDate ?? .distantPast)
        }
        for u in items {
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDir {
                let mf = u.appendingPathComponent(RecordingManifest.sessionFileName)
                guard let d = try? Data(contentsOf: mf), let m = RecordingManifest.decode(d) else { continue }
                var present: Set<String> = [], bytes: Int64 = 0
                for f in m.files where fm.fileExists(atPath: u.appendingPathComponent(f.name).path) {
                    present.insert(f.name); bytes += attrs(u.appendingPathComponent(f.name)).0
                }
                let isActive = m.files.contains { active.contains(u.appendingPathComponent($0.name).path) }
                out.append(RecordingEntry(title: m.session, location: u.path, manifest: m, bytes: bytes, modified: attrs(mf).1, present: present, active: isActive))
            } else if movieExtensions.contains(u.pathExtension.lowercased()) {
                let side = u.deletingLastPathComponent().appendingPathComponent(RecordingManifest.sidecarName(for: u.lastPathComponent))
                let m = (try? Data(contentsOf: side)).flatMap(RecordingManifest.decode)
                let (size, date) = attrs(u)
                out.append(RecordingEntry(title: u.deletingPathExtension().lastPathComponent, location: u.path, manifest: m, bytes: size,
                                          modified: date, present: [u.lastPathComponent], active: active.contains(u.path)))
            }
        }
        return RecordingEntry.sorted(out)
    }

    /// Older movies have no manifest duration: read it from the file header, a few at a time.
    private func loadDurations() {
        for e in all where e.duration == nil && lazyDurations[e.location] == nil && e.status != .recording {
            let u = URL(fileURLWithPath: e.location)
            guard Self.movieExtensions.contains(u.pathExtension.lowercased()) else { continue }
            lazyDurations[e.location] = -1   // pending
            let asset = AVURLAsset(url: u)
            Task {
                let d = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? -1
                await MainActor.run {
                    self.lazyDurations[e.location] = d.isFinite ? d : -1
                    self.table.reloadData()
                }
            }
        }
    }

    private func filter() {
        let q = search.stringValue
        rows = all.filter { $0.matches(q) }
        table.reloadData()
        let total = all.reduce(Int64(0)) { $0 + $1.bytes }
        summary.stringValue = "\(rows.count) of \(all.count) · \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) in Movies/DexCast"
        showDetail()
    }
    func controlTextDidChange(_ obj: Notification) { filter() }
    func tableViewSelectionDidChange(_ n: Notification) { showDetail() }
    private var selected: RecordingEntry? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    private func showDetail() {
        guard let e = selected else { detail.stringValue = "Select a recording to see its files and markers. DexCast never deletes recordings."; return }
        var lines = [e.status.label]
        if let m = e.manifest {
            lines.append("Source: \(m.source)\(m.audio ? " · with sound" : " · no sound")")
            lines.append("Files: " + m.files.map { "\($0.label) (\($0.name))" }.joined(separator: ", "))
            if !m.markers.isEmpty { lines.append("Markers:\n" + m.markerText()) }
            if let n = m.note { lines.append(n) }
        }
        detail.stringValue = lines.joined(separator: "\n")
    }

    private func mainFile(_ e: RecordingEntry) -> URL? {
        let u = URL(fileURLWithPath: e.location)
        if Self.movieExtensions.contains(u.pathExtension.lowercased()) { return FileManager.default.fileExists(atPath: u.path) ? u : nil }
        guard let m = e.manifest else { return nil }
        let f = m.files.first { $0.role == "program" } ?? m.files.first
        return f.map { u.appendingPathComponent($0.name) }.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }
    @objc private func open() { if let e = selected, let f = mainFile(e) { NSWorkspace.shared.open(f) } else { NSSound.beep() } }
    @objc private func reveal() {
        guard let e = selected else { return }
        let u = mainFile(e) ?? URL(fileURLWithPath: e.location)
        if FileManager.default.fileExists(atPath: u.path) { NSWorkspace.shared.activateFileViewerSelecting([u]) }
        else { NSWorkspace.shared.open(ClipRecorder.folder) }
    }
    @objc private func copyMarkers() {
        guard let m = selected?.manifest, !m.markers.isEmpty else { NSSound.beep(); return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.markerText(), forType: .string)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor col: NSTableColumn?, row: Int) -> NSView? {
        let e = rows[row]
        let text: String
        switch col?.identifier.rawValue {
        case "title": text = e.title
        case "date": text = DateFormatter.localizedString(from: e.modified, dateStyle: .medium, timeStyle: .short)
        case "duration":
            let d = e.duration ?? lazyDurations[e.location].flatMap { $0 >= 0 ? $0 : nil }
            text = d.map { Self.short($0) } ?? "—"
        case "size": text = ByteCountFormatter.string(fromByteCount: e.bytes, countStyle: .file)
        case "markers": text = e.manifest.map { "\($0.markers.count)" } ?? "—"
        default:
            switch e.status {
            case .complete: text = "Complete"
            case .recording: text = "● Recording"
            case .incomplete: text = "⚠︎ Incomplete"
            case .missingFiles: text = "⚠︎ Missing files"
            case .noDetails: text = "Older recording"
            }
        }
        let t = NSTextField(labelWithString: text); t.font = .systemFont(ofSize: 12); t.lineBreakMode = .byTruncatingMiddle
        if col?.identifier.rawValue == "status", text.hasPrefix("⚠︎") { t.textColor = .systemOrange }
        return t
    }
    static func short(_ s: Double) -> String {
        let t = Int(s.rounded()); return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}
#endif
