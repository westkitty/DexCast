import Foundation

// v8 Webcam Mixer: the pure parts (layout math, scene rules, which virtual camera to feed, camera
// commands). Foundation only, so it is unit tested on Linux too. The CoreImage renderer and the
// CoreMediaIO output live in the macOS-only host target.

/// A rectangle in output pixels, top-left origin.
public struct MixRect: Equatable, Codable {
    public var x: Double, y: Double, w: Double, h: Double
    public init(x: Double, y: Double, w: Double, h: Double) { self.x = x; self.y = y; self.w = w; self.h = h }
    public var midX: Double { x + w / 2 }
    public var midY: Double { y + h / 2 }
}

/// v8.4: ten layouts. Layouts adapt to how many sources are actually assigned (no black holes):
/// e.g. a 3×3 grid with 5 cameras draws a 3+2 grid, and "Side by side" with one camera is full screen.
public enum MixLayout: String, CaseIterable, Codable {
    case single
    case sideBySide = "side-by-side"
    case stacked
    case pip
    case grid = "2x2"
    case grid3 = "3x3"
    case bigStrip = "big-strip"
    case sidebar
    case spotlight
    case diagonal

    /// Most sources the layout shows at once.
    public var slots: Int {
        switch self {
        case .single: return 1
        case .sideBySide, .stacked, .diagonal: return 2
        case .pip: return 4                 // main + up to 3 small corners stacked
        case .grid: return 4
        case .grid3: return 9
        case .bigStrip, .spotlight: return 6   // main + up to 5 thumbnails
        case .sidebar: return 4                // main + up to 3 in the column
        }
    }

    /// Layouts built around one "main" source (the On-air pick); the rest follow in slot order.
    public var hasMain: Bool { [.single, .pip, .bigStrip, .sidebar, .spotlight].contains(self) }

    public var label: String {
        switch self {
        case .single: return "1. Single (full screen)"
        case .sideBySide: return "2. Side by side"
        case .stacked: return "3. Stacked (top / bottom)"
        case .pip: return "4. Picture-in-picture"
        case .grid: return "5. 2×2 grid"
        case .grid3: return "6. 3×3 grid"
        case .bigStrip: return "7. Big + strip below"
        case .sidebar: return "8. Main + sidebar"
        case .spotlight: return "9. Spotlight + thumbnails"
        case .diagonal: return "10. Diagonal split"
        }
    }

    /// Old saved scenes ("single", "pip", "side-by-side", "2x2") still load; unknown values fall back.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = MixLayout(rawValue: raw) ?? .single
    }
}

public enum PipCorner: String, CaseIterable, Codable {
    case topLeft = "top-left", topRight = "top-right", bottomLeft = "bottom-left", bottomRight = "bottom-right"
    public var label: String {
        switch self { case .topLeft: return "↖"; case .topRight: return "↗"; case .bottomLeft: return "↙"; case .bottomRight: return "↘" }
    }
}

/// How a tile is cut out of the frame. `.diagonalA`/`.diagonalB` = the two halves of a slanted split.
public enum MixClip: Equatable { case rect, diagonalA, diagonalB }

public struct MixTile: Equatable {
    public var rect: MixRect
    public var clip: MixClip = .rect
    public init(_ rect: MixRect, clip: MixClip = .rect) { self.rect = rect; self.clip = clip }
}

/// v8.5: what the user dragged in the mixer preview, per layout (nil = the layout's default).
/// Fractions of the frame (0…1, top-left origin).
public struct MixParams: Codable, Equatable {
    /// The vertical divider (side by side, main + sidebar, 2-column grids).
    public var splitX: Double?
    /// The horizontal divider (stacked, big + strip, 2-row grids).
    public var splitY: Double?
    /// Diagonal split: where the line meets the top and bottom edges. top > bottom = "/", top < bottom = "\".
    public var diagTop: Double?
    public var diagBottom: Double?
    /// Picture-in-picture windows (normalized x, y, w, h), in inset order.
    public var pip: [MixRect]?
    public init() {}
    public var isEmpty: Bool { self == MixParams() }
}

public enum MixTransition: String, CaseIterable, Codable {
    case cut, fade
    public static let fadeSeconds = 0.5
}

public enum MixGeometry {
    public static let outputWidth = 1920
    public static let outputHeight = 1080
    public static let fps = 30
    /// Where the diagonal crosses the top and bottom edges by default (fraction of the width).
    public static let diagonalTop = 0.6, diagonalBottom = 0.4
    static func clampSplit(_ v: Double) -> Double { min(max(v, 0.1), 0.9) }

    /// Tiles for `count` sources (clamped to the layout's maximum). Index i = i-th source of MixScene.visible().
    public static func tiles(_ layout: MixLayout, count: Int, corner: PipCorner = .bottomRight, params: MixParams = MixParams(),
                             width W: Double = Double(outputWidth), height H: Double = Double(outputHeight)) -> [MixTile] {
        let n = min(max(count, 0), layout.slots)
        if n == 0 { return [] }
        let full = MixRect(x: 0, y: 0, w: W, h: H)
        if n == 1 && layout != .pip { return [MixTile(full)] }
        switch layout {
        case .single:
            return [MixTile(full)]
        case .sideBySide:
            let half = (W * clampSplit(params.splitX ?? 0.5)).rounded(.down)
            return [MixTile(MixRect(x: 0, y: 0, w: half, h: H)), MixTile(MixRect(x: half, y: 0, w: W - half, h: H))]
        case .stacked:
            let half = (H * clampSplit(params.splitY ?? 0.5)).rounded(.down)
            return [MixTile(MixRect(x: 0, y: 0, w: W, h: half)), MixTile(MixRect(x: 0, y: half, w: W, h: H - half))]
        case .diagonal:
            return [MixTile(full, clip: .diagonalA), MixTile(full, clip: .diagonalB)]
        case .pip:
            // Main full screen; up to 3 insets stacked from the chosen corner.
            let iw = (W * 0.28).rounded(), ih = (H * 0.28).rounded(), m = (W * 0.02).rounded()
            var out = [MixTile(full)]
            for k in 0..<(n - 1) {
                if let custom = params.pip?[safe: k] {
                    out.append(MixTile(MixRect(x: (custom.x * W).rounded(), y: (custom.y * H).rounded(),
                                               w: (custom.w * W).rounded(), h: (custom.h * H).rounded())))
                    continue
                }
                let left = corner == .topLeft || corner == .bottomLeft
                let top = corner == .topLeft || corner == .topRight
                let x = left ? m : W - iw - m
                let y = top ? m + Double(k) * (ih + m) : H - ih - m - Double(k) * (ih + m)
                out.append(MixTile(MixRect(x: x, y: y, w: iw, h: ih)))
            }
            return out
        case .grid:
            return grid(n, W: W, H: H, splitX: params.splitX, splitY: params.splitY)
        case .grid3:
            return grid(n, W: W, H: H)
        case .bigStrip:
            // Main on top (80 % high), the others in a row along the bottom.
            let mainH = (H * clampSplit(params.splitY ?? 0.78)).rounded()
            var out = [MixTile(MixRect(x: 0, y: 0, w: W, h: mainH))]
            out += row(n - 1, x: 0, y: mainH, w: W, h: H - mainH)
            return out
        case .sidebar:
            // Main on the left (75 % wide), the others stacked in a column on the right.
            let mainW = (W * clampSplit(params.splitX ?? 0.75)).rounded()
            var out = [MixTile(MixRect(x: 0, y: 0, w: mainW, h: H))]
            let k = n - 1
            let each = (H / Double(k)).rounded(.down)
            for i in 0..<k {
                let y = Double(i) * each
                out.append(MixTile(MixRect(x: mainW, y: y, w: W - mainW, h: i == k - 1 ? H - y : each)))
            }
            return out
        case .spotlight:
            // Main full screen; small thumbnails float in a centred row near the bottom.
            let tw = (W * 0.15).rounded(), th = (H * 0.15).rounded(), gap = (W * 0.012).rounded()
            let k = n - 1
            let total = Double(k) * tw + Double(k - 1) * gap
            var out = [MixTile(full)]
            for i in 0..<k {
                out.append(MixTile(MixRect(x: ((W - total) / 2).rounded() + Double(i) * (tw + gap), y: H - th - gap * 2, w: tw, h: th)))
            }
            return out
        }
    }

    /// Even grid for n sources: columns = ceil(sqrt(n)); a short last row is centred.
    static func grid(_ n: Int, W: Double, H: Double, splitX: Double? = nil, splitY: Double? = nil) -> [MixTile] {
        let cols = Int(Double(n).squareRoot().rounded(.up))
        let rows = Int((Double(n) / Double(cols)).rounded(.up))
        if cols == 2 && (splitX != nil || splitY != nil) {
            // 2-column grids (2, 3 or 4 cameras) follow the dragged cross.
            let x = (W * clampSplit(splitX ?? 0.5)).rounded(.down)
            let y = rows == 2 ? (H * clampSplit(splitY ?? 0.5)).rounded(.down) : H
            let cells = [MixRect(x: 0, y: 0, w: x, h: y), MixRect(x: x, y: 0, w: W - x, h: y),
                         MixRect(x: 0, y: y, w: x, h: H - y), MixRect(x: x, y: y, w: W - x, h: H - y)]
            if n == 3 { return [MixTile(cells[0]), MixTile(cells[1]), MixTile(MixRect(x: 0, y: y, w: W, h: H - y))] }
            return cells.prefix(n).map { MixTile($0) }
        }
        let cw = (W / Double(cols)).rounded(.down), rh = (H / Double(rows)).rounded(.down)
        var out: [MixTile] = []
        for i in 0..<n {
            let r = i / cols, c = i % cols
            let inRow = r == rows - 1 ? n - r * cols : cols
            let offset = (W - Double(inRow) * cw) / 2 * (inRow < cols ? 1 : 0)
            let x = offset + Double(c) * cw
            let w = (inRow == cols && c == cols - 1) ? W - x : cw
            let y = Double(r) * rh
            out.append(MixTile(MixRect(x: x, y: y, w: w, h: r == rows - 1 ? H - y : rh)))
        }
        return out
    }

    static func row(_ k: Int, x: Double, y: Double, w: Double, h: Double) -> [MixTile] {
        guard k > 0 else { return [] }
        let each = (w / Double(k)).rounded(.down)
        return (0..<k).map { i in
            let xi = x + Double(i) * each
            return MixTile(MixRect(x: xi, y: y, w: i == k - 1 ? x + w - xi : each, h: h))
        }
    }

    /// Back-compat: rectangles for a full layout.
    public static func rects(_ layout: MixLayout, width: Double = Double(outputWidth), height: Double = Double(outputHeight)) -> [MixRect] {
        tiles(layout, count: layout.slots, width: width, height: height).map { $0.rect }
    }

    /// True if (x, y) (top-left origin) is on the A side of the diagonal split.
    public static func onDiagonalA(x: Double, y: Double, top: Double = diagonalTop, bottom: Double = diagonalBottom,
                                   width W: Double = Double(outputWidth), height H: Double = Double(outputHeight)) -> Bool {
        let edge = W * (top + (bottom - top) * (y / H))
        return x < edge
    }

    /// A point where tile i is visible on top (not covered by later tiles): for tests and the read-back check.
    public static func probe(_ tiles: [MixTile], _ i: Int, params: MixParams = MixParams(),
                             width W: Double = Double(outputWidth), height H: Double = Double(outputHeight)) -> (x: Int, y: Int)? {
        let t = tiles[i]
        let mid = W * ((params.diagTop ?? diagonalTop) + (params.diagBottom ?? diagonalBottom)) / 2
        if t.clip == .diagonalA { return (Int(mid / 2), Int(H / 2)) }
        if t.clip == .diagonalB { return (Int((mid + W) / 2), Int(H / 2)) }
        let r = t.rect
        let fr = [0.5, 0.3, 0.7, 0.15, 0.85]
        for fy in fr { for fx in fr {
            let x = r.x + r.w * fx, y = r.y + r.h * fy
            let covered = tiles[(i + 1)...].contains { o in x >= o.rect.x - 4 && x < o.rect.x + o.rect.w + 4 && y >= o.rect.y - 4 && y < o.rect.y + o.rect.h + 4 }
            if !covered { return (Int(x), Int(y)) }
        } }
        return nil
    }

    /// Whole source visible inside r (bars around it). Used for the Mac screen.
    public static func fit(sourceW: Double, sourceH: Double, in r: MixRect) -> MixRect {
        guard sourceW > 0, sourceH > 0 else { return r }
        let s = min(r.w / sourceW, r.h / sourceH)
        let w = sourceW * s, h = sourceH * s
        return MixRect(x: r.x + (r.w - w) / 2, y: r.y + (r.h - h) / 2, w: w, h: h)
    }

    /// Source covers r completely (edges cropped by the caller). Used for cameras: no black bars around faces.
    public static func fill(sourceW: Double, sourceH: Double, in r: MixRect) -> MixRect {
        guard sourceW > 0, sourceH > 0 else { return r }
        let s = max(r.w / sourceW, r.h / sourceH)
        let w = sourceW * s, h = sourceH * s
        return MixRect(x: r.x + (r.w - w) / 2, y: r.y + (r.h - h) / 2, w: w, h: h)
    }

    /// Fade progress 0...1 (smoothstep so the dissolve starts and ends softly).
    public static func fadeProgress(elapsed: Double, duration: Double = MixTransition.fadeSeconds) -> Double {
        guard duration > 0 else { return 1 }
        let t = min(max(elapsed / duration, 0), 1)
        return t * t * (3 - 2 * t)
    }
}

/// Per-tile framing: Auto = cameras fill (no bars), the Mac screen fits (nothing cut off).
public enum MixFraming: String, CaseIterable, Codable {
    case auto, fill, fit
    public init(from decoder: Decoder) throws {
        self = MixFraming(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .auto
    }
}

/// What the mixer shows: a layout, up to 9 source slots (A–I), the main/on-air slot, PiP corner and framing.
public struct MixScene: Equatable, Codable {
    public static let slotCount = 9
    public var layout: MixLayout = .single
    public var slots: [String?] = Array(repeating: nil, count: MixScene.slotCount)
    /// The main slot (Single: the one on air; PiP/strip/sidebar/spotlight: the big one). A=0 … I=8.
    public var program: Int = 0
    public var transition: MixTransition = .fade
    public var corner: PipCorner = .bottomRight
    /// Framing override per slot index (missing = auto).
    public var framing: [Int: MixFraming] = [:]
    public var emptyTiles: [Int]? = nil
    /// v8.5: dragged dividers / diagonal / PiP windows, saved per layout (key = MixLayout.rawValue).
    public var params: [String: MixParams] = [:]
    /// v8.8: per-slot zoom / pan / colour / transform (missing = normal). Optional so older scenes load unchanged.
    public var looks: [Int: TileLook]? = nil
    public var overlays: MixOverlays? = nil
    /// Desired scene mic only. Legacy nil and decoded scenes never arm capture.
    public var audioSource: DexSceneAudioSource? = nil
    /// Confidence release (Q04): slots whose geometry/framing is locked. Optional so older scenes load unchanged.
    public var locks: [Int]? = nil
    /// Q22: PiP stacking order of the inset slots (first = bottom). Only used by the PiP layout; nil = A–I order.
    public var order: [Int]? = nil

    public var currentParams: MixParams {
        get { params[layout.rawValue] ?? MixParams() }
        set { params[layout.rawValue] = newValue.isEmpty ? nil : newValue }
    }
    /// "Reset layout": back to the default proportions for the current layout.
    public mutating func resetLayout() { params[layout.rawValue] = nil }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        layout = (try? c.decodeIfPresent(MixLayout.self, forKey: .layout)) ?? .single
        let s = (try? c.decodeIfPresent([String?].self, forKey: .slots)) ?? []
        slots = (0..<Self.slotCount).map { s[safe: $0] ?? nil }      // old 4-slot scenes grow to 9
        program = (try? c.decodeIfPresent(Int.self, forKey: .program)) ?? 0
        transition = (try? c.decodeIfPresent(MixTransition.self, forKey: .transition)) ?? .fade
        corner = (try? c.decodeIfPresent(PipCorner.self, forKey: .corner)) ?? .bottomRight
        framing = (try? c.decodeIfPresent([Int: MixFraming].self, forKey: .framing)) ?? [:]
        emptyTiles = try? c.decodeIfPresent([Int].self, forKey: .emptyTiles)
        params = (try? c.decodeIfPresent([String: MixParams].self, forKey: .params)) ?? [:]
        looks = try? c.decodeIfPresent([Int: TileLook].self, forKey: .looks)
        overlays = try? c.decodeIfPresent(MixOverlays.self, forKey: .overlays)
        audioSource = try? c.decodeIfPresent(DexSceneAudioSource.self, forKey: .audioSource)
        locks = (try? c.decodeIfPresent([Int].self, forKey: .locks))?.filter { (0..<Self.slotCount).contains($0) }
        order = (try? c.decodeIfPresent([Int].self, forKey: .order))?.filter { (0..<Self.slotCount).contains($0) }
    }

    /// Slot indexes shown, in tile order: the main first for main-based layouts, then the other filled
    /// slots in A–I order. Empty slots are skipped, so the layout adapts to how many cameras there are.
    /// PiP stacking: slots in `order` first (in that order), the rest after them in A–I order.
    func stacked(_ xs: [Int]) -> [Int] {
        guard layout == .pip, let o = order, !o.isEmpty else { return xs }
        func rank(_ x: Int) -> Int { o.firstIndex(of: x) ?? (o.count + x) }
        return xs.sorted { rank($0) < rank($1) }
    }

    public func visibleSlots() -> [Int] {
        let filled = stacked(slots.indices.filter { slots[$0] != nil })
        // v8.7: slots marked as an "empty tile" (shown black so a camera can be assigned to it) are shown too, after
        // the cameras, as long as the layout has room for them.
        let marks = (emptyTiles ?? []).filter { slots.indices.contains($0) && slots[$0] == nil }
        if layout != .single, !marks.isEmpty, filled.count + marks.count <= layout.slots {
            var order = stacked(filled + marks)
            if layout.hasMain, let p = order.firstIndex(of: program), p != 0 { order.remove(at: p); order.insert(program, at: 0) }
            return order
        }
        var order: [Int]
        if layout.hasMain {
            guard slots.indices.contains(program) else { return [] }
            order = slots[program] == nil ? [] : [program]
            if layout == .single { return order }
            order += filled.filter { $0 != program }
        } else {
            order = filled
        }
        return Array(order.prefix(layout.slots))
    }

    /// Source ids on screen, in MixGeometry.tiles order.
    public func visible() -> [String?] { visibleSlots().map { slots[$0] } }

    public func tiles(width: Double = Double(MixGeometry.outputWidth), height: Double = Double(MixGeometry.outputHeight)) -> [MixTile] {
        MixGeometry.tiles(layout, count: visibleSlots().count, corner: corner, params: currentParams, width: width, height: height)
    }

    /// Fill (true) or fit (false) for slot i, given whether its source prefers filling (cameras do).
    public func fills(slot i: Int, sourcePrefersFill: Bool) -> Bool {
        switch framing[i] ?? .auto {
        case .auto: return sourcePrefersFill
        case .fill: return true
        case .fit: return false
        }
    }

    /// Put a new source in the first empty slot (it never replaces another camera). Returns the slot, or nil if full.
    /// When this makes 2+ sources and the layout shows only one, switch to Side by side so both are on air.
    @discardableResult
    public mutating func add(_ id: String) -> Int? {
        if let i = slots.firstIndex(of: id) { return i }
        guard let i = slots.firstIndex(where: { $0 == nil }) else { return nil }
        slots[i] = id
        let count = slots.compactMap { $0 }.count
        if layout == .single && count >= 2 { layout = .sideBySide }
        return i
    }

    /// Whether going from this scene to `next` plays a fade. The NEW scene's switch setting decides
    /// (pick Cut, then the next change is a cut), and only when the picture actually changes.
    public func shouldFade(to next: MixScene) -> Bool {
        next.transition == .fade && (next.visible() != visible() || next.layout != layout || next.corner != corner)
    }

    /// Every source any slot uses (so the mixer only runs the cameras it needs).
    public var usedSources: Set<String> { Set(slots.compactMap { $0 }) }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Which virtual camera the mixer feeds. "DexCast Camera" (our own extension, needs the paid Apple
/// program to sign) wins when present; otherwise OBS's free, notarized camera extension.
/// v8.1: when the virtual camera stops taking frames (extension turned off, another app holding its
/// input), its queue stays full. After `stallSeconds` of that, the mixer reconnects (or reports it).
/// v8.2: an Android share started from DexCast → Camera names itself "<model> camera". When View Tablet
/// shows such a stream, the viewer also sends it to the virtual camera, so Zoom gets it with no mixer.
public enum CameraFeed {
    public static func isCameraStream(_ screenName: String) -> Bool {
        screenName.lowercased().hasSuffix(" camera")
    }
}

public enum SinkHealth {
    public static let stallSeconds: Double = 2

    /// `fullSince`: when the queue was first seen full (nil = it has room). Returns the new value and
    /// whether to drop the connection and look for the camera again.
    public static func check(queueFull: Bool, fullSince: Double?, now: Double) -> (fullSince: Double?, reconnect: Bool) {
        guard queueFull else { return (nil, false) }
        guard let since = fullSince else { return (now, false) }
        return (since, now - since >= stallSeconds)
    }
}

public enum VirtualCameraChoice {
    public static let ownName = "DexCast Camera"
    public static let obsName = "OBS Virtual Camera"
    public static let preferred = [ownName, obsName]

    public static func pick(_ deviceNames: [String]) -> String? {
        preferred.first { deviceNames.contains($0) }
    }

    /// Never offer a virtual camera as a mixer input (it would feed itself).
    public static func isVirtual(_ name: String) -> Bool {
        let n = name.lowercased()
        return preferred.contains(name) || n.contains("virtual camera") || n.contains("dexcast camera")
    }
}

/// {"type":"camera","facing":"front"|"back"|"flip"} for the Android camera (protocol extension, v8).
public enum CameraCommand {
    public static let type = "camera"
    public static let facings: Set<String> = ["front", "back", "flip"]

    public static func json(facing: String) -> Data? {
        guard facings.contains(facing) else { return nil }
        return try? JSONSerialization.data(withJSONObject: ["type": type, "facing": facing], options: [.sortedKeys])
    }

    /// 4-byte big-endian length + JSON, like every control message.
    public static func framed(facing: String) -> Data? {
        guard let body = json(facing: facing) else { return nil }
        var d = Data()
        d.appendBE(UInt32(body.count))
        d.append(body)
        return d
    }
}

/// Where the mixer keeps each Android camera's pairing token (one file per device), so pairing the
/// phone never replaces the token View Tablet uses for the tablet.
public enum CameraTrust {
    public static func fileName(forDevice name: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(name.map { allowed.contains($0) ? $0 : "_" }).prefix(80)
        return "camera-trust-\(cleaned.isEmpty ? "device" : String(cleaned)).json"
    }

    public static func url(forDevice name: String) -> URL {
        ViewerTrustFile.defaultURL().deletingLastPathComponent().appendingPathComponent(fileName(forDevice: name))
    }
}
