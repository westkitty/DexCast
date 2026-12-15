import Foundation

/// M03: follows one person inside a camera tile by adjusting that tile's zoom and pan (TileLook semantics:
/// pan is a fraction of the tile, picture moved; zoom 1 = the camera as is). The detector runs on the Mac
/// (Vision body rectangles: no identity, nothing leaves the machine); this model only decides where to frame.
public struct FramingTracker: Equatable {
    public enum Sensitivity: String, Codable, CaseIterable {
        case calm, normal, responsive
        /// (dead zone as a fraction of the frame, smoothing 0…1 where higher = slower)
        public var tuning: (deadZone: Double, smoothing: Double) {
            switch self {
            case .calm: return (0.12, 0.92)
            case .normal: return (0.07, 0.85)
            case .responsive: return (0.03, 0.7)
            }
        }
        public var label: String { rawValue.capitalized }
    }
    public enum Status: Equatable { case searching, tracking, holding, returning }

    public var sensitivity: Sensitivity
    /// How much of the tile's height the person should fill (head and shoulders ≈ 0.55).
    public var targetFraction = 0.55
    public var maxZoom = 2.5
    /// Seconds to keep the last framing after the person is lost, then ease back to the whole picture.
    public var hold = 2.5
    public private(set) var zoom = 1.0, panX = 0.0, panY = 0.0
    private var goal = (zoom: 1.0, panX: 0.0, panY: 0.0)
    private var lastSeen: Double?
    public private(set) var status: Status = .searching

    public init(sensitivity: Sensitivity = .normal) { self.sensitivity = sensitivity }
    public static func == (a: FramingTracker, b: FramingTracker) -> Bool {
        a.sensitivity == b.sensitivity && a.zoom == b.zoom && a.panX == b.panX && a.panY == b.panY && a.status == b.status
    }

    /// `subject`: the person's box in the camera picture, normalized with a top-left origin, or nil if none.
    /// Call ~10 times a second. Returns the framing to use now.
    @discardableResult
    public mutating func update(subject: (x: Double, y: Double, w: Double, h: Double)?, now: Double) -> (zoom: Double, panX: Double, panY: Double) {
        let t = sensitivity.tuning
        if let s = subject, s.w > 0.01, s.h > 0.01 {
            lastSeen = now
            status = .tracking
            let z = min(maxZoom, max(1, targetFraction / min(1, s.h)))
            let cx = s.x + s.w / 2
            let cy = s.y + s.h * 0.4               // keep a little headroom: frame slightly above the box centre
            let limit = (z - 1) / 2                 // the zoomed picture must still cover the tile
            let px = min(limit, max(-limit, (0.5 - cx) * z))
            let py = min(limit, max(-limit, (0.5 - cy) * z))
            // Dead zone: small movements of the person don't move the camera.
            let moved = abs(px - goal.panX) > t.deadZone * z || abs(py - goal.panY) > t.deadZone * z || abs(z - goal.zoom) > t.deadZone * 2
            if moved { goal = (z, px, py) }
        } else if let seen = lastSeen, now - seen <= hold {
            status = .holding                       // keep the last framing for a moment
        } else {
            status = zoom > 1.001 || abs(panX) > 0.001 || abs(panY) > 0.001 ? .returning : .searching
            goal = (1, 0, 0)
        }
        let k = 1 - t.smoothing
        zoom += (goal.zoom - zoom) * k
        panX += (goal.panX - panX) * k
        panY += (goal.panY - panY) * k
        return (zoom, panX, panY)
    }

    /// Stop now: back to the camera's own framing at once (no easing).
    public mutating func reset() {
        zoom = 1; panX = 0; panY = 0; goal = (1, 0, 0); lastSeen = nil; status = .searching
    }

    /// Combine with the user's own look: auto framing multiplies zoom and adds pan on top.
    public func applied(to look: TileLook) -> TileLook {
        var l = look
        l.zoom = min(TileLook.maxZoom, look.zoom * zoom)
        l.panX = look.panX + panX
        l.panY = look.panY + panY
        return l
    }

    public var label: String {
        switch status {
        case .searching: return "Auto framing · looking for a person"
        case .tracking: return "Auto framing · following"
        case .holding: return "Auto framing · person lost, holding"
        case .returning: return "Auto framing · returning to full view"
        }
    }
}
