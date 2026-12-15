import Foundation

/// M07: decides how much each network camera should send, from where it appears.
/// On-air and preview (draft) feeds are prioritized; a feed's quality follows its tile size; feeds that
/// appear nowhere drop to a low-cost standby that stays connected, so switching to them is still instant.
/// Upgrades happen at once (never starve what's on screen); downgrades wait for `downgradeAfter` seconds
/// of steady demand and at most one change per `minGap`, so a source never oscillates. A manual pin wins.
public enum FeedTier: Int, Comparable, Codable, CaseIterable {
    case standby = 0, small = 1, full = 2
    public static func < (a: FeedTier, b: FeedTier) -> Bool { a.rawValue < b.rawValue }
    /// What the planner asks the device for.
    public var preset: QualityPreset { switch self { case .full: return .sharp; case .small: return .balanced; case .standby: return .fast } }
    public var label: String { switch self { case .full: return "full quality"; case .small: return "reduced (small tile)"; case .standby: return "standby (hidden)" } }
}

public struct FeedDemand: Equatable {
    /// Largest share of the output frame (0…1) the source covers in the live scene or the draft being prepared.
    public var area: Double
    public var onAir: Bool
    public var inDraft: Bool
    public init(area: Double, onAir: Bool, inDraft: Bool) { self.area = area; self.onAir = onAir; self.inDraft = inDraft }

    /// A tile at or above a quarter of the frame needs full detail; smaller visible tiles get the middle tier.
    public static let fullArea = 0.25
    public var tier: FeedTier {
        guard onAir || inDraft else { return .standby }
        return area >= Self.fullArea ? .full : .small
    }

    /// Demand per source id from the live scene and (Studio Mode) the draft scene.
    public static func from(live: MixScene, draft: MixScene?) -> [String: FeedDemand] {
        var out: [String: FeedDemand] = [:]
        func add(_ s: MixScene, onAir: Bool) {
            for t in TileAssign.tiles(s) {
                guard t.slot < s.slots.count, let id = s.slots[t.slot] else { continue }
                var a = t.rect.w * t.rect.h
                if t.clip != .rect { a *= 0.5 }   // each half of a diagonal is a triangle-ish share
                var d = out[id] ?? FeedDemand(area: 0, onAir: false, inDraft: false)
                d.area = max(d.area, min(1, a))
                if onAir { d.onAir = true } else { d.inDraft = true }
                out[id] = d
            }
        }
        add(live, onAir: true)
        if let draft { add(draft, onAir: false) }
        return out
    }
}

public struct FeedPlanner {
    public var downgradeAfter: Double = 10
    public var minGap: Double = 5
    /// Manual override per source: always this tier.
    public var pinned: [String: FeedTier] = [:]
    public private(set) var current: [String: FeedTier] = [:]
    private var lowerSince: [String: Double] = [:]
    private var lastChange: [String: Double] = [:]

    public init() {}

    /// Feed in the demand for every connected source; returns the sources whose tier changed now.
    public mutating func update(demand: [String: FeedDemand], sources: [String], now: Double) -> [String: FeedTier] {
        var changes: [String: FeedTier] = [:]
        for id in sources {
            let want = pinned[id] ?? (demand[id]?.tier ?? .standby)
            guard let have = current[id] else {
                // A new source starts at what it's needed for.
                current[id] = want; lastChange[id] = now; changes[id] = want; continue
            }
            if want == have { lowerSince[id] = nil; continue }
            if want > have || pinned[id] != nil {
                // Upgrade (or manual choice): immediately; the picture on screen comes first.
                current[id] = want; lastChange[id] = now; lowerSince[id] = nil; changes[id] = want; continue
            }
            let since = lowerSince[id] ?? now
            lowerSince[id] = since
            if now - since >= downgradeAfter && now - (lastChange[id] ?? -.infinity) >= minGap {
                current[id] = want; lastChange[id] = now; lowerSince[id] = nil; changes[id] = want
            }
        }
        for id in current.keys where !sources.contains(id) { current[id] = nil; lowerSince[id] = nil; lastChange[id] = nil }
        return changes
    }
}
