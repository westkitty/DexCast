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

public enum MixLayout: String, CaseIterable, Codable {
    case single
    case pip
    case sideBySide = "side-by-side"
    case grid = "2x2"

    /// How many source slots the layout shows at once.
    public var slots: Int {
        switch self {
        case .single: return 1
        case .pip, .sideBySide: return 2
        case .grid: return 4
        }
    }

    public var label: String {
        switch self {
        case .single: return "Single"
        case .pip: return "Picture-in-picture"
        case .sideBySide: return "Side by side"
        case .grid: return "2×2"
        }
    }
}

public enum MixTransition: String, CaseIterable, Codable {
    case cut, fade
    public static let fadeSeconds = 0.5
}

public enum MixGeometry {
    public static let outputWidth = 1920
    public static let outputHeight = 1080
    public static let fps = 30

    /// Where each visible slot goes. Index i = i-th visible slot (see MixScene.visible()).
    public static func rects(_ layout: MixLayout, width: Double = Double(outputWidth), height: Double = Double(outputHeight),
                             pipScale: Double = 0.3, margin: Double = 0.025) -> [MixRect] {
        switch layout {
        case .single:
            return [MixRect(x: 0, y: 0, w: width, h: height)]
        case .pip:
            let iw = (width * pipScale).rounded(), ih = (height * pipScale).rounded()
            let m = (width * margin).rounded()
            return [MixRect(x: 0, y: 0, w: width, h: height),
                    MixRect(x: width - iw - m, y: height - ih - m, w: iw, h: ih)]
        case .sideBySide:
            let half = (width / 2).rounded(.down)
            return [MixRect(x: 0, y: 0, w: half, h: height), MixRect(x: half, y: 0, w: width - half, h: height)]
        case .grid:
            let hw = (width / 2).rounded(.down), hh = (height / 2).rounded(.down)
            return [MixRect(x: 0, y: 0, w: hw, h: hh), MixRect(x: hw, y: 0, w: width - hw, h: hh),
                    MixRect(x: 0, y: hh, w: hw, h: height - hh), MixRect(x: hw, y: hh, w: width - hw, h: height - hh)]
        }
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

/// What the mixer shows: a layout, up to 4 source slots (A-D) and, for Single, which slot is live.
public struct MixScene: Equatable, Codable {
    public var layout: MixLayout = .single
    public var slots: [String?] = [nil, nil, nil, nil]
    /// Single layout: the slot on air (A=0 … D=3).
    public var program: Int = 0
    public var transition: MixTransition = .fade

    public init() {}

    /// Source ids on screen, in MixGeometry.rects order. Empty slots are kept (drawn black) so a
    /// layout never jumps around when a camera drops out.
    public func visible() -> [String?] {
        switch layout {
        case .single: return [slots[safe: program] ?? nil]
        case .pip, .sideBySide: return [slots[safe: 0] ?? nil, slots[safe: 1] ?? nil]
        case .grid: return (0..<4).map { slots[safe: $0] ?? nil }
        }
    }

    /// Whether going from this scene to `next` plays a fade. The NEW scene's switch setting decides
    /// (pick Cut, then the next change is a cut), and only when the picture actually changes.
    public func shouldFade(to next: MixScene) -> Bool {
        next.transition == .fade && (next.visible() != visible() || next.layout != layout)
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
