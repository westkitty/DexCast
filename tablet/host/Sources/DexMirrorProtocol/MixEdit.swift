import Foundation

/// v8.5: drag-to-edit in the mixer preview. Pure geometry so it is unit-tested on Linux.
/// Points are fractions of the output frame (0…1, origin top-left).
public enum MixDrag: Equatable {
    case splitX
    case splitY
    case diagTop
    case diagBottom
    /// Move the whole diagonal sideways; `grab` is where the line was grabbed (its mid-height x).
    case diagMove(grab: Double, top: Double, bottom: Double)
    /// Move PiP window `index` (0 = first small window); dx/dy = grab offset inside the window.
    case pipMove(index: Int, dx: Double, dy: Double)
    case pipResize(index: Int)
}

/// Something to draw over the preview so the user sees what can be dragged.
public enum MixHandle: Equatable {
    case line(x1: Double, y1: Double, x2: Double, y2: Double)
    case box(MixRect)
}

public enum MixEdit {
    static let tol = 0.025
    static let W = Double(MixGeometry.outputWidth), H = Double(MixGeometry.outputHeight)

    /// The normalized PiP windows currently on screen (custom or default).
    static func pipRects(_ s: MixScene) -> [MixRect] {
        let t = s.tiles()
        guard s.layout == .pip, t.count > 1 else { return [] }
        return t.dropFirst().map { MixRect(x: $0.rect.x / W, y: $0.rect.y / H, w: $0.rect.w / W, h: $0.rect.h / H) }
    }

    static func gridShape(_ s: MixScene) -> (cols: Int, rows: Int) {
        let n = s.visibleSlots().count
        let cols = Int(Double(max(n, 1)).squareRoot().rounded(.up))
        return (cols, Int((Double(n) / Double(cols)).rounded(.up)))
    }

    static func splitXValue(_ s: MixScene) -> Double? {
        let p = s.currentParams
        switch s.layout {
        case .sideBySide: return s.visibleSlots().count >= 2 ? (p.splitX ?? 0.5) : nil
        case .sidebar: return s.visibleSlots().count >= 2 ? (p.splitX ?? 0.75) : nil
        case .grid: return gridShape(s).cols == 2 ? (p.splitX ?? 0.5) : nil
        default: return nil
        }
    }

    static func splitYValue(_ s: MixScene) -> Double? {
        let p = s.currentParams
        switch s.layout {
        case .stacked: return s.visibleSlots().count >= 2 ? (p.splitY ?? 0.5) : nil
        case .bigStrip: return s.visibleSlots().count >= 2 ? (p.splitY ?? 0.78) : nil
        case .grid: return gridShape(s).cols == 2 && gridShape(s).rows == 2 ? (p.splitY ?? 0.5) : nil
        default: return nil
        }
    }

    public static func diagonal(_ s: MixScene) -> (top: Double, bottom: Double) {
        let p = s.currentParams
        return (p.diagTop ?? MixGeometry.diagonalTop, p.diagBottom ?? MixGeometry.diagonalBottom)
    }

    /// What can be dragged right now (for drawing guides).
    public static func handles(_ s: MixScene) -> [MixHandle] {
        var out: [MixHandle] = []
        if let x = splitXValue(s) {
            // In big + strip-free layouts the divider runs the full height; a 3-camera grid's line stops at the row.
            let y2 = s.layout == .grid && s.visibleSlots().count == 3 ? (splitYValue(s) ?? 0.5) : 1.0
            out.append(.line(x1: x, y1: 0, x2: x, y2: y2))
        }
        if let y = splitYValue(s) { out.append(.line(x1: 0, y1: y, x2: 1, y2: y)) }
        if s.layout == .diagonal, s.visibleSlots().count >= 2 {
            let d = diagonal(s)
            out.append(.line(x1: d.top, y1: 0, x2: d.bottom, y2: 1))
        }
        for r in pipRects(s) { out.append(.box(r)) }
        return out
    }

    /// What a mouse-down at (x, y) grabs, if anything. PiP windows win over dividers.
    public static func hit(_ s: MixScene, x: Double, y: Double) -> MixDrag? {
        for (i, r) in pipRects(s).enumerated().reversed() {
            if abs(x - (r.x + r.w)) < tol * 1.5 && abs(y - (r.y + r.h)) < tol * 1.5 * (W / H) { return .pipResize(index: i) }
            if x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h { return .pipMove(index: i, dx: x - r.x, dy: y - r.y) }
        }
        if s.layout == .diagonal, s.visibleSlots().count >= 2 {
            let d = diagonal(s)
            let lineX = d.top + (d.bottom - d.top) * y
            guard abs(x - lineX) < tol * 2 else { return nil }
            if y < 0.25 { return .diagTop }
            if y > 0.75 { return .diagBottom }
            return .diagMove(grab: x, top: d.top, bottom: d.bottom)
        }
        let dx = splitXValue(s).map { abs(x - $0) } ?? .infinity
        let dy = splitYValue(s).map { abs(y - $0) * (H / W) } ?? .infinity
        if min(dx, dy) > tol { return nil }
        return dx <= dy ? .splitX : .splitY
    }

    /// Apply a drag to (x, y). Values are clamped so every camera stays visible.
    public static func drag(_ s: inout MixScene, _ d: MixDrag, x: Double, y: Double) {
        var p = s.currentParams
        let cx = min(max(x, 0), 1), cy = min(max(y, 0), 1)
        switch d {
        case .splitX: p.splitX = MixGeometry.clampSplit(cx)
        case .splitY: p.splitY = MixGeometry.clampSplit(cy)
        case .diagTop:
            p.diagTop = MixGeometry.clampSplit(cx)
            if p.diagBottom == nil { p.diagBottom = MixGeometry.diagonalBottom }
        case .diagBottom:
            p.diagBottom = MixGeometry.clampSplit(cx)
            if p.diagTop == nil { p.diagTop = MixGeometry.diagonalTop }
        case let .diagMove(grab, top, bottom):
            // Shift both ends together, keeping the angle, as far as the frame allows.
            let lo = 0.1 - min(top, bottom), hi = 0.9 - max(top, bottom)
            let shift = min(max(cx - grab, lo), hi)
            p.diagTop = top + shift
            p.diagBottom = bottom + shift
        case let .pipMove(i, dx, dy):
            var rects = pipRects(s)
            guard rects.indices.contains(i) else { return }
            rects[i].x = min(max(cx - dx, 0), 1 - rects[i].w)
            rects[i].y = min(max(cy - dy, 0), 1 - rects[i].h)
            p.pip = rects
        case let .pipResize(i):
            var rects = pipRects(s)
            guard rects.indices.contains(i) else { return }
            // Keep the 16:9 shape (normalized w == h); 10 %…80 % of the frame, inside the frame.
            var w = max(cx - rects[i].x, cy - rects[i].y)
            w = min(max(w, 0.1), 0.8, 1 - rects[i].x, 1 - rects[i].y)
            rects[i].w = w
            rects[i].h = w
            p.pip = rects
        }
        s.currentParams = p
    }

    /// "Flip diagonal": "/" ↔ "\\" (mirror the line, keep its position).
    public static func flipDiagonal(_ s: inout MixScene) {
        let d = diagonal(s)
        var p = s.currentParams
        p.diagTop = d.bottom
        p.diagBottom = d.top
        s.currentParams = p
    }

    /// Picking a corner puts the PiP windows back in that corner.
    public static func clearPip(_ s: inout MixScene) {
        var p = s.params[MixLayout.pip.rawValue] ?? MixParams()
        p.pip = nil
        s.params[MixLayout.pip.rawValue] = p.isEmpty ? nil : p
    }
}
