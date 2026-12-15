import Foundation

// Confidence release, viewer batch (Q37–Q40). Pure models so Linux CI can test them; the AppKit viewer
// only wires events to these.

/// Q37: whether the viewer sends input to the remote device. Remembers what is held so leaving control
/// can release it (pointer up, nothing stuck down on the device).
public struct ViewerInputGate {
    public private(set) var controlling: Bool
    public private(set) var pointerDown: (x: Double, y: Double)?
    public init(controlling: Bool = true) { self.controlling = controlling }

    /// Returns the message to send, or nil when it must stay local.
    public mutating func filter(_ m: ControlMessage) -> ControlMessage? {
        guard controlling else { return nil }
        if case .pointer(let action, let x, let y) = m {
            switch action {
            case .down: pointerDown = (x, y)
            case .move: if pointerDown != nil { pointerDown = (x, y) }
            case .up, .cancel: pointerDown = nil
            }
        }
        return m
    }

    /// Switches mode. Leaving control returns the releases to send first (a pointer up where it was held).
    public mutating func setControlling(_ on: Bool) -> [ControlMessage] {
        defer { controlling = on }
        guard controlling, !on, let p = pointerDown else { return [] }
        pointerDown = nil
        return [.pointer(action: .up, x: p.x, y: p.y)]
    }

    public var label: String { controlling ? "Controlling" : "View only" }
}

/// Q39: direction-specific clipboard sharing.
public enum ClipboardPolicy: String, Codable, CaseIterable {
    case off, macToDevice, deviceToMac, both
    public var sends: Bool { self == .macToDevice || self == .both }
    public var receives: Bool { self == .deviceToMac || self == .both }
    public var label: String {
        switch self {
        case .off: return "Off"
        case .macToDevice: return "Mac → Device only"
        case .deviceToMac: return "Device → Mac only"
        case .both: return "Both Ways"
        }
    }
}

/// Per-device clipboard choices. A device with no saved choice starts Off; the one legacy global setting
/// (a deliberate toggle in an older version) is honoured only for devices the Mac had already used.
public struct ClipboardPolicies: Codable, Equatable {
    public var byDevice: [String: ClipboardPolicy] = [:]
    public var legacyDefault: ClipboardPolicy?
    public var knownDevices: Set<String> = []
    public init() {}

    public func policy(for device: String) -> ClipboardPolicy {
        if let p = byDevice[device] { return p }
        if knownDevices.contains(device), let l = legacyDefault { return l }
        return .off
    }
    public mutating func set(_ p: ClipboardPolicy, for device: String) { byDevice[device] = p }
}

/// Stops a clipboard echo loop: text that just arrived from the device is not sent back, and text just
/// sent is not re-applied when the device echoes it.
public struct ClipboardEcho {
    private var lastFromDevice: Int?
    private var lastToDevice: Int?
    public init() {}
    public mutating func shouldSend(_ text: String) -> Bool {
        let h = text.hashValue
        if h == lastFromDevice || h == lastToDevice { return false }
        lastToDevice = h; return true
    }
    public mutating func shouldApply(_ text: String) -> Bool {
        let h = text.hashValue
        if h == lastToDevice || h == lastFromDevice { return false }
        lastFromDevice = h; return true
    }
}

/// Q40: what the viewer shows about file transfers.
public struct TransferQueue {
    public enum Direction: String { case toDevice, fromDevice }
    public enum State: Equatable {
        case queued, sending, verifying, done, failed(String), canceled
        public var isFinished: Bool {
            switch self { case .done, .failed, .canceled: return true; default: return false }
        }
        public var label: String {
            switch self {
            case .queued: return "Waiting"
            case .sending: return "Sending"
            case .verifying: return "Checking on the device"
            case .done: return "Done"
            case .failed(let r): return "Failed: \(r)"
            case .canceled: return "Canceled"
            }
        }
    }
    public struct Item: Equatable {
        public let id: String
        public let name: String
        public let direction: Direction
        public let size: Int64
        public var done: Int64 = 0
        public var state: State = .queued
        public var source: URL?          // a local file to send again on Retry
        public var destination: URL?     // where a received file was saved
        public init(id: String, name: String, direction: Direction, size: Int64, done: Int64 = 0, state: State = .queued,
                    source: URL? = nil, destination: URL? = nil) {
            self.id = id; self.name = name; self.direction = direction; self.size = size; self.done = done
            self.state = state; self.source = source; self.destination = destination
        }
        public var progress: Double { size <= 0 ? (state == .done ? 1 : 0) : min(1, Double(done) / Double(size)) }
    }
    public private(set) var items: [Item] = []
    public let limit: Int
    public init(limit: Int = 50) { self.limit = limit }

    public mutating func add(_ i: Item) {
        items.append(i)
        // Keep the list bounded: drop the oldest finished entries first.
        while items.count > limit, let k = items.firstIndex(where: { $0.state.isFinished }) { items.remove(at: k) }
    }
    public mutating func update(_ id: String, _ f: (inout Item) -> Void) {
        guard let k = items.firstIndex(where: { $0.id == id }) else { return }
        f(&items[k])
    }
    public func item(_ id: String) -> Item? { items.first { $0.id == id } }
    /// Cancel is honoured only while the transfer can still stop.
    public mutating func cancel(_ id: String) -> Bool {
        guard let i = item(id), !i.state.isFinished else { return false }
        update(id) { $0.state = .canceled }
        return true
    }
    /// A safe retry sends the original file again as a new transfer; the device names duplicates itself.
    public func retrySource(_ id: String) -> URL? {
        guard let i = item(id), i.direction == .toDevice, let s = i.source else { return nil }
        switch i.state { case .failed, .canceled: return s; default: return nil }
    }
    public mutating func clearFinished() { items.removeAll { $0.state.isFinished } }
    public var active: Int { items.filter { !$0.state.isFinished }.count }
}

/// Q38: viewer window sizing.
public enum ViewerSizing {
    /// Content size that shows the video one device pixel per screen pixel, shrunk (keeping the aspect)
    /// when it does not fit the visible screen. `scale` is the screen's backing scale.
    public static func nativeSize(video: (w: Double, h: Double), scale: Double, visible: (w: Double, h: Double)) -> (w: Double, h: Double, exact: Bool) {
        guard video.w > 0, video.h > 0, scale > 0 else { return (visible.w, visible.h, false) }
        let w = video.w / scale, h = video.h / scale
        if w <= visible.w && h <= visible.h { return (w.rounded(), h.rounded(), true) }
        let k = min(visible.w / w, visible.h / h)
        return ((w * k).rounded(), (h * k).rounded(), false)
    }

    /// Fit: the largest aspect-correct size within 90 % of the visible screen.
    public static func fitSize(video: (w: Double, h: Double), visible: (w: Double, h: Double)) -> (w: Double, h: Double) {
        guard video.w > 0, video.h > 0 else { return visible }
        let k = min(visible.w * 0.9 / video.w, visible.h * 0.9 / video.h)
        return ((video.w * k).rounded(), (video.h * k).rounded())
    }
}
