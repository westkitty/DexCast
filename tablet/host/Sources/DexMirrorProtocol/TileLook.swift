import Foundation

// v8.8: per-feed framing and look. Each mixer slot (A–I) can zoom/pan its picture (drag the picture, scroll or
// pinch to zoom), be colour-graded (brightness, contrast, saturation, gamma, hue, warmth, opacity) and
// transformed (fit / fill / stretch, rotate, flip, crop) like a basic OBS source. Foundation only: unit tested
// on Linux; the CoreImage drawing is in MixerEngine (macOS).

/// How the picture is fitted into its tile. `.scene` = whatever the slot's Auto / Fill / Fit framing says.
public enum LookFit: String, CaseIterable, Codable {
    case scene, fill, fit, stretch
    public init(from decoder: Decoder) throws {
        self = LookFit(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .scene
    }
}

/// Everything 0.8.8 adds for one feed. Defaults = exactly the 0.8.7 picture.
public struct TileLook: Codable, Equatable {
    /// 1 = normal. > 1 zooms in, < 1 pulls out (smaller picture, black around it).
    public var zoom: Double = 1
    /// Where the picture is moved, as a fraction of the tile's width / height (+x right, +y down).
    public var panX: Double = 0
    public var panY: Double = 0
    /// Colour: -1…1 (0 = unchanged).
    public var brightness: Double = 0
    /// 0…2 (1 = unchanged).
    public var contrast: Double = 1
    /// 0…2 (1 = unchanged, 0 = black and white).
    public var saturation: Double = 1
    /// 0.25…4 (1 = unchanged). Higher = lighter mid-tones.
    public var gamma: Double = 1
    /// Hue turn in degrees, -180…180.
    public var hue: Double = 0
    public var hueMotion: HueMotion?
    /// -1 (cooler / blue) … 1 (warmer / orange), 0 = unchanged.
    public var warmth: Double = 0
    /// 0 (invisible) … 1 (solid).
    public var opacity: Double = 1
    /// Hidden like OBS's eye icon: the tile stays black.
    public var hidden: Bool = false
    public var fit: LookFit = .scene
    /// Clockwise rotation: 0, 90, 180 or 270.
    public var rotation: Int = 0
    public var flipH: Bool = false
    public var flipV: Bool = false
    /// Crop: fraction of the source cut off each edge (of the rotated picture), 0…0.45.
    public var cropLeft: Double = 0
    public var cropRight: Double = 0
    public var cropTop: Double = 0
    public var cropBottom: Double = 0

    public init() {}

    public static let minZoom = 0.2, maxZoom = 8.0

    /// Nothing changed: the 0.8.7 picture.
    public var isDefault: Bool { self == TileLook() }
    public var hasColor: Bool {
        brightness != 0 || contrast != 1 || saturation != 1 || gamma != 1 || hue != 0 || hueMotion != nil || warmth != 0
    }
    public var hasCrop: Bool { cropLeft > 0 || cropRight > 0 || cropTop > 0 || cropBottom > 0 }
    /// Zoom / position / fit / rotation / flip / crop differ from normal.
    public var hasTransform: Bool {
        zoom != 1 || panX != 0 || panY != 0 || fit != .scene || rotation != 0 || flipH || flipV || hasCrop
    }

    public mutating func clampAll() {
        func c(_ v: Double, _ lo: Double, _ hi: Double, _ d: Double) -> Double { v.isFinite ? min(max(v, lo), hi) : d }
        zoom = c(zoom, Self.minZoom, Self.maxZoom, 1)
        panX = c(panX, -4, 4, 0); panY = c(panY, -4, 4, 0)
        brightness = c(brightness, -1, 1, 0)
        contrast = c(contrast, 0, 2, 1); saturation = c(saturation, 0, 2, 1)
        gamma = c(gamma, 0.25, 4, 1)
        hue = c(hue, -180, 180, 0); warmth = c(warmth, -1, 1, 0)
        opacity = c(opacity, 0, 1, 1)
        rotation = [0, 90, 180, 270].contains(rotation) ? rotation : 0
        cropLeft = c(cropLeft, 0, 0.45, 0); cropRight = c(cropRight, 0, 0.45, 0)
        cropTop = c(cropTop, 0, 0.45, 0); cropBottom = c(cropBottom, 0, 0.45, 0)
    }

    public mutating func resetTransform() {
        zoom = 1; panX = 0; panY = 0; fit = .scene; rotation = 0; flipH = false; flipV = false
        cropLeft = 0; cropRight = 0; cropTop = 0; cropBottom = 0
    }
    public mutating func resetZoomPan() { zoom = 1; panX = 0; panY = 0 }
    public mutating func resetColor() {
        brightness = 0; contrast = 1; saturation = 1; gamma = 1; hue = 0; warmth = 0; opacity = 1
    }

    // Lenient decoding: a missing or broken value falls back to its default, so an odd saved scene never
    // wipes the layout.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func d(_ k: CodingKeys, _ def: Double) -> Double { ((try? c.decodeIfPresent(Double.self, forKey: k)) ?? nil) ?? def }
        func b(_ k: CodingKeys) -> Bool { ((try? c.decodeIfPresent(Bool.self, forKey: k)) ?? nil) ?? false }
        zoom = d(.zoom, 1); panX = d(.panX, 0); panY = d(.panY, 0)
        brightness = d(.brightness, 0); contrast = d(.contrast, 1); saturation = d(.saturation, 1)
        gamma = d(.gamma, 1); hue = d(.hue, 0); warmth = d(.warmth, 0); opacity = d(.opacity, 1)
        hueMotion = (try? c.decodeIfPresent(HueMotion.self, forKey: .hueMotion)) ?? nil
        hidden = b(.hidden)
        fit = ((try? c.decodeIfPresent(LookFit.self, forKey: .fit)) ?? nil) ?? .scene
        rotation = ((try? c.decodeIfPresent(Int.self, forKey: .rotation)) ?? nil) ?? 0
        flipH = b(.flipH); flipV = b(.flipV)
        cropLeft = d(.cropLeft, 0); cropRight = d(.cropRight, 0); cropTop = d(.cropTop, 0); cropBottom = d(.cropBottom, 0)
        clampAll()
    }
}

/// Where a feed's picture lands inside its tile, in output pixels (top-left origin), before clipping to the tile.
public struct LookPlacement: Equatable {
    /// Size of the picture after crop and rotation (source pixels).
    public var contentW: Double, contentH: Double
    /// Scale from content pixels to output pixels.
    public var scaleX: Double, scaleY: Double
    /// Top-left corner of the drawn picture.
    public var x: Double, y: Double
    public var drawnW: Double { contentW * scaleX }
    public var drawnH: Double { contentH * scaleY }
}

public enum LookGeometry {
    /// Fill / fit / stretch for this slot: the look's own choice wins, else the slot framing (Auto = source default).
    public static func mode(_ look: TileLook, framing: MixFraming?, sourcePrefersFill: Bool) -> LookFit {
        if look.fit != .scene { return look.fit }
        switch framing ?? .auto {
        case .auto: return sourcePrefersFill ? .fill : .fit
        case .fill: return .fill
        case .fit: return .fit
        }
    }

    /// A camera fills its tile, except an upright (portrait) picture in a wide tile: filling would cut off most of it.
    public static func cameraFills(sourceW: Double, sourceH: Double, in r: MixRect) -> Bool {
        sourceW >= sourceH || r.h >= r.w
    }

    public static func contentSize(sourceW: Double, sourceH: Double, look: TileLook) -> (w: Double, h: Double) {
        let cw = sourceW * max(0.1, 1 - look.cropLeft - look.cropRight)
        let ch = sourceH * max(0.1, 1 - look.cropTop - look.cropBottom)
        return (look.rotation == 90 || look.rotation == 270) ? (ch, cw) : (cw, ch)
    }

    public static func placement(sourceW: Double, sourceH: Double, in r: MixRect, look: TileLook, mode: LookFit) -> LookPlacement {
        let c = contentSize(sourceW: sourceW, sourceH: sourceH, look: look)
        guard c.w > 0, c.h > 0 else { return LookPlacement(contentW: 1, contentH: 1, scaleX: 1, scaleY: 1, x: r.x, y: r.y) }
        var sx: Double, sy: Double
        switch mode {
        case .stretch: sx = r.w / c.w; sy = r.h / c.h
        case .fit, .scene: let s = min(r.w / c.w, r.h / c.h); sx = s; sy = s
        case .fill: let s = max(r.w / c.w, r.h / c.h); sx = s; sy = s
        }
        sx *= look.zoom; sy *= look.zoom
        let dw = c.w * sx, dh = c.h * sy
        return LookPlacement(contentW: c.w, contentH: c.h, scaleX: sx, scaleY: sy,
                             x: r.x + (r.w - dw) / 2 + look.panX * r.w,
                             y: r.y + (r.h - dh) / 2 + look.panY * r.h)
    }

    /// Keeps at least a quarter of the tile (per axis) covered by the picture, so a drag can't lose it.
    public static func clampPan(_ look: inout TileLook, sourceW: Double, sourceH: Double, in r: MixRect, mode: LookFit) {
        guard r.w > 0, r.h > 0 else { return }
        var l = look; l.panX = 0; l.panY = 0
        let p = placement(sourceW: sourceW, sourceH: sourceH, in: r, look: l, mode: mode)
        let keepX = 0.25 * min(r.w, p.drawnW), keepY = 0.25 * min(r.h, p.drawnH)
        // picture right edge >= tile left + keep  and  picture left edge <= tile right - keep
        let maxPanX = ((p.drawnW + r.w) / 2 - keepX) / r.w
        let maxPanY = ((p.drawnH + r.h) / 2 - keepY) / r.h
        look.panX = min(max(look.panX, -maxPanX), maxPanX)
        look.panY = min(max(look.panY, -maxPanY), maxPanY)
    }

    /// Drag the picture by (dx, dy) output pixels inside tile `r`.
    public static func pan(_ look: inout TileLook, dx: Double, dy: Double, sourceW: Double, sourceH: Double, in r: MixRect, mode: LookFit) {
        guard r.w > 0, r.h > 0 else { return }
        look.panX += dx / r.w
        look.panY += dy / r.h
        clampPan(&look, sourceW: sourceW, sourceH: sourceH, in: r, mode: mode)
    }

    /// Multiply the zoom by `factor`, keeping the picture point under (px, py) (output pixels) where it is.
    public static func zoom(_ look: inout TileLook, factor: Double, at px: Double, _ py: Double,
                            sourceW: Double, sourceH: Double, in r: MixRect, mode: LookFit) {
        guard factor.isFinite, factor > 0, r.w > 0, r.h > 0 else { return }
        let before = placement(sourceW: sourceW, sourceH: sourceH, in: r, look: look, mode: mode)
        let newZoom = min(max(look.zoom * factor, TileLook.minZoom), TileLook.maxZoom)
        let k = newZoom / look.zoom
        guard k != 1 else { return }
        // Drawn position of a content point q: x + q·scale. Keep px fixed: x' = px - (px - x)·k.
        let nx = px - (px - before.x) * k, ny = py - (py - before.y) * k
        look.zoom = newZoom
        let dw = before.drawnW * k, dh = before.drawnH * k
        look.panX = (nx - (r.x + (r.w - dw) / 2)) / r.w
        look.panY = (ny - (r.y + (r.h - dh) / 2)) / r.h
        clampPan(&look, sourceW: sourceW, sourceH: sourceH, in: r, mode: mode)
    }
}

public extension MixScene {
    /// The saved look of a slot (default when untouched).
    func look(_ slot: Int) -> TileLook { looks?[slot] ?? TileLook() }

    mutating func setLook(_ slot: Int, _ look: TileLook) {
        guard slots.indices.contains(slot) else { return }
        var l = look; l.clampAll()
        var all = looks ?? [:]
        all[slot] = l.isDefault ? nil : l
        looks = all.isEmpty ? nil : all
    }

    /// Every slot's look back to normal (layout and cameras untouched).
    mutating func resetAllLooks() { looks = nil }
}
