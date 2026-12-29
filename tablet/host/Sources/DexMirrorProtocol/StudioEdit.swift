import Foundation

// Confidence release, everyday studio (Q09–Q34, M01, M04 registry). Pure logic, unit tested on Linux; the AppKit
// mixer only calls these and shows the results.

// MARK: Q09 source swap

extension TileAssign {
    /// Exchange the cameras of two tiles. Geometry stays with the tile positions and each tile keeps its own look
    /// (crop, color, framing), so only the camera assignment moves.
    @discardableResult
    public static func swap(_ s: inout MixScene, _ a: Int, _ b: Int) -> Bool {
        guard a != b, s.slots.indices.contains(a), s.slots.indices.contains(b), s.slots[a] != nil || s.slots[b] != nil else { return false }
        s.slots.swapAt(a, b)
        let ea = (s.emptyTiles ?? []).contains(a), eb = (s.emptyTiles ?? []).contains(b)
        var marks = Set(s.emptyTiles ?? [])
        if s.slots[a] == nil, eb || !ea { marks.insert(a) } else { marks.remove(a) }
        if s.slots[b] == nil, ea || !eb { marks.insert(b) } else { marks.remove(b) }
        s.emptyTiles = marks.isEmpty ? nil : marks.sorted()
        return true
    }

    // MARK: Q23 duplicate

    /// Shows the same camera in another free slot (one capture feeds both tiles: the mixer runs sources by id).
    /// The copy gets the same look and, in PiP, a slightly offset window. Returns the new slot, or nil when the
    /// layout has no free tile.
    @discardableResult
    public static func duplicate(_ s: inout MixScene, slot: Int) -> Int? {
        guard s.layout != .single, let id = s.slots[safe: slot] ?? nil else { return nil }
        let shown = s.visibleSlots()
        guard shown.count < s.layout.slots else { return nil }
        let marks = Set(s.emptyTiles ?? [])
        guard let free = (0..<MixScene.slotCount).first(where: { s.slots[$0] == nil && !shown.contains($0) && !marks.contains($0) }) else { return nil }
        var rects = s.layout == .pip ? MixEdit.pipRects(s) : []
        let insetsBefore = Array(shown.dropFirst())
        s.slots[free] = id
        s.setLook(free, s.look(slot))
        if let f = s.framing[slot] { s.framing[free] = f }
        if s.layout == .pip {
            // New window goes on top, offset from the original, inside the frame.
            s.order = insetsBefore + [free]
            let src = PipEditor.inset(ofSlot: slot, in: s).flatMap { _ in rects[safe: insetsBefore.firstIndex(of: slot) ?? -1] }
                ?? MixRect(x: 0.7, y: 0.7, w: 0.28, h: 0.28)
            var r = src
            r.x = min(max(r.x - 0.04, 0), 1 - r.w); r.y = min(max(r.y - 0.04 * 16 / 9, 0), 1 - r.h)
            if r == src { r.x = min(r.x + 0.04, 1 - r.w) }
            rects.append(r)
            var p = s.currentParams; p.pip = rects; s.currentParams = p
        }
        return free
    }
}

// MARK: Q22 stacking order

public enum StackMove: String, CaseIterable { case forward, backward, front, back
    public var label: String {
        switch self { case .forward: return "Bring Forward"; case .backward: return "Send Backward"
        case .front: return "Bring to Front"; case .back: return "Send to Back" }
    }
}

extension PipEditor {
    /// Restacks a PiP inset. Each window keeps its own position, size and framing; only the drawing (and hit) order
    /// changes. Returns false when nothing can move (not an inset, already there, or locked).
    @discardableResult
    public static func restack(_ s: inout MixScene, slot: Int, _ move: StackMove) -> Bool {
        guard s.layout == .pip, !s.isLocked(slot) else { return false }
        var insets = Array(s.visibleSlots().dropFirst())
        guard let i = insets.firstIndex(of: slot) else { return false }
        var rects = MixEdit.pipRects(s)                              // materialize so geometry follows the slot
        guard rects.count == insets.count else { return false }
        let j: Int
        switch move {
        case .forward: j = min(i + 1, insets.count - 1)
        case .backward: j = max(i - 1, 0)
        case .front: j = insets.count - 1
        case .back: j = 0
        }
        guard j != i else { return false }
        let slotMoved = insets.remove(at: i), rectMoved = rects.remove(at: i)
        insets.insert(slotMoved, at: j); rects.insert(rectMoved, at: j)
        s.order = insets
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    /// 1 = bottom … n = top, for showing the selected inset's place in the stack.
    public static func stackPosition(_ s: MixScene, slot: Int) -> (index: Int, count: Int)? {
        guard s.layout == .pip else { return nil }
        let insets = Array(s.visibleSlots().dropFirst())
        guard let i = insets.firstIndex(of: slot) else { return nil }
        return (i + 1, insets.count)
    }

    // MARK: Q24 multi-tile align / distribute / match

    public enum Align: String, CaseIterable { case left, right, top, bottom, centerX, centerY
        public var label: String {
            switch self { case .left: return "Align Left Edges"; case .right: return "Align Right Edges"
            case .top: return "Align Top Edges"; case .bottom: return "Align Bottom Edges"
            case .centerX: return "Align Centers Horizontally"; case .centerY: return "Align Centers Vertically" }
        }
    }

    /// Aligns the given PiP slots to the first one (the reference). Locked insets don't move. One scene edit.
    @discardableResult
    public static func align(_ s: inout MixScene, slots: [Int], _ a: Align) -> Bool {
        var rects = MixEdit.pipRects(s)
        let idx = slots.compactMap { inset(ofSlot: $0, in: s) }
        guard idx.count >= 2 else { return false }
        let ref = rects[idx[0]]
        var changed = false
        for i in idx.dropFirst() {
            guard let slot = slot(ofInset: i, in: s), !s.isLocked(slot) else { continue }
            var r = rects[i]
            switch a {
            case .left: r.x = ref.x
            case .right: r.x = ref.x + ref.w - r.w
            case .top: r.y = ref.y
            case .bottom: r.y = ref.y + ref.h - r.h
            case .centerX: r.x = ref.midX - r.w / 2
            case .centerY: r.y = ref.midY - r.h / 2
            }
            r.x = min(max(r.x, 0), 1 - r.w); r.y = min(max(r.y, 0), 1 - r.h)
            if r != rects[i] { rects[i] = r; changed = true }
        }
        guard changed else { return false }
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    /// Equal gaps between 3+ insets along one axis, keeping the two outermost where they are.
    @discardableResult
    public static func distribute(_ s: inout MixScene, slots: [Int], horizontal: Bool) -> Bool {
        var rects = MixEdit.pipRects(s)
        let idx = slots.compactMap { inset(ofSlot: $0, in: s) }
        guard idx.count >= 3 else { return false }
        let sorted = idx.sorted { horizontal ? rects[$0].x < rects[$1].x : rects[$0].y < rects[$1].y }
        let first = rects[sorted.first!], last = rects[sorted.last!]
        let span = horizontal ? (last.x + last.w - first.x) : (last.y + last.h - first.y)
        let total = sorted.reduce(0.0) { $0 + (horizontal ? rects[$1].w : rects[$1].h) }
        let gap = (span - total) / Double(sorted.count - 1)
        var pos = horizontal ? first.x : first.y
        var changed = false
        for i in sorted {
            guard let slot = slot(ofInset: i, in: s) else { continue }
            if !s.isLocked(slot) {
                var r = rects[i]
                if horizontal { r.x = min(max(pos, 0), 1 - r.w) } else { r.y = min(max(pos, 0), 1 - r.h) }
                if r != rects[i] { rects[i] = r; changed = true }
            }
            pos += (horizontal ? rects[i].w : rects[i].h) + gap
        }
        guard changed else { return false }
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    /// Gives every listed inset the reference's (first) size, anchored at each one's top-left, kept in the frame.
    @discardableResult
    public static func matchSize(_ s: inout MixScene, slots: [Int]) -> Bool {
        var rects = MixEdit.pipRects(s)
        let idx = slots.compactMap { inset(ofSlot: $0, in: s) }
        guard idx.count >= 2 else { return false }
        let ref = rects[idx[0]]
        var changed = false
        for i in idx.dropFirst() {
            guard let slot = slot(ofInset: i, in: s), !s.isLocked(slot) else { continue }
            var r = rects[i]
            r.w = ref.w; r.h = ref.h
            r.x = min(max(r.x, 0), 1 - r.w); r.y = min(max(r.y, 0), 1 - r.h)
            if r != rects[i] { rects[i] = r; changed = true }
        }
        guard changed else { return false }
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }
}

// MARK: Q25 output-safe composition guides (simulations, preview only)

public enum SafeGuide: String, CaseIterable, Codable {
    case actionSafe, titleSafe, aspect4x3, square, portrait9x16
    public var label: String {
        switch self {
        case .actionSafe: return "Action safe (93 %)"
        case .titleSafe: return "Title safe (90 %)"
        case .aspect4x3: return "4:3 crop (simulated)"
        case .square: return "Square crop (simulated)"
        case .portrait9x16: return "Portrait 9:16 crop (simulated)"
        }
    }
    /// The area that survives, normalized. Margins for safe areas; centred crop windows for aspect masks.
    public var keep: MixRect {
        let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)
        func centred(widthPx: Double) -> MixRect { let w = widthPx / W; return MixRect(x: (1 - w) / 2, y: 0, w: w, h: 1) }
        switch self {
        case .actionSafe: return MixRect(x: 0.035, y: 0.035, w: 0.93, h: 0.93)
        case .titleSafe: return MixRect(x: 0.05, y: 0.05, w: 0.9, h: 0.9)
        case .aspect4x3: return centred(widthPx: H * 4 / 3)
        case .square: return centred(widthPx: H)
        case .portrait9x16: return centred(widthPx: H * 9 / 16)
        }
    }
    public var isMask: Bool { self == .aspect4x3 || self == .square || self == .portrait9x16 }
}

// MARK: Q10 copy / paste adjustments

public struct LookClipboard: Equatable, Codable {
    public enum Part: String, CaseIterable, Codable {
        case color, crop, rotation, framing
        public var label: String {
            switch self {
            case .color: return "Color and mixing"; case .crop: return "Crop"
            case .rotation: return "Rotation and flip"; case .framing: return "Zoom, position and fit"
            }
        }
    }
    public var look: TileLook
    public var parts: Set<Part>
    public init(look: TileLook, parts: Set<Part> = Set(Part.allCases)) { self.look = look; self.parts = parts }

    /// Copies only the chosen parts onto `target`. Hidden state is never pasted.
    public func paste(onto target: TileLook) -> TileLook {
        var t = target
        let l = look
        if parts.contains(.color) {
            t.brightness = l.brightness; t.contrast = l.contrast; t.saturation = l.saturation; t.gamma = l.gamma
            t.hue = l.hue; t.warmth = l.warmth; t.opacity = l.opacity
        }
        if parts.contains(.crop) { t.cropLeft = l.cropLeft; t.cropRight = l.cropRight; t.cropTop = l.cropTop; t.cropBottom = l.cropBottom }
        if parts.contains(.rotation) { t.rotation = l.rotation; t.flipH = l.flipH; t.flipV = l.flipV }
        if parts.contains(.framing) { t.zoom = l.zoom; t.panX = l.panX; t.panY = l.panY; t.fit = l.fit }
        t.clampAll()
        return t
    }
}

// MARK: Q28 reusable look presets

public struct LookPreset: Codable, Equatable {
    public var name: String
    public var look: TileLook
    public init(name: String, look: TileLook) { self.name = name; var l = look; l.hidden = false; self.look = l }
}

public struct LookPresetLibrary: Codable, Equatable {
    public var presets: [LookPreset] = []
    public init() {}
    /// Saves (or replaces by name, case-insensitive). Names are trimmed; empty names are refused.
    @discardableResult
    public mutating func save(_ name: String, _ look: TileLook) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return false }
        let p = LookPreset(name: n, look: look)
        if let i = presets.firstIndex(where: { $0.name.lowercased() == n.lowercased() }) { presets[i] = p } else { presets.append(p) }
        return true
    }
    @discardableResult
    public mutating func rename(_ old: String, to new: String) -> Bool {
        let n = new.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = presets.firstIndex(where: { $0.name == old }),
              !presets.contains(where: { $0.name.lowercased() == n.lowercased() && $0.name != old }) else { return false }
        presets[i].name = n
        return true
    }
    public mutating func remove(_ name: String) { presets.removeAll { $0.name == name } }
    /// Applying keeps the tile's hidden state.
    public func apply(_ name: String, to target: TileLook) -> TileLook? {
        guard let p = presets.first(where: { $0.name == name }) else { return nil }
        var l = p.look; l.hidden = target.hidden
        return l
    }
}

// MARK: Q32 draft change summary

public enum SceneDiff {
    /// Short lines describing what Go Live would change. Empty = nothing.
    public static func summary(live: MixScene, draft: MixScene, label: (String) -> String = { $0 }) -> [String] {
        var out: [String] = []
        let letters = ["A", "B", "C", "D", "E", "F", "G", "H", "I"]
        if live.layout != draft.layout { out.append("Layout: \(draft.layout.label)") }
        for i in 0..<MixScene.slotCount where live.slots[i] != draft.slots[i] {
            let to = draft.slots[i].map(label) ?? "empty"
            out.append("Tile \(letters[i]): \(live.slots[i].map(label) ?? "empty") → \(to)")
        }
        if live.layout.hasMain, live.program != draft.program { out.append("Main: tile \(letters[safe: draft.program] ?? "?")") }
        if live.params != draft.params || live.corner != draft.corner || live.order != draft.order { out.append("Tile positions or sizes") }
        let looksChanged = (0..<MixScene.slotCount).filter { live.look($0) != draft.look($0) || live.framing[$0] != draft.framing[$0] }
        if !looksChanged.isEmpty { out.append("Look or framing: tile " + looksChanged.map { letters[$0] }.joined(separator: ", ")) }
        if live.overlays != draft.overlays { out.append("Effects & overlays (Facade, lower third, watermark or break card)") }
        if live.transition != draft.transition { out.append("Switch: \(draft.transition == .cut ? "Cut" : "Fade")") }
        if live.locks != draft.locks { out.append("Tile locks") }
        return out
    }
}

// MARK: Q33 previous scene recall

public struct SceneRecall: Equatable {
    public private(set) var previous: MixScene?
    public init() {}
    /// Call when a new live scene was applied successfully. Same-scene re-applies don't count.
    public mutating func applied(old: MixScene, new: MixScene) {
        guard old != new, !old.usedSources.isEmpty else { return }
        previous = old
    }
    /// Sources the previous scene needs that aren't available now (empty = it can go live).
    public func missing(available: Set<String>) -> [String] {
        guard let p = previous else { return [] }
        return p.visible().compactMap { $0 }.filter { !available.contains($0) }
    }
}

// MARK: Q16 visual tally

public enum Tally: String, Codable {
    case live, preview, hidden, frozen, reconnecting, unavailable, idle
    public var label: String {
        switch self {
        case .live: return "LIVE"; case .preview: return "PREVIEW"; case .hidden: return "Hidden"
        case .frozen: return "Frozen"; case .reconnecting: return "No fresh frames"; case .unavailable: return "Unavailable"
        case .idle: return "Not shown"
        }
    }
    /// The tally of the tile showing `slot` in the draft (what the editor shows), compared with what is on air.
    /// `age` = seconds since the source's last fresh frame (nil = none).
    public static func of(slot: Int, live: MixScene, draft: MixScene, studio: Bool, age: Double?, available: Bool) -> Tally {
        guard let id = draft.slots[safe: slot] ?? nil else { return .idle }
        if !available { return .unavailable }
        if draft.look(slot).hidden { return .hidden }
        if let a = age, a > 20 { return .unavailable }
        if let a = age, a > 2 { return .reconnecting }
        if let a = age, a > OutputTruth.freshSeconds { return .frozen }
        if age == nil { return .reconnecting }
        let onAir = live.visibleSlots().contains { live.slots[$0] == id && !live.look($0).hidden }
        if onAir { return .live }
        return studio && draft.visibleSlots().contains(slot) ? .preview : .idle
    }
}

// MARK: M04 / Q11 / Q12 unified device registry (nicknames, favorites, roles)

public struct DeviceRecord: Codable, Equatable {
    /// Stable identity (the Bonjour service name / model, never the IP).
    public var id: String
    public var nickname: String?
    public var favorite: Bool?
    /// Roles this device has actually offered: camera, display, input, audio, files.
    public var roles: [String]?
    public var lastAddress: String?
    public var lastSeen: Date?
    public var useCount: Int?
    public init(id: String) { self.id = id }
}

public struct DeviceRegistry: Codable, Equatable {
    public var devices: [DeviceRecord] = []
    public init() {}

    public func record(_ id: String) -> DeviceRecord? { devices.first { $0.id == id } }

    public mutating func upsert(_ id: String, _ f: (inout DeviceRecord) -> Void) {
        if let i = devices.firstIndex(where: { $0.id == id }) { f(&devices[i]) } else { var r = DeviceRecord(id: id); f(&r); devices.append(r) }
    }

    /// Nicknames survive address changes: only the stable id matters. Empty clears the nickname.
    public mutating func setNickname(_ id: String, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        upsert(id) { $0.nickname = n.isEmpty ? nil : String(n.prefix(40)) }
    }
    public mutating func seen(_ id: String, address: String?, roles: [String], now: Date = Date()) {
        upsert(id) { r in
            r.lastSeen = now
            if let a = address { r.lastAddress = a }
            r.roles = Array(Set((r.roles ?? []) + roles)).sorted()
        }
    }
    public mutating func used(_ id: String) { upsert(id) { $0.useCount = ($0.useCount ?? 0) + 1 } }
    public mutating func toggleFavorite(_ id: String) { upsert(id) { $0.favorite = ($0.favorite == true) ? nil : true } }

    public func label(_ id: String, fallback: String) -> String { record(id)?.nickname ?? fallback }

    /// Favorites first (by use), then everything else in its original order — nothing is hidden.
    public func sorted(_ ids: [String]) -> [String] {
        let fav = ids.filter { record($0)?.favorite == true }.sorted { (record($0)?.useCount ?? 0) > (record($1)?.useCount ?? 0) }
        return fav + ids.filter { record($0)?.favorite != true }
    }
}

// MARK: M01 / Q31 / Q29 scene library

public struct NamedScene: Codable, Equatable {
    public var id: String
    public var name: String
    public var scene: MixScene
    public var pinned: Bool?
    public var example: Bool?
    public init(id: String = UUID().uuidString, name: String, scene: MixScene, pinned: Bool? = nil, example: Bool? = nil) {
        self.id = id; self.name = name; self.scene = scene; self.pinned = pinned; self.example = example
    }
}

public struct SceneLibrary: Codable, Equatable {
    public static let schema = 1
    public var schemaVersion: Int = SceneLibrary.schema
    public var scenes: [NamedScene] = []
    /// Deleted scenes stay restorable (safe delete).
    public var trash: [NamedScene] = []
    /// Most recent first (ids), stable: only "apply" reorders it.
    public var recent: [String] = []
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = (try? c.decodeIfPresent(Int.self, forKey: .schemaVersion)) ?? 0
        scenes = (try? c.decodeIfPresent([NamedScene].self, forKey: .scenes)) ?? []
        trash = (try? c.decodeIfPresent([NamedScene].self, forKey: .trash)) ?? []
        recent = (try? c.decodeIfPresent([String].self, forKey: .recent)) ?? []
        // Migration: schema 0 had no ids in recent/trash; nothing else changed. Always end at the current schema.
        schemaVersion = Self.schema
    }

    func uniqueName(_ base: String) -> String {
        let b = base.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Scene" : base.trimmingCharacters(in: .whitespacesAndNewlines)
        var n = b, k = 2
        while scenes.contains(where: { $0.name.lowercased() == n.lowercased() }) { n = "\(b) \(k)"; k += 1 }
        return n
    }

    @discardableResult
    public mutating func add(_ name: String, _ scene: MixScene) -> NamedScene {
        var s = scene.forFacadePersistence(); s.overlays?.brbCard?.enabled = nil         // never save "break card on" into a scene
        let n = NamedScene(name: uniqueName(name), scene: s)
        scenes.append(n)
        return n
    }

    @discardableResult
    public mutating func duplicate(_ id: String) -> NamedScene? {
        guard let s = scenes.first(where: { $0.id == id }) else { return nil }
        return add(s.name + " copy", s.scene)
    }

    @discardableResult
    public mutating func rename(_ id: String, _ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, let i = scenes.firstIndex(where: { $0.id == id }),
              !scenes.contains(where: { $0.id != id && $0.name.lowercased() == n.lowercased() }) else { return false }
        scenes[i].name = n
        return true
    }

    public mutating func move(_ id: String, by delta: Int) {
        guard let i = scenes.firstIndex(where: { $0.id == id }) else { return }
        let j = min(max(i + delta, 0), scenes.count - 1)
        guard i != j else { return }
        scenes.insert(scenes.remove(at: i), at: j)
    }

    public mutating func delete(_ id: String) {
        guard let i = scenes.firstIndex(where: { $0.id == id }) else { return }
        trash.append(scenes.remove(at: i))
        recent.removeAll { $0 == id }
    }

    @discardableResult
    public mutating func restore(_ id: String) -> Bool {
        guard let i = trash.firstIndex(where: { $0.id == id }) else { return false }
        var s = trash.remove(at: i)
        s.name = uniqueName(s.name)
        scenes.append(s)
        return true
    }

    public mutating func update(_ id: String, scene: MixScene) {
        guard let i = scenes.firstIndex(where: { $0.id == id }) else { return }
        var s = scene.forFacadePersistence(); s.overlays?.brbCard?.enabled = nil
        scenes[i].scene = s
    }

    public mutating func togglePin(_ id: String) {
        guard let i = scenes.firstIndex(where: { $0.id == id }) else { return }
        scenes[i].pinned = scenes[i].pinned == true ? nil : true
    }

    public mutating func markApplied(_ id: String) {
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 8 { recent.removeLast(recent.count - 8) }
    }

    /// Pinned scenes in library order (stable while statuses refresh).
    public var pinned: [NamedScene] { scenes.filter { $0.pinned == true } }
    public var recentScenes: [NamedScene] { recent.compactMap { id in scenes.first { $0.id == id } } }

    /// Example scenes, added only when no scene of that name exists (never overwrites). Built from what's available:
    /// phone, tablet, Mac camera and Mac screen ids (nil = not present; that example is skipped).
    public mutating func addExamples(phone: String?, tablet: String?, macCam: String?, screen: String?) {
        func make(_ name: String, _ layout: MixLayout, _ ids: [String?]) {
            let present = ids.compactMap { $0 }
            guard present.count == ids.count, !present.isEmpty,
                  !scenes.contains(where: { $0.name.lowercased() == name.lowercased() }) else { return }
            var s = MixScene(); s.layout = layout
            for (i, id) in present.enumerated() { s.slots[i] = id }
            scenes.append(NamedScene(name: name, scene: s, example: true))
        }
        make("Desk", .pip, [macCam, phone])
        make("Conversation", .sideBySide, [macCam, tablet])
        make("Screen Presentation", .pip, [screen, macCam])
        make("Dexter Cam", .single, [phone])
        make("Phone Demonstration", .sidebar, [tablet, phone])
    }

    // Export / import: plain JSON. Import never overwrites; clashing names get a number.
    public func export(_ ids: [String]? = nil) throws -> Data {
        var lib = SceneLibrary()
        lib.scenes = ids.map { want in scenes.filter { want.contains($0.id) } } ?? scenes
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(lib)
    }

    @discardableResult
    public mutating func importScenes(_ data: Data) throws -> Int {
        let other = try JSONDecoder().decode(SceneLibrary.self, from: data)
        var n = 0
        for s in other.scenes {
            var copy = s
            copy.id = scenes.contains(where: { $0.id == s.id }) ? UUID().uuidString : s.id
            copy.name = uniqueName(s.name)
            copy.pinned = nil
            scenes.append(copy)
            n += 1
        }
        return n
    }
}

// MARK: Q29 non-destructive source replacement

public enum SourceReplacement {
    /// The kind of a source id ("android", "mac-cam", "screen"…) for compatibility.
    public static func kind(_ id: String) -> String { id.split(separator: ":").first.map(String.init) ?? id }

    /// Sources a scene puts on screen that aren't available now.
    public static func missing(_ s: MixScene, available: Set<String>) -> [String] {
        Array(Set(s.visible().compactMap { $0 }.filter { !available.contains($0) })).sorted()
    }

    /// Available replacements, same kind first. Sources already on screen in the scene are excluded.
    public static func candidates(for id: String, in s: MixScene, available: [String]) -> [String] {
        let used = Set(s.visible().compactMap { $0 })
        let free = available.filter { !used.contains($0) && $0 != id }
        return free.filter { kind($0) == kind(id) } + free.filter { kind($0) != kind(id) }
    }

    /// Replaces one source everywhere in a copy of the scene; geometry, looks and framing stay with the tiles.
    public static func replace(_ s: MixScene, _ old: String, with new: String) -> MixScene {
        var out = s
        for i in out.slots.indices where out.slots[i] == old { out.slots[i] = new }
        return out
    }
}

// MARK: C19 command palette search

public struct PaletteCommand: Equatable {
    /// "Studio ▸ Go Live"
    public var path: String
    public var shortcut: String
    public var enabled: Bool
    public init(path: String, shortcut: String = "", enabled: Bool = true) { self.path = path; self.shortcut = shortcut; self.enabled = enabled }
    public var title: String { path.components(separatedBy: " ▸ ").last ?? path }
}

public enum CommandSearch {
    /// Ranks commands for a typed query: title prefix, then word prefix, then substring, then in-order letters.
    /// Disabled commands are kept (shown dimmed with the reason elsewhere) but sorted after enabled ones.
    /// Stable: ties keep menu order, so rows don't jump while typing the same query.
    public static func rank(_ cmds: [PaletteCommand], query: String) -> [PaletteCommand] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return cmds }
        func score(_ c: PaletteCommand) -> Int? {
            let t = c.title.lowercased(), p = c.path.lowercased()
            if t.hasPrefix(q) { return 0 }
            let words = p.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            if words.contains(where: { $0.hasPrefix(q) }) { return 1 }
            if p.contains(q) { return 2 }
            var it = p.makeIterator(), ok = true
            for ch in q where ch != " " {
                var found = false
                while let x = it.next() { if x == ch { found = true; break } }
                if !found { ok = false; break }
            }
            return ok ? 3 : nil
        }
        return cmds.enumerated().compactMap { i, c in score(c).map { (i, c, $0) } }
            .sorted { a, b in
                if a.1.enabled != b.1.enabled { return a.1.enabled }
                return a.2 != b.2 ? a.2 < b.2 : a.0 < b.0
            }
            .map { $0.1 }
    }
}
