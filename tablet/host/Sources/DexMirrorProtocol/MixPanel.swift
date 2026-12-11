import Foundation

/// v8.9 (Impeccable pass): plain rules behind the mixer window's controls, kept here so they are unit-tested on Linux.

/// One "Framing" choice per tile. 0.8.8 had two overlapping lists (scene framing Auto/Fill/Fit and the feed's
/// Fit: Auto/Fill/Fit/Stretch); the menu now shows one list and writes the same stored fields as before.
public enum TileFramingChoice: String, CaseIterable {
    case auto, fill, fit, stretch

    public var title: String {
        switch self {
        case .auto: return "Auto"
        case .fill: return "Fill (crop the edges)"
        case .fit: return "Fit (whole picture)"
        case .stretch: return "Stretch"
        }
    }

    /// What a tile uses now: the feed's own fit wins over the tile framing (same rule as LookGeometry.mode).
    public static func current(look: TileLook, framing: MixFraming?) -> TileFramingChoice {
        switch look.fit {
        case .fill: return .fill
        case .fit: return .fit
        case .stretch: return .stretch
        case .scene:
            switch framing ?? .auto {
            case .auto: return .auto
            case .fill: return .fill
            case .fit: return .fit
            }
        }
    }

    /// Auto / Fill / Fit set the tile framing and clear the feed override; Stretch sets the feed override.
    public func apply(to scene: inout MixScene, slot: Int) {
        var look = scene.look(slot)
        switch self {
        case .auto: scene.framing[slot] = nil; look.fit = .scene
        case .fill: scene.framing[slot] = .fill; look.fit = .scene
        case .fit: scene.framing[slot] = .fit; look.fit = .scene
        case .stretch: look.fit = .stretch
        }
        scene.setLook(slot, look)
    }
}

public enum MixPanel {
    /// Rows of three slot pickers to show (A–C, D–F, G–I). Slots aren't tile positions (the layout takes the filled
    /// slots in order), so every row with a camera stays, plus the row holding the first free slot so there is always
    /// somewhere to add one. Untouched rows stay hidden instead of showing nine pickers all the time.
    public static func visibleRows(_ slots: [String?]) -> Int {
        let rows = max(1, (slots.count + 2) / 3)
        let lastFilled = slots.lastIndex { $0 != nil }.map { $0 / 3 + 1 } ?? 1
        let firstFree = slots.firstIndex { $0 == nil }.map { $0 / 3 + 1 } ?? rows
        return min(rows, max(1, lastFilled, firstFree))
    }

    /// A 6-digit pairing code from what was typed ("123 456", " 123456 ", "123-456" all work), or nil.
    public static func pairCode(_ typed: String) -> String? {
        let digits = typed.filter { !$0.isWhitespace && $0 != "-" }
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return digits
    }
}

/// v8.10: how a camera's status line reads at a glance (the colored dot in the status strip under the preview).
public enum CameraStatusKind: Equatable {
    case live, waiting, problem

    public static func of(_ status: String) -> CameraStatusKind {
        let s = status.lowercased()
        for w in ["couldn't", "could not", "failed", "permission", "error", "refused", "lost", "stopped", "denied"] where s.contains(w) { return .problem }
        for w in ["needs", "connecting", "not started", "waiting", "starting", "…", "..."] where s.contains(w) { return .waiting }
        return .live
    }
}

public extension MixPanel {
    /// ⌘1 … ⌘9 for layouts 1–9 and ⌘0 for layout 10 (the order of MixLayout.allCases).
    static func layoutKey(_ index: Int) -> String? {
        guard index >= 0, index < 10 else { return nil }
        return index == 9 ? "0" : String(index + 1)
    }

    /// The next (step 1) or previous (step -1) tile for keyboard selection, wrapping around; nil when no tiles.
    static func step(from current: Int?, through slots: [Int], by step: Int) -> Int? {
        guard !slots.isEmpty else { return nil }
        guard let c = current, let i = slots.firstIndex(of: c) else { return step >= 0 ? slots.first : slots.last }
        let n = slots.count
        return slots[((i + step) % n + n) % n]
    }
}

/// v8.10: per-group resets for the "Adjust this feed" panel.
public extension TileLook {
    mutating func resetCrop() { cropLeft = 0; cropRight = 0; cropTop = 0; cropBottom = 0 }
}

/// v8.10: how a slider value reads in the "Adjust this feed" panel.
public enum LookReadout {
    case percent, degrees, factor
    public func text(_ v: Double) -> String {
        switch self {
        case .percent: return "\(Int((v * 100).rounded())) %"
        case .degrees: return "\(Int(v.rounded()))°"
        case .factor: return String(format: "%.2f", v)
        }
    }
}
