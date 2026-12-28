import Foundation

// Confidence release: unmistakable PiP manipulation. Pure geometry (fractions of the output frame, top-left origin),
// unit tested on Linux. The AppKit overlay draws exactly the rectangles returned here and hit-tests with the same
// functions, so what the user sees is what the mouse grabs.

/// Per-point scale: how much of the output frame (normalized x, y) one view point covers in the current preview.
public struct PointScale: Equatable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public init(_ map: MixViewMap) { let s = map.slop(points: 1); x = s.x; y = s.y }
}

public enum PipGrip {
    /// Full grip: 56 × 28 pt (six dots). Compact grip for small insets: 30 × 20 pt. Below that the tile is too small
    /// for a grip that leaves room for the menu and resize edges; Option-drag and the keyboard still move it.
    public static let fullW = 56.0, fullH = 28.0, compactW = 30.0, compactH = 20.0
    /// Matches MixerEditOverlay.grabPoints: the band along each edge that resizes. The grip starts below it.
    public static let edgeBand = 9.0
    /// Matches MixerEditOverlay.buttonPoints (28) + its 5 pt click margin, so grip and ⋯ never overlap.
    public static let menuRadius = 19.0
    public static let gap = 3.0

    public enum Size: Equatable { case full, compact }

    /// The grip rectangle for an inset `r` (normalized). nil = no room (tiny tile). `menu` = the ⋯ button centre
    /// (normalized) when it sits on this tile, so the grip moves out of its way.
    public static func rect(for r: MixRect, scale k: PointScale, menu: (x: Double, y: Double)? = nil) -> (rect: MixRect, size: Size)? {
        let wPt = r.w / k.x, hPt = r.h / k.y
        for (size, gw, gh) in [(Size.full, fullW, fullH), (Size.compact, compactW, compactH)] {
            // Needs the grip, two edge bands, and some picture left below it to pan.
            guard wPt >= gw + 2 * edgeBand + 4, hPt >= gh + 2 * edgeBand + 12 else { continue }
            var x = r.x + (r.w - gw * k.x) / 2
            let y = r.y + (edgeBand + gap) * k.y
            if let m = menu {
                // Keep the grip's right edge left of the menu button's circle (and its click margin).
                let menuLeft = m.x - (menuRadius + 1) * k.x
                let menuBottom = m.y + menuRadius * k.y
                if x + gw * k.x > menuLeft, y < menuBottom {
                    x = menuLeft - gw * k.x
                }
            }
            // Still inside the tile, clear of the left resize band?
            guard x >= r.x + (edgeBand + gap) * k.x else { continue }
            return (MixRect(x: x, y: y, w: gw * k.x, h: gh * k.y), size)
        }
        return nil
    }

    /// The six dots (2 rows × 3), as centres in normalized coordinates, for drawing.
    public static func dots(in g: MixRect) -> [(x: Double, y: Double)] {
        var out: [(Double, Double)] = []
        for row in 0..<2 { for col in 0..<3 {
            out.append((g.x + g.w * (0.3 + 0.2 * Double(col)), g.y + g.h * (0.35 + 0.3 * Double(row))))
        } }
        return out.map { (x: $0.0, y: $0.1) }
    }

    public static func contains(_ g: MixRect, x: Double, y: Double) -> Bool {
        x >= g.x && x <= g.x + g.w && y >= g.y && y <= g.y + g.h
    }
}

/// What a pointer-down starts, resolved once and kept for the whole gesture.
public enum MixGesture: Equatable {
    /// The tile's ⋯ button (opens its menu on release).
    case menu(slot: Int)
    /// The grip, Option-drag, a resize edge, a divider or the diagonal.
    case drag(MixDrag)
    /// Drag the picture inside its tile (framing).
    case pan(slot: Int)
}

public enum PipEditor {
    static let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)

    /// The slot shown in PiP inset `index` (0 = first small window), if any.
    public static func slot(ofInset index: Int, in s: MixScene) -> Int? {
        guard s.layout == .pip else { return nil }
        return s.visibleSlots()[safe: index + 1]
    }

    /// The inset index showing `slot` (nil = not a PiP inset).
    public static func inset(ofSlot slot: Int, in s: MixScene) -> Int? {
        guard s.layout == .pip, let i = s.visibleSlots().firstIndex(of: slot), i > 0 else { return nil }
        return i - 1
    }

    /// The ⋯ button centre of the tile showing `slot`.
    public static func menuPoint(slot: Int, in s: MixScene) -> (x: Double, y: Double)? {
        guard let ref = TileAssign.tiles(s).first(where: { $0.slot == slot }) else { return nil }
        return TileAssign.button(ref, in: s)
    }

    /// Grip rectangles of every editable inset, by inset index (top-most last).
    public static func grips(_ s: MixScene, scale k: PointScale) -> [(index: Int, slot: Int, rect: MixRect, size: PipGrip.Size)] {
        MixEdit.pipRects(s).enumerated().compactMap { i, r in
            guard let slot = slot(ofInset: i, in: s), !s.isLocked(slot) else { return nil }
            guard let g = PipGrip.rect(for: r, scale: k, menu: menuPoint(slot: slot, in: s)) else { return nil }
            return (i, slot, g.rect, g.size)
        }
    }

    /// Resolves a pointer-down at (x, y) into one gesture, in priority order: menu > grip > resize/divider >
    /// Option-drag move > pan the picture. Honors z-order (later insets are on top), locks and empty tiles.
    /// `menuSlots` = tiles whose ⋯ button is visible/clickable right now.
    public static func resolve(_ s: MixScene, x: Double, y: Double, scale k: PointScale, grabPoints: Double = 9,
                               menuPoints: Double = 28, menuSlots: Set<Int>? = nil, moveTile: Bool = false) -> MixGesture? {
        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
        // 1. ⋯ buttons (topmost tile first).
        for ref in TileAssign.tiles(s).reversed() where menuSlots?.contains(ref.slot) ?? true {
            let b = TileAssign.button(ref, in: s)
            if hypot((x - b.x) / k.x, (y - b.y) / k.y) <= menuPoints / 2 + 5 { return .menu(slot: ref.slot) }
        }
        let rects = MixEdit.pipRects(s)
        let top = TileAssign.tile(at: x, y: y, in: s)
        // 2. Grip of the topmost inset under the pointer (a lower inset's grip never wins through a higher one).
        for g in grips(s, scale: k).reversed() where PipGrip.contains(g.rect, x: x, y: y) {
            guard top?.slot == g.slot else { break }          // a higher inset covers this grip here
            let r = rects[g.index]
            return .drag(.pipMove(index: g.index, dx: x - r.x, dy: y - r.y))
        }
        // 3. Resize edges, dividers, diagonal (MixEdit.hit), minus locked tiles.
        let sl = (x: grabPoints * k.x, y: grabPoints * k.y)
        if let d = MixEdit.hit(s, x: x, y: y, slopX: sl.x, slopY: sl.y) {
            switch d {
            case let .pipMove(i, _, _):
                if let slot = slot(ofInset: i, in: s), !s.isLocked(slot), moveTile { return .drag(d) }
            case let .pipResize(i, _):
                if let slot = slot(ofInset: i, in: s), !s.isLocked(slot) { return .drag(d) }
                if let slot = slot(ofInset: i, in: s), s.isLocked(slot) { return nil }
            default:
                if !s.layoutLocked { return .drag(d) }
            }
        }
        // 4. Pan the picture of a tile that has a camera.
        if let t = top, s.slots[safe: t.slot] ?? nil != nil, !s.isLocked(t.slot) { return .pan(slot: t.slot) }
        return nil
    }

    /// True if tile `a` is drawn above tile `b`.
    static func isAbove(_ a: Int, _ b: Int, in s: MixScene) -> Bool {
        let v = s.visibleSlots()
        guard let ia = v.firstIndex(of: a), let ib = v.firstIndex(of: b) else { return false }
        return ia > ib
    }

    // MARK: Q05 keyboard nudging

    /// Moves inset `index` by (dxPx, dyPx) output pixels, clamped to the frame. Returns false if nothing moved.
    @discardableResult
    public static func nudge(_ s: inout MixScene, inset index: Int, dxPx: Double, dyPx: Double) -> Bool {
        guard let slot = slot(ofInset: index, in: s), !s.isLocked(slot) else { return false }
        var rects = MixEdit.pipRects(s)
        guard rects.indices.contains(index) else { return false }
        let r = rects[index]
        let nx = min(max(r.x + dxPx / W, 0), 1 - r.w), ny = min(max(r.y + dyPx / H, 0), 1 - r.h)
        // Geometry is whole output pixels: less than half a pixel of change is no change.
        guard abs(nx - r.x) * W >= 0.5 || abs(ny - r.y) * H >= 0.5 else { return false }
        rects[index].x = nx; rects[index].y = ny
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    // MARK: Q06 precise positioning

    public static let minFraction = 0.1, maxFraction = 0.8

    /// Validated frame in output pixels. `keepAspect` keeps 16:9 (normalized w == h), using the width.
    public enum FrameError: Error, Equatable { case notInset, locked, tooSmall, tooLarge, outside }

    public static func validate(x: Double, y: Double, w: Double, h: Double, keepAspect: Bool) -> Result<MixRect, FrameError> {
        guard [x, y, w, h].allSatisfy({ $0.isFinite }) else { return .failure(.outside) }
        let nw = w / W, nh = keepAspect ? nw : h / H
        if nw < minFraction - 1e-9 || nh < minFraction - 1e-9 { return .failure(.tooSmall) }
        if nw > maxFraction + 1e-9 || nh > maxFraction + 1e-9 { return .failure(.tooLarge) }
        let nx = x / W, ny = y / H
        if nx < -1e-9 || ny < -1e-9 || nx + nw > 1 + 1e-9 || ny + nh > 1 + 1e-9 { return .failure(.outside) }
        return .success(MixRect(x: nx, y: ny, w: nw, h: nh))
    }

    public static func setFrame(_ s: inout MixScene, inset index: Int, x: Double, y: Double, w: Double, h: Double,
                                keepAspect: Bool) -> Result<MixRect, FrameError> {
        guard let slot = slot(ofInset: index, in: s) else { return .failure(.notInset) }
        guard !s.isLocked(slot) else { return .failure(.locked) }
        let v = validate(x: x, y: y, w: w, h: h, keepAspect: keepAspect)
        guard case let .success(r) = v else { return v }
        var rects = MixEdit.pipRects(s)
        guard rects.indices.contains(index) else { return .failure(.notInset) }
        rects[index] = r
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return .success(r)
    }

    /// The frame in whole output pixels, for the position fields.
    public static func framePx(_ s: MixScene, inset index: Int) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard let r = MixEdit.pipRects(s)[safe: index] else { return nil }
        return (Int((r.x * W).rounded()), Int((r.y * H).rounded()), Int((r.w * W).rounded()), Int((r.h * H).rounded()))
    }

    /// "Reset": this inset goes back to its default place in the picked corner (other insets keep theirs).
    @discardableResult
    public static func resetInset(_ s: inout MixScene, inset index: Int) -> Bool {
        guard let slot = slot(ofInset: index, in: s), !s.isLocked(slot) else { return false }
        var rects = MixEdit.pipRects(s)
        let defaults = MixGeometry.tiles(.pip, count: s.visibleSlots().count, corner: s.corner)
        guard rects.indices.contains(index), let d = defaults[safe: index + 1] else { return false }
        rects[index] = MixRect(x: d.rect.x / W, y: d.rect.y / H, w: d.rect.w / W, h: d.rect.h / H)
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    // MARK: Q07 size presets

    public enum SizePreset: String, CaseIterable, Codable {
        case small, medium, large
        public var fraction: Double { switch self { case .small: return 0.2; case .medium: return 0.28; case .large: return 0.4 } }
        public var label: String { switch self { case .small: return "Small"; case .medium: return "Medium"; case .large: return "Large" } }
    }

    /// Resizes inset `index` to the preset, anchored at the corner it is nearest to (so it stays where the user
    /// put it), then kept inside the frame with the default 2 % margin when it touches an edge.
    @discardableResult
    public static func applyPreset(_ s: inout MixScene, inset index: Int, _ preset: SizePreset) -> Bool {
        guard let slot = slot(ofInset: index, in: s), !s.isLocked(slot) else { return false }
        var rects = MixEdit.pipRects(s)
        guard rects.indices.contains(index) else { return false }
        let r = rects[index], f = preset.fraction, m = 0.02
        let upright = isPortrait(r)
        let fw = upright ? f * H / W : f, fh = upright ? f * W / H : f
        let right = r.midX > 0.5, bottom = r.midY > 0.5
        var x = right ? r.x + r.w - fw : r.x
        var y = bottom ? r.y + r.h - fh : r.y
        x = min(max(x, 0), 1 - fw); y = min(max(y, 0), 1 - fh)
        if x < m && !right { x = min(m, 1 - fw) }
        if y < m && !bottom { y = min(m, 1 - fh) }
        if x + fw > 1 - m && right { x = max(1 - m - fw, 0) }
        if y + fh > 1 - m && bottom { y = max(1 - m - fh, 0) }
        rects[index] = MixRect(x: x, y: y, w: fw, h: fh)
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }

    // MARK: portrait windows

    /// Taller than wide on screen (`r` is normalized to the 16:9 output).
    public static func isPortrait(_ r: MixRect) -> Bool { r.h * H > r.w * W }

    /// Turns inset `index` upright (or back to wide) by swapping its sides, anchored at the corner it is nearest to.
    /// False when it is locked or already has that shape.
    @discardableResult
    public static func setPortrait(_ s: inout MixScene, inset index: Int, _ portrait: Bool) -> Bool {
        guard let slot = slot(ofInset: index, in: s), !s.isLocked(slot) else { return false }
        var rects = MixEdit.pipRects(s)
        guard rects.indices.contains(index), isPortrait(rects[index]) != portrait else { return false }
        let r = rects[index]
        var w = r.h * H / W, h = r.w * W / H
        let shrink = min(1, 1 / w, 1 / h)
        w *= shrink; h *= shrink
        let x = r.midX > 0.5 ? r.x + r.w - w : r.x, y = r.midY > 0.5 ? r.y + r.h - h : r.y
        rects[index] = MixRect(x: min(max(x, 0), 1 - w), y: min(max(y, 0), 1 - h), w: w, h: h)
        var p = s.currentParams; p.pip = rects; s.currentParams = p
        return true
    }
}

// MARK: Q01 / Q02 snapping and guides

/// A preview-only alignment guide (normalized). Never drawn into the output.
public enum MixGuide: Equatable {
    case vertical(x: Double)
    case horizontal(y: Double)
}

public enum MixSnap {
    /// Default tolerance in view points (Settings can change it). 0 = snapping off.
    public static let defaultPoints = 8.0
    public static let tolerancePointsKey = "mixerSnapPoints"

    /// Snap targets for an inset: frame edges and centre lines, the 2 % margin, and the edges/centres of the other
    /// insets (neighbours). Returns x targets and y targets.
    public static func targets(_ s: MixScene, excluding index: Int) -> (xs: [Double], ys: [Double]) {
        var xs = [0, 0.5, 1, 0.02, 0.98], ys = [0, 0.5, 1, 0.02 * 16 / 9, 1 - 0.02 * 16 / 9]
        for (i, r) in MixEdit.pipRects(s).enumerated() where i != index {
            xs += [r.x, r.midX, r.x + r.w]
            ys += [r.y, r.midY, r.y + r.h]
        }
        return (xs, ys)
    }

    /// Snap a moving rectangle: whichever of its left / centre / right (top / middle / bottom) is closest to a target
    /// within tolerance moves onto it. Size never changes. Returns the snapped rect and the guides that matched.
    public static func move(_ r: MixRect, targets t: (xs: [Double], ys: [Double]), tolX: Double, tolY: Double) -> (MixRect, [MixGuide]) {
        var out = r, guides: [MixGuide] = []
        func best(_ edges: [Double], _ ts: [Double], _ tol: Double) -> (shift: Double, at: Double)? {
            var pick: (Double, Double)?
            for e in edges { for tv in ts {
                let d = tv - e
                if abs(d) <= tol, abs(d) < abs(pick?.0 ?? .infinity) { pick = (d, tv) }
            } }
            return pick.map { (shift: $0.0, at: $0.1) }
        }
        if tolX > 0, let bx = best([r.x, r.midX, r.x + r.w], t.xs, tolX) {
            out.x = min(max(r.x + bx.shift, 0), 1 - r.w)
            // Every edge/centre now on a target gets a guide (e.g. same-size neighbours align on both edges).
            for e in [out.x, out.midX, out.x + out.w] { for tv in Set(t.xs) where abs(tv - e) < 1e-6 { guides.append(.vertical(x: tv)) } }
        }
        if tolY > 0, let by = best([r.y, r.midY, r.y + r.h], t.ys, tolY) {
            out.y = min(max(r.y + by.shift, 0), 1 - r.h)
            for e in [out.y, out.midY, out.y + out.h] { for tv in Set(t.ys) where abs(tv - e) < 1e-6 { guides.append(.horizontal(y: tv)) } }
        }
        return (out, guides)
    }

    /// Snap a resize: the moving edge lands on a target when within tolerance (keeps 16:9 when `square`).
    public static func resize(_ r: MixRect, handle: PipHandle, targets t: (xs: [Double], ys: [Double]),
                              tolX: Double, tolY: Double) -> (MixRect, [MixGuide]) {
        let movesRight = [.bottomRight, .topRight, .right].contains(handle)
        let movesLeft = [.bottomLeft, .topLeft, .left].contains(handle)
        let movesBottom = [.bottomRight, .bottomLeft, .bottom].contains(handle)
        let movesTop = [.topLeft, .topRight, .top].contains(handle)
        func near(_ v: Double, _ ts: [Double], _ tol: Double) -> Double? {
            ts.filter { abs($0 - v) <= tol }.min { abs($0 - v) < abs($1 - v) }
        }
        var w = r.w, guides: [MixGuide] = []
        if tolX > 0, movesRight, let tv = near(r.x + r.w, t.xs, tolX) { w = tv - r.x; guides.append(.vertical(x: tv)) }
        else if tolX > 0, movesLeft, let tv = near(r.x, t.xs, tolX) { w = r.x + r.w - tv; guides.append(.vertical(x: tv)) }
        else if tolY > 0, movesBottom, let tv = near(r.y + r.h, t.ys, tolY) { w = tv - r.y; guides.append(.horizontal(y: tv)) }
        else if tolY > 0, movesTop, let tv = near(r.y, t.ys, tolY) { w = r.y + r.h - tv; guides.append(.horizontal(y: tv)) }
        w = min(max(w, PipEditor.minFraction), PipEditor.maxFraction)
        let x = movesLeft ? r.x + r.w - w : r.x, y = movesTop ? r.y + r.h - w : r.y
        guard x >= -1e-9, y >= -1e-9, x + w <= 1 + 1e-9, y + w <= 1 + 1e-9 else { return (r, []) }
        return (MixRect(x: x, y: y, w: w, h: w), guides)
    }

    /// Applies a drag and then snaps (unless `bypass`, e.g. ⌘ held). Returns the guides to draw.
    @discardableResult
    public static func drag(_ s: inout MixScene, _ d: MixDrag, x: Double, y: Double, scale k: PointScale,
                            points: Double = defaultPoints, bypass: Bool = false) -> [MixGuide] {
        MixEdit.drag(&s, d, x: x, y: y)
        guard !bypass, points > 0 else { return [] }
        let tol = (x: points * k.x, y: points * k.y)
        switch d {
        case let .pipMove(i, _, _):
            var rects = MixEdit.pipRects(s)
            guard rects.indices.contains(i) else { return [] }
            let (r, g) = move(rects[i], targets: targets(s, excluding: i), tolX: tol.x, tolY: tol.y)
            rects[i] = r
            var p = s.currentParams; p.pip = rects; s.currentParams = p
            return g
        case let .pipResize(i, h):
            var rects = MixEdit.pipRects(s)
            guard rects.indices.contains(i) else { return [] }
            let (r, g) = resize(rects[i], handle: h, targets: targets(s, excluding: i), tolX: tol.x, tolY: tol.y)
            rects[i] = r
            var p = s.currentParams; p.pip = rects; s.currentParams = p
            return g
        default:
            return []
        }
    }
}

// MARK: Q04 locks

extension MixScene {
    /// Slots whose geometry and framing can't be edited (move, resize, pan, zoom, nudge, presets).
    public func isLocked(_ slot: Int) -> Bool { locks?.contains(slot) == true }
    /// Dividers / diagonal are locked when every visible tile is locked.
    public var layoutLocked: Bool {
        let v = visibleSlots()
        return !v.isEmpty && v.allSatisfy { isLocked($0) }
    }
    public mutating func setLocked(_ slot: Int, _ on: Bool) {
        var l = Set(locks ?? [])
        if on { l.insert(slot) } else { l.remove(slot) }
        locks = l.isEmpty ? nil : l.sorted()
    }
}
