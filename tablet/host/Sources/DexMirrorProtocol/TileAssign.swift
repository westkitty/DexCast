import Foundation

/// v8.7: assign a camera to a tile of the mixer preview (right-click / ctrl-click / the "⋯" button on the tile).
/// A "tile" is one slot as it appears on screen; `slots` is parallel to MixScene.tiles() and to visibleSlots().
public struct MixTileRef: Equatable {
    /// Index into MixScene.tiles() (drawing order).
    public var tile: Int
    /// The slot (A = 0 … I = 8) shown in that tile.
    public var slot: Int
    /// Normalized frame (0…1, top-left origin) and clip of the tile, for drawing and hit-testing.
    public var rect: MixRect
    public var clip: MixClip
    public init(tile: Int, slot: Int, rect: MixRect, clip: MixClip) {
        self.tile = tile; self.slot = slot; self.rect = rect; self.clip = clip
    }
    public var isInset: Bool { clip == .rect }
}

public enum TileAssign {
    static let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)

    /// Every slot shown on screen, in tile order.
    public static func tiles(_ s: MixScene) -> [MixTileRef] {
        let vis = s.visibleSlots()
        let t = s.tiles()
        return vis.indices.compactMap { i in
            guard i < t.count else { return nil }
            let r = t[i].rect
            return MixTileRef(tile: i, slot: vis[i], rect: MixRect(x: r.x / W, y: r.y / H, w: r.w / W, h: r.h / H), clip: t[i].clip)
        }
    }

    /// The tile under a point (fractions of the frame). Smaller windows that sit on top of a bigger one (PiP insets,
    /// spotlight thumbnails) win; the diagonal uses the slanted line. nil = outside the picture.
    public static func tile(at x: Double, y: Double, in s: MixScene) -> MixTileRef? {
        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
        let all = tiles(s)
        for ref in all.reversed() {                           // drawn later = on top
            if ref.clip == .rect {
                let r = ref.rect
                if x >= r.x && x < r.x + r.w && y >= r.y && y < r.y + r.h { return ref }
            }
        }
        if s.layout == .diagonal, all.count >= 2 {
            let d = MixEdit.diagonal(s)
            let sideA = MixGeometry.onDiagonalA(x: x * W, y: y * H, top: d.top, bottom: d.bottom, width: W, height: H)
            return all.first { $0.clip == (sideA ? .diagonalA : .diagonalB) } ?? all.first
        }
        // Background of a main-based layout: the main tile. Anything else: the biggest tile holding it.
        if let main = all.first, all.contains(where: { $0.clip != .rect }) == false { return main }
        return all.first
    }

    /// Where the "⋯" button sits, in normalized frame coordinates: near the top-right of the tile, clear of a
    /// draggable divider and of the PiP resize grips. For a diagonal half it sits in the middle of that side.
    public static func button(_ ref: MixTileRef, in s: MixScene) -> (x: Double, y: Double) {
        switch ref.clip {
        case .diagonalA:
            let d = MixEdit.diagonal(s)
            return ((d.top + d.bottom) / 4, 0.5)
        case .diagonalB:
            let d = MixEdit.diagonal(s)
            return (1 - (1 - (d.top + d.bottom) / 2) / 2, 0.5)
        case .rect:
            return (ref.rect.x + ref.rect.w - 0.035, ref.rect.y + 0.035 * W / H)
        }
    }

    /// Adds an empty tile to the layout when there is room, so the user can point at a tile that has no camera.
    /// Returns the slot it uses, or nil when the layout is full (or for Single, which only has one tile).
    @discardableResult
    public static func addEmptyTile(_ s: inout MixScene) -> Int? {
        let shown = s.visibleSlots().count
        guard s.layout != .single, shown < s.layout.slots, shown < MixScene.slotCount else { return nil }
        let used = Set(s.visibleSlots())
        guard let i = (0..<MixScene.slotCount).first(where: { !used.contains($0) }) else { return nil }
        s.emptyTiles = (s.emptyTiles ?? []).filter { $0 != i } + [i]
        return i
    }

    static func dropMarker(_ s: inout MixScene, _ slot: Int) {
        s.emptyTiles = s.emptyTiles?.filter { $0 != slot }
        if s.emptyTiles?.isEmpty == true { s.emptyTiles = nil }
    }

    /// "Put this camera in this slot." If the camera is already in another slot the two swap, so no camera is
    /// shown twice and no second Android session is started. `nil` = empty the tile.
    public static func assign(_ s: inout MixScene, slot: Int, source: String?) {
        guard s.slots.indices.contains(slot) else { return }
        let old = s.slots[slot]
        if let src = source, let other = s.slots.indices.first(where: { s.slots[$0] == src && $0 != slot }) {
            s.slots[other] = old                                 // swap
            if old == nil { s.emptyTiles = (s.emptyTiles ?? []) + [other] }   // the other tile stays, now empty
        }
        s.slots[slot] = source
        if source == nil, !(s.emptyTiles ?? []).contains(slot) { s.emptyTiles = (s.emptyTiles ?? []) + [slot] }
        if source != nil { dropMarker(&s, slot) }
    }

    /// Make `slot` the main / on-air one (main-based layouts).
    public static func makeMain(_ s: inout MixScene, slot: Int) {
        guard s.slots.indices.contains(slot) else { return }
        if s.slots[slot] == nil { return }
        s.program = slot
    }
}
