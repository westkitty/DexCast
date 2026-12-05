import Foundation

// Protocol 1.5 B (DexCast v7): the phone as a touchpad and keyboard for the Mac.
// The phone connects to the normal control port (47100) with hello `proto: 5, remote: true`.
// It gets its own trust slot (remote-trust.json), no video session, and never replaces the tablet.

public enum Proto15B {
    /// Hello proto a remote sends. Mac hosts before v7 answer "Unsupported protocol 5", so an old Mac can
    /// never mistake the phone for the tablet (which would start capture and replace the tablet's pairing).
    public static let remoteHelloProto = 5
    public static let remoteFeature = "remote"

    public enum HelloKind: Equatable { case viewer, remote, unsupported }

    /// Which path a hello takes. Remotes must say proto 5; everyone else keeps protocol 1...4.
    public static func classify(_ h: ControlMessage.Hello) -> HelloKind {
        if h.remote == true { return h.proto == remoteHelloProto ? .remote : .unsupported }
        return (1...Proto14.helloProto).contains(h.proto) ? .viewer : .unsupported
    }

    /// Messages a remote may send. Anything else from a remote is ignored.
    public static func allowedFromRemote(_ m: ControlMessage) -> Bool {
        switch m {
        case .pad, .padClick, .wheel, .text, .key, .ping, .revoke: return true
        default: return false
        }
    }
}

public enum RemotePad {
    /// Largest single move, in points (a bad or hostile client can't fling the pointer around).
    public static let maxStep = 2000.0

    /// The pointer after moving by (dx, dy) points, kept inside `bounds` (the union of the Mac's displays).
    public static func move(x: Double, y: Double, dx: Double, dy: Double, bounds: InputMath.Rect) -> (x: Double, y: Double) {
        func step(_ v: Double) -> Double { v.isFinite ? min(maxStep, max(-maxStep, v)) : 0 }
        let nx = x + step(dx), ny = y + step(dy)
        let maxX = bounds.x + max(0, bounds.width - 1), maxY = bounds.y + max(0, bounds.height - 1)
        return (min(maxX, max(bounds.x, nx)), min(maxY, max(bounds.y, ny)))
    }

    /// Smallest rectangle holding all the rectangles (multi-display setups).
    public static func union(_ rects: [InputMath.Rect]) -> InputMath.Rect? {
        guard let f = rects.first else { return nil }
        var minX = f.x, minY = f.y, maxX = f.x + f.width, maxY = f.y + f.height
        for r in rects.dropFirst() {
            minX = min(minX, r.x); minY = min(minY, r.y)
            maxX = max(maxX, r.x + r.width); maxY = max(maxY, r.y + r.height)
        }
        return InputMath.Rect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    public static let maxText = 2000
    /// CGEvent keyboardSetUnicodeString takes at most 20 UTF-16 units per event.
    public static func textChunks(_ s: String, size: Int = 20) -> [[UInt16]] {
        let u = Array(String(s.prefix(maxText)).utf16)
        return stride(from: 0, to: u.count, by: size).map { Array(u[$0..<min($0 + size, u.count)]) }
    }
}

/// Key names from the phone's keyboard row -> macOS virtual key code + modifiers.
public enum MacKeys {
    public struct Press: Equatable {
        public let code: UInt16
        public let command: Bool
        public let shift: Bool
        public init(_ code: UInt16, command: Bool = false, shift: Bool = false) { self.code = code; self.command = command; self.shift = shift }
    }

    public static func press(for name: String) -> Press? {
        switch name {
        case "enter": return Press(36)
        case "backspace": return Press(51)
        case "delete": return Press(117)
        case "tab": return Press(48)
        case "escape", "back": return Press(53)
        case "space": return Press(49)
        case "left": return Press(123)
        case "right": return Press(124)
        case "down": return Press(125)
        case "up": return Press(126)
        case "shiftLeft": return Press(123, shift: true)
        case "shiftRight": return Press(124, shift: true)
        case "lineStart": return Press(123, command: true)
        case "lineEnd": return Press(124, command: true)
        case "selectAll": return Press(0, command: true)    // ⌘A
        case "copy": return Press(8, command: true)         // ⌘C
        case "cut": return Press(7, command: true)          // ⌘X
        case "paste": return Press(9, command: true)        // ⌘V
        case "undo": return Press(6, command: true)         // ⌘Z
        case "home", "spotlight": return Press(49, command: true)   // ⌘Space
        case "recents", "appSwitcher": return Press(48, command: true) // ⌘Tab
        default: return nil
        }
    }
}

/// The phone remote's token, kept apart from the tablet's host-trust.json.
public enum RemoteTrustFile {
    /// Override in tests. Default: ~/Library/Application Support/DexCast/remote-trust.json
    public static var url: URL = HostTrustFile.url.deletingLastPathComponent().appendingPathComponent("remote-trust.json", isDirectory: false)

    public static func load() -> HostTrustFile.Record? {
        guard let d = try? Data(contentsOf: url), let r = try? JSONDecoder().decode(HostTrustFile.Record.self, from: d),
              DeviceToken.isWellFormed(r.token) else { return nil }
        return r
    }

    public static func save(_ r: HostTrustFile.Record) {
        guard DeviceToken.isWellFormed(r.token) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(r) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    public static func forget() { try? FileManager.default.removeItem(at: url) }
}
