import Foundation

/// v8.5: drag-to-edit in the mixer preview. Pure geometry so it is unit-tested on Linux.
/// Points are fractions of the output frame (0…1, origin top-left).
/// Where on a PiP window it was grabbed: an edge, a corner (resize) — the inside moves it.
public enum PipHandle: Equatable {
    case topLeft, topRight, bottomLeft, bottomRight, left, right, top, bottom
}

public enum MixDrag: Equatable {
    case splitX
    case splitY
    case diagTop
    case diagBottom
    /// Move the whole diagonal sideways; `grab` is where the line was grabbed (its mid-height x).
    case diagMove(grab: Double, top: Double, bottom: Double)
    /// Move PiP window `index` (0 = first small window); dx/dy = grab offset inside the window.
    case pipMove(index: Int, dx: Double, dy: Double)
    case pipResize(index: Int, handle: PipHandle = .bottomRight)
}

/// v8.6: view points <-> the 1920x1080 output. The preview draws the picture aspect-fit (letterboxed) inside
/// the view, so every mouse position is mapped through the fitted rectangle, never the raw view size.
public struct MixViewMap: Equatable {
    public let viewW: Double, viewH: Double
    /// Q21: editor-only magnification. Changes what the editor shows and hits, never the scene or the output.
    public let zoom: EditorZoom
    public init(width: Double, height: Double, zoom: EditorZoom = EditorZoom()) {
        viewW = max(width, 1); viewH = max(height, 1); self.zoom = zoom
    }
    static let aspect = Double(MixGeometry.outputWidth) / Double(MixGeometry.outputHeight)

    /// Where the whole picture would sit with no editor zoom (the visible frame; bars outside it).
    public var frame: MixRect {
        let w = min(viewW, viewH * Self.aspect), h = w / Self.aspect
        return MixRect(x: (viewW - w) / 2, y: (viewH - h) / 2, w: w, h: h)
    }

    /// The whole picture's rectangle in view points. With editor zoom it is larger than the view and only the part
    /// inside `frame` is visible; every mapping below goes through it, so hits stay exact at any zoom.
    public var fitted: MixRect {
        let f = frame, z = zoom.level
        guard z > 1 else { return f }
        let c = zoom.clampedCenter
        let w = f.w * z, h = f.h * z
        return MixRect(x: f.x + f.w / 2 - c.x * w, y: f.y + f.h / 2 - c.y * h, w: w, h: h)
    }
    /// 0.9.2: Core Animation frames for the preview picture. clip is the visible frame in the preview layer's
    /// coordinates; picture is the whole picture inside the clip (clip-local, larger than it while magnified).
    /// flipped = the preview layer has a top-left origin (a flipped NSView); otherwise y grows upwards.
    public func layerFrames(flipped: Bool) -> (clip: MixRect, picture: MixRect) {
        let f = frame, p = fitted
        if flipped {
            return (f, MixRect(x: p.x - f.x, y: p.y - f.y, w: p.w, h: p.h))
        }
        return (MixRect(x: f.x, y: viewH - (f.y + f.h), w: f.w, h: f.h),
                MixRect(x: p.x - f.x, y: (f.y + f.h) - (p.y + p.h), w: p.w, h: p.h))
    }

    /// View point (top-left origin) -> fraction of the output frame. Outside the picture gives <0 or >1.
    public func normalized(x: Double, y: Double) -> (x: Double, y: Double) {
        let f = fitted
        return ((x - f.x) / f.w, (y - f.y) / f.h)
    }
    public func point(x nx: Double, y ny: Double) -> (x: Double, y: Double) {
        let f = fitted
        return (f.x + nx * f.w, f.y + ny * f.h)
    }
    /// 1920x1080 output pixels for a view point (rounded, not clamped).
    public func outputPixel(x: Double, y: Double) -> (x: Int, y: Int) {
        let n = normalized(x: x, y: y)
        return (Int((n.x * Double(MixGeometry.outputWidth)).rounded()), Int((n.y * Double(MixGeometry.outputHeight)).rounded()))
    }
    public func contains(x: Double, y: Double) -> Bool {
        let n = normalized(x: x, y: y)
        return n.x >= 0 && n.x <= 1 && n.y >= 0 && n.y <= 1
    }
    /// A grab distance given in view points, as fractions of the output frame (x, y).
    public func slop(points: Double) -> (x: Double, y: Double) {
        let f = fitted
        return (points / f.w, points / f.h)
    }
}

/// Q21: editor magnification (1 = fit). `center` is the output point (normalized) shown in the middle of the preview.
public struct EditorZoom: Equatable {
    public static let levels: [Double] = [1, 1.5, 2, 3, 4]
    public var level: Double
    public var center: (x: Double, y: Double)
    public init(level: Double = 1, center: (x: Double, y: Double) = (0.5, 0.5)) {
        self.level = min(max(level, 1), Self.levels.last!); self.center = center
    }
    public static func == (a: EditorZoom, b: EditorZoom) -> Bool { a.level == b.level && a.center == b.center }
    /// The center kept so the visible part never leaves the picture.
    public var clampedCenter: (x: Double, y: Double) {
        let half = 0.5 / level
        return (min(max(center.x, half), 1 - half), min(max(center.y, half), 1 - half))
    }
    /// The visible part of the output, normalized.
    public var visible: MixRect {
        let c = clampedCenter, s = 1 / level
        return MixRect(x: c.x - s / 2, y: c.y - s / 2, w: s, h: s)
    }
    public var isFit: Bool { level <= 1 }
    public func stepped(_ d: Int, around p: (x: Double, y: Double)? = nil) -> EditorZoom {
        let i = Self.levels.lastIndex { $0 <= level + 1e-9 } ?? 0
        let n = Self.levels[min(max(i + d, 0), Self.levels.count - 1)]
        var z = EditorZoom(level: n, center: p ?? clampedCenter)
        z.center = z.clampedCenter
        return z
    }
    /// Pan by a distance in view points (positive = content follows the pointer).
    public func panned(dx: Double, dy: Double, frame: MixRect) -> EditorZoom {
        var z = self
        let c = clampedCenter
        z.center = (c.x - dx / (frame.w * level), c.y - dy / (frame.h * level))
        z.center = z.clampedCenter
        return z
    }
}

/// v8.6: where the mixer window goes. Frames are AppKit rectangles (any consistent origin); `screens` are the
/// visible frames of the connected displays, `preferred` the one the user is on (index into `screens`).
public enum MixWindowFit {
    public static let minW = 560.0, minH = 440.0

    public static func frame(saved: MixRect?, screens: [MixRect], preferred: Int) -> MixRect {
        let fallback = MixRect(x: 0, y: 0, w: 1440, h: 900)
        guard !screens.isEmpty else { return saved ?? fallback }
        let pi = screens.indices.contains(preferred) ? preferred : 0
        func clamp(_ r: MixRect, to s: MixRect) -> MixRect {
            let w = min(max(r.w, min(minW, s.w)), s.w), h = min(max(r.h, min(minH, s.h)), s.h)
            return MixRect(x: min(max(r.x, s.x), s.x + s.w - w), y: min(max(r.y, s.y), s.y + s.h - h), w: w, h: h)
        }
        if let r = saved, r.w >= 100, r.h >= 100 {
            // Keep the saved frame on the screen it overlaps most; if that display is gone, use the preferred one.
            func overlap(_ s: MixRect) -> Double {
                max(0, min(r.x + r.w, s.x + s.w) - max(r.x, s.x)) * max(0, min(r.y + r.h, s.y + s.h) - max(r.y, s.y))
            }
            if let best = screens.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0.2 * r.w * r.h { return clamp(r, to: best) }
            return clamp(r, to: screens[pi])
        }
        // First open: most of the visible area (so the controls are reachable), centered.
        let s = screens[pi]
        let w = min(s.w * 0.92, 1400), h = min(s.h * 0.94, 1000)
        return clamp(MixRect(x: s.x + (s.w - w) / 2, y: s.y + (s.h - h) / 2, w: w, h: h), to: s)
    }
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
    public static func pipRects(_ s: MixScene) -> [MixRect] {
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

    /// What a mouse-down at (x, y) grabs, if anything. PiP windows win over dividers. `slopX/slopY` = the grab
    /// distance as fractions of the frame (the view converts ~8 points with MixViewMap.slop).
    public static func hit(_ s: MixScene, x: Double, y: Double, slopX: Double = 0.025, slopY: Double = 0.025 * 16 / 9) -> MixDrag? {
        for (i, r) in pipRects(s).enumerated().reversed() {
            let inX = x >= r.x - slopX && x <= r.x + r.w + slopX, inY = y >= r.y - slopY && y <= r.y + r.h + slopY
            guard inX && inY else { continue }
            let nl = abs(x - r.x) <= slopX, nr = abs(x - (r.x + r.w)) <= slopX
            let nt = abs(y - r.y) <= slopY, nb = abs(y - (r.y + r.h)) <= slopY
            if nb && nr { return .pipResize(index: i, handle: .bottomRight) }
            if nt && nl { return .pipResize(index: i, handle: .topLeft) }
            if nt && nr { return .pipResize(index: i, handle: .topRight) }
            if nb && nl { return .pipResize(index: i, handle: .bottomLeft) }
            if nr { return .pipResize(index: i, handle: .right) }
            if nl { return .pipResize(index: i, handle: .left) }
            if nb { return .pipResize(index: i, handle: .bottom) }
            if nt { return .pipResize(index: i, handle: .top) }
            return .pipMove(index: i, dx: x - r.x, dy: y - r.y)
        }
        if s.layout == .diagonal, s.visibleSlots().count >= 2 {
            let d = diagonal(s)
            let lineX = d.top + (d.bottom - d.top) * y
            guard abs(x - lineX) < slopX * 2 else { return nil }
            if y < 0.25 { return .diagTop }
            if y > 0.75 { return .diagBottom }
            return .diagMove(grab: x, top: d.top, bottom: d.bottom)
        }
        let dx = splitXValue(s).map { abs(x - $0) / slopX } ?? .infinity
        let dy = splitYValue(s).map { abs(y - $0) / slopY } ?? .infinity
        if min(dx, dy) > 1 { return nil }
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
        case let .pipResize(i, handle):
            var rects = pipRects(s)
            guard rects.indices.contains(i) else { return }
            let r = rects[i]
            // The opposite corner/edge stays put (it doesn't move while resizing). The shape stays 16:9
            // (normalized w == h), 10 %…80 % of the frame, inside the frame.
            var ax = r.x, ay = r.y, sx = 1.0, sy = 1.0
            var useX = true, useY = true
            switch handle {
            case .bottomRight: break
            case .topLeft: ax = r.x + r.w; ay = r.y + r.h; sx = -1; sy = -1
            case .topRight: ay = r.y + r.h; sy = -1
            case .bottomLeft: ax = r.x + r.w; sx = -1
            case .right: useY = false
            case .left: ax = r.x + r.w; sx = -1; useY = false
            case .bottom: useX = false
            case .top: ay = r.y + r.h; sy = -1; useX = false
            }
            var w = max(useX ? (cx - ax) * sx : 0, useY ? (cy - ay) * sy : 0)
            let roomX = sx > 0 ? 1 - ax : ax, roomY = sy > 0 ? 1 - ay : ay
            w = min(max(w, 0.1), 0.8, roomX, roomY)
            rects[i] = MixRect(x: sx > 0 ? ax : ax - w, y: sy > 0 ? ay : ay - w, w: w, h: w)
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
