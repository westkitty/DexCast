import Foundation

// Protocol 1.4 (DexCast v5): Mac input from the tablet (finger, S Pen, gestures), wake-and-connect,
// Mirror/Extend switching from the tablet, window casting, auto-tuned quality.
// Pure Foundation so it is tested on Linux. Mirrored in android/.../V5.kt.

public enum Proto14 {
    public static let helloProto = 4
    /// Everything v4 offered plus the v5 additions. A peer only sends 1.4 messages when the other side lists them.
    public static let features = Proto13.features + ["input", "pen", "gestures", "wake", "extend", "window", "autotune", "record"]
    /// Features the Mac host offers (the tablet sender doesn't take Mac input or Extend).
    public static func has(_ f: String, in list: [String]?) -> Bool { list?.contains(f) ?? false }
}

/// One S Pen sample. Coordinates are 0...1 of the shown stream, origin top-left.
public struct PenSample: Equatable {
    public var phase: String       // enter | hover | down | move | up | leave
    public var x: Double
    public var y: Double
    public var stream: UInt8
    public var pressure: Double     // 0...1
    public var tiltX: Double        // -1...1 (left/right)
    public var tiltY: Double        // -1...1 (towards/away)
    public var rotation: Double     // degrees, 0...360
    public var barrel: Bool         // side button held
    public init(phase: String, x: Double, y: Double, stream: UInt8 = 0, pressure: Double = 0, tiltX: Double = 0, tiltY: Double = 0,
                rotation: Double = 0, barrel: Bool = false) {
        self.phase = phase; self.x = x; self.y = y; self.stream = stream; self.pressure = pressure
        self.tiltX = tiltX; self.tiltY = tiltY; self.rotation = rotation; self.barrel = barrel
    }
}

// MARK: Input mapping

public enum InputMath {
    public struct Rect: Equatable {
        public var x, y, width, height: Double
        public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
    }

    /// 0...1 of the shown stream -> a global point (Quartz coordinates: points, origin top-left of the main display).
    public static func globalPoint(x: Double, y: Double, in bounds: Rect) -> (x: Double, y: Double) {
        let cx = min(1, max(0, x.isFinite ? x : 0.5)), cy = min(1, max(0, y.isFinite ? y : 0.5))
        // Keep one point inside the far edge so the cursor never lands on the next display.
        let px = bounds.x + min(bounds.width - 1, cx * bounds.width)
        let py = bounds.y + min(bounds.height - 1, cy * bounds.height)
        return (px, py)
    }

    /// Screen-fraction scroll from the tablet -> pixel wheel deltas for a continuous (trackpad-like) scroll.
    /// Natural scrolling: fingers move up (dy < 0) -> content moves up, same as a Mac trackpad.
    public static func wheelPixels(dx: Double, dy: Double, bounds: Rect) -> (dx: Int32, dy: Int32) {
        func clamp(_ v: Double) -> Int32 { Int32(max(-4000, min(4000, v.rounded()))) }
        return (clamp(dx * bounds.width), clamp(dy * bounds.height))
    }

    public static func clamp01(_ v: Double) -> Double { v.isFinite ? min(1, max(0, v)) : 0 }
    public static func clampTilt(_ v: Double) -> Double { v.isFinite ? min(1, max(-1, v)) : 0 }
}

/// Turns a pinch's cumulative scale into ⌘+ / ⌘- key presses. macOS has no public API to post a
/// trackpad magnify gesture, so DexCast zooms the way the keyboard does (works in browsers, Preview,
/// Maps, most editors). One step per 25 % change; `end` resets.
public struct ZoomStepper {
    public let stepRatio: Double
    private var anchor = 1.0
    public init(stepRatio: Double = 1.25) { self.stepRatio = stepRatio }
    /// Returns +n (zoom in n steps) or -n.
    public mutating func update(scale: Double) -> Int {
        guard scale.isFinite, scale > 0 else { return 0 }
        var steps = 0
        while scale / anchor >= stepRatio { anchor *= stepRatio; steps += 1; if steps > 10 { break } }
        while anchor / scale >= stepRatio { anchor /= stepRatio; steps -= 1; if steps < -10 { break } }
        return steps
    }
    public mutating func reset() { anchor = 1.0 }
}

/// What a three-finger swipe does on the Mac. Dock gestures (Mission Control, Spaces) can't be posted
/// as trackpad gestures from outside Apple, so DexCast sends their default keyboard shortcuts.
public enum SwipeAction: String, Equatable {
    case missionControl, appExpose, spaceLeft, spaceRight

    /// Like a trackpad: swipe up = Mission Control, down = App Exposé, swipe left = the Space on the right.
    public static func forDirection(_ dir: String) -> SwipeAction? {
        switch dir {
        case "up": return .missionControl
        case "down": return .appExpose
        case "left": return .spaceRight
        case "right": return .spaceLeft
        default: return nil
        }
    }

    /// macOS virtual key code + Control modifier (the System Settings defaults: ⌃↑ ⌃↓ ⌃← ⌃→).
    public var keyCode: UInt16 {
        switch self {
        case .missionControl: return 126
        case .appExpose: return 125
        case .spaceLeft: return 123
        case .spaceRight: return 124
        }
    }
}

/// Double/triple-click detection for finger taps (macOS apps read clickState from the event).
public struct ClickCounter {
    public let interval: Double
    public let slop: Double
    private var lastTime = -1.0
    private var lastX = 0.0, lastY = 0.0
    private var count = 0
    public init(interval: Double = 0.45, slop: Double = 12) { self.interval = interval; self.slop = slop }
    /// `x`/`y` in points; returns 1, 2 or 3.
    public mutating func down(x: Double, y: Double, now: Double) -> Int {
        let near = abs(x - lastX) <= slop && abs(y - lastY) <= slop
        if lastTime >= 0, now - lastTime <= interval, near { count = min(3, count + 1) } else { count = 1 }
        lastTime = now; lastX = x; lastY = y
        return count
    }
}

// MARK: Auto-tune

/// Picks a quality level from the viewer's once-a-second `stats`. Steps down fast when frames are lost or
/// delay climbs, steps up slowly after a clean stretch. Idle screens send few frames, so fps is not a signal.
public struct AutoTuner: Equatable {
    public struct Level: Equatable {
        public let bitrate: Int
        public let fps: Int
        public let scale: Double
        public init(bitrate: Int, fps: Int, scale: Double) { self.bitrate = bitrate; self.fps = fps; self.scale = scale }
    }

    /// Mac host ladder (Mac -> tablet).
    public static let macLadder: [Level] = [
        .init(bitrate: 40_000_000, fps: 60, scale: 1), .init(bitrate: 30_000_000, fps: 60, scale: 1),
        .init(bitrate: 20_000_000, fps: 60, scale: 1), .init(bitrate: 14_000_000, fps: 60, scale: 1),
        .init(bitrate: 10_000_000, fps: 60, scale: 1), .init(bitrate: 7_000_000, fps: 30, scale: 1),
        .init(bitrate: 4_000_000, fps: 30, scale: 1),
    ]

    public let ladder: [Level]
    public private(set) var index: Int
    private var bad = 0
    private var good = 0
    private var cooldown = 0
    public init(ladder: [Level] = AutoTuner.macLadder, start: Int = 2) {
        self.ladder = ladder
        self.index = max(0, min(ladder.count - 1, start))
    }
    public var level: Level { ladder[index] }

    /// Feed one stats sample. Returns the new level when it changed.
    public mutating func update(lossPct: Double, latencyMs: Double?) -> Level? {
        let lat = latencyMs ?? 0
        let before = index
        if cooldown > 0 { cooldown -= 1 }
        let severe = lossPct > 8 || lat > 120
        let isBad = lossPct > 2 || lat > 60
        let isGood = lossPct < 0.5 && lat < 35
        if severe {
            bad = 0; good = 0
            if cooldown == 0 { index = min(ladder.count - 1, index + 2); cooldown = 2 }
        } else if isBad {
            good = 0; bad += 1
            if bad >= 2 && cooldown == 0 { index = min(ladder.count - 1, index + 1); bad = 0; cooldown = 2 }
        } else if isGood {
            bad = 0; good += 1
            if good >= 6 && index > 0 { index -= 1; good = 0; cooldown = 1 }
        } else {
            bad = max(0, bad - 1); good = 0
        }
        return index != before ? ladder[index] : nil
    }
}

// MARK: Wake-on-LAN

public enum WakeOnLan {
    /// "aa:bb:cc:dd:ee:ff" or "aa-bb-..." -> 6 bytes.
    public static func parseMAC(_ s: String) -> [UInt8]? {
        let parts = s.split(whereSeparator: { $0 == ":" || $0 == "-" })
        guard parts.count == 6 else { return nil }
        var out: [UInt8] = []
        for p in parts { guard p.count == 2, let b = UInt8(p, radix: 16) else { return nil }; out.append(b) }
        if out.allSatisfy({ $0 == 0 }) { return nil }
        return out
    }
    public static func formatMAC(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined(separator: ":") }
    /// 6 x 0xFF then the MAC 16 times (102 bytes).
    public static func magicPacket(_ mac: [UInt8]) -> Data {
        var d = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { d.append(contentsOf: mac) }
        return d
    }
}

// MARK: Host trust (Mac host remembers the tablet after the first pairing code)

public enum HostTrustFile {
    /// Override in tests. Default: ~/Library/Application Support/DexCast/host-trust.json
    public static var url: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dexcast")
        return base.appendingPathComponent("DexCast/host-trust.json", isDirectory: false)
    }()

    public struct Record: Codable, Equatable {
        public var token: String
        public var name: String?
        public var previousTokens: [String]?
        public init(token: String, name: String? = nil, previousTokens: [String]? = nil) {
            self.token = token
            self.name = name
            self.previousTokens = previousTokens
        }
    }

    public static func load() -> Record? {
        guard let d = try? Data(contentsOf: url), let r = try? JSONDecoder().decode(Record.self, from: d),
              DeviceToken.isWellFormed(r.token) else { return nil }
        return r
    }

    public static func save(_ r: Record) {
        guard DeviceToken.isWellFormed(r.token) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(r) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public static func forget() { try? FileManager.default.removeItem(at: url) }
}

// MARK: Host stdin commands (DexCast app -> dexcast-tablet-host)

/// One line on the host's stdin. The DexCast app uses these for live changes without restarting the host.
public enum HostCommand: Equatable {
    case castWindow(UInt32)       // "window 1234"
    case castDisplay              // "window 0" or "display"
    case extend(Bool)             // "extend on|off"
    case record(Bool)             // "record on|off"
    case forgetTablet             // "forget"
    case approveShare(UUID)       // "share approve <local-request-id>"
    case stopShare                // "share stop"
    case marker(String?)          // "marker" or "marker Some name" (Q43, while recording)

    public static func parse(_ line: String) -> HostCommand? {
        let p = line.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        guard let head = p.first else { return nil }
        let arg = p.count > 1 ? p[1] : ""
        func onOff(_ s: String) -> Bool? { ["on", "1", "true", "start"].contains(s) ? true : (["off", "0", "false", "stop"].contains(s) ? false : nil) }
        switch head {
        case "window":
            guard let id = UInt32(arg) else { return nil }
            return id == 0 ? .castDisplay : .castWindow(id)
        case "display": return .castDisplay
        case "extend": return onOff(arg).map { .extend($0) }
        case "record": return onOff(arg).map { .record($0) }
        case "forget": return .forgetTablet
        case "share":
            if p.count == 2 && arg == "stop" { return .stopShare }
            guard p.count == 3, arg == "approve", let id = UUID(uuidString: p[2]) else { return nil }
            return .approveShare(id)
        case "marker":
            let name = p.dropFirst().joined(separator: " ")
            return .marker(name.isEmpty ? nil : name)
        default: return nil
        }
    }

    public var line: String {
        switch self {
        case .castWindow(let id): return "window \(id)"
        case .castDisplay: return "display"
        case .extend(let on): return "extend \(on ? "on" : "off")"
        case .record(let on): return "record \(on ? "on" : "off")"
        case .forgetTablet: return "forget"
        case .approveShare(let id): return "share approve \(id.uuidString)"
        case .stopShare: return "share stop"
        case .marker(let n): return n.map { "marker \($0)" } ?? "marker"
        }
    }
}

/// One authenticated socket may be waiting for a local, single-use capture grant.
public struct LocalShareApproval {
    public static let timeout: Double = 120
    private var request: (id: UUID, expires: Double)?
    public init() {}

    public mutating func issue(_ id: UUID, now: Double) -> Bool {
        guard request == nil, now.isFinite else { return false }
        request = (id, now + Self.timeout)
        return true
    }

    public func expired(now: Double) -> Bool {
        guard let request else { return false }
        return !now.isFinite || now >= request.expires
    }

    public mutating func permit(_ id: UUID, now: Double) -> Bool {
        guard let request, request.id == id, !expired(now: now) else { return false }
        self.request = nil
        return true
    }

    public mutating func revoke() { request = nil }
}

/// File names for recordings: "DexCast Mac 2026-12-03 19.51.07.mov".
public enum RecordingName {
    public static func make(source: String, date: Date, ext: String, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "DexCast \(source) \(f.string(from: date)).\(ext)"
    }
}
