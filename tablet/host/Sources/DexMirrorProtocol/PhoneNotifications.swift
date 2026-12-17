import Foundation

// Protocol 1.5 B on the Mac: the phone's notifications in the View window, and deliberate clipboard pushes.
// Same JSON as the Android peer link (notif-post / notif-remove from the phone, notif-reply / notif-dismiss back).
// Negotiated: the Mac's hello lists "notify" and the phone's welcome lists it back, so older apps never see these.
// Foundation-only so it is unit tested on Linux.

public enum PhoneNotify {
    /// Hello/welcome feature name (Android: ProtoB.NOTIFY).
    public static let feature = "notify"
    public static let maxKey = 256
    public static let maxApp = 80
    public static let maxTitle = 200
    public static let maxText = 1000
    public static let maxReply = 2000
    public static let maxIconB64 = 24_000
    public static let maxClipboard = 16_000
}

/// One notification from the phone, cleaned and capped exactly like Android's PhoneNotification.
public struct PhoneNotification: Equatable, Identifiable {
    public let key: String
    public let pkg: String
    public let app: String
    public let title: String
    public let text: String
    /// PNG, base64, at most PhoneNotify.maxIconB64 characters.
    public let icon: String?
    public let canReply: Bool
    public let whenMs: Int64
    public var id: String { key }
    /// What to show in bold: the title, or the app name when there is none.
    public var headline: String { title.isEmpty ? app : title }

    public static func isValidKey(_ k: String) -> Bool {
        !k.isEmpty && k.count <= PhoneNotify.maxKey && !k.unicodeScalars.contains(where: isControl)
    }

    static func isValidPackage(_ p: String) -> Bool {
        guard (1...200).contains(p.count) else { return false }
        return p.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39) || (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A) || s == "_" || s == "."
        }
    }

    static func isValidIcon(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= PhoneNotify.maxIconB64 else { return false }
        return s.unicodeScalars.allSatisfy { c in
            (c.value >= 0x30 && c.value <= 0x39) || (c.value >= 0x41 && c.value <= 0x5A) || (c.value >= 0x61 && c.value <= 0x7A) || c == "+" || c == "/" || c == "="
        }
    }

    static func isControl(_ s: Unicode.Scalar) -> Bool { s.value < 0x20 || (s.value >= 0x7F && s.value <= 0x9F) }

    /// Newlines and tabs become spaces, other control characters are dropped, then trimmed and capped.
    static func clean(_ s: String?, _ max: Int) -> String {
        var out = String.UnicodeScalarView()
        for c in (s ?? "").unicodeScalars {
            if c == "\n" || c == "\t" { out.append(" ") } else if !isControl(c) { out.append(c) }
        }
        return String(String(out).trimmingCharacters(in: .whitespaces).prefix(max))
    }

    /// Nil when the key or package is bad, or there is nothing to show.
    public static func of(key: String, pkg: String, app: String?, title: String?, text: String?, icon: String?,
                          canReply: Bool, whenMs: Int64) -> PhoneNotification? {
        guard isValidKey(key), isValidPackage(pkg) else { return nil }
        let t = clean(title, PhoneNotify.maxTitle), x = clean(text, PhoneNotify.maxText)
        guard !t.isEmpty || !x.isEmpty else { return nil }
        let a = clean(app, PhoneNotify.maxApp)
        return PhoneNotification(key: key, pkg: pkg, app: a.isEmpty ? pkg : a, title: t, text: x,
                                 icon: icon.flatMap { isValidIcon($0) ? $0 : nil }, canReply: canReply, whenMs: whenMs)
    }
}

/// What the phone can send the Mac viewer on top of the 1.x messages.
public enum PhoneEvent: Equatable {
    case post(PhoneNotification)
    case remove(key: String)
    /// A deliberate "Send clipboard" from the phone ("push": true): applied even with automatic sharing off.
    case clipboardPush(String)

    private struct Wire: Decodable {
        var type: String?
        var key: String?
        var pkg: String?
        var app: String?
        var title: String?
        var text: String?
        var icon: String?
        var canReply: Bool?
        var when: Double?
        var push: Bool?
    }

    private static let notifMarker = Data("notif-".utf8)
    private static let pushMarker = Data("\"push\"".utf8)

    /// One control-message body. Nil for everything else (those go to ControlMessage.parse as before).
    public static func parse(_ body: Data) -> PhoneEvent? {
        guard body.range(of: notifMarker) != nil || body.range(of: pushMarker) != nil else { return nil }
        guard let w = try? JSONDecoder().decode(Wire.self, from: body) else { return nil }
        switch w.type {
        case "notif-post":
            let when = w.when.flatMap { $0.isFinite && abs($0) < 9.0e15 ? Int64($0) : nil } ?? 0
            return PhoneNotification.of(key: w.key ?? "", pkg: w.pkg ?? "", app: w.app, title: w.title, text: w.text,
                                        icon: w.icon, canReply: w.canReply ?? false, whenMs: when).map { .post($0) }
        case "notif-remove":
            guard let k = w.key, PhoneNotification.isValidKey(k) else { return nil }
            return .remove(key: k)
        case "clipboard":
            guard w.push == true, let t = w.text, !t.isEmpty else { return nil }
            return .clipboardPush(String(t.prefix(PhoneNotify.maxClipboard)))
        default:
            return nil
        }
    }
}

/// The Mac's answers to the phone, ready to write to the control socket (4-byte big-endian length + JSON).
public enum PhoneAnswer {
    public static func reply(key: String, text: String) -> Data? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PhoneNotification.isValidKey(key), !t.isEmpty else { return nil }
        return framed(["type": "notif-reply", "key": key, "text": String(t.prefix(PhoneNotify.maxReply))])
    }

    public static func dismiss(key: String) -> Data? {
        guard PhoneNotification.isValidKey(key) else { return nil }
        return framed(["type": "notif-dismiss", "key": key])
    }

    static func framed(_ o: [String: String]) -> Data? {
        guard let body = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return nil }
        var d = Data()
        let n = UInt32(body.count)
        d.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
        d.append(body)
        return d
    }
}

/// The Mac's list of the phone's current notifications: newest first, one per key, at most max.
public struct PhoneInbox: Equatable {
    public private(set) var items: [PhoneNotification] = []
    public let max: Int
    public init(max: Int = 50) { self.max = Swift.max(1, max) }

    public var count: Int { items.count }
    public var isEmpty: Bool { items.isEmpty }
    public func item(_ key: String) -> PhoneNotification? { items.first { $0.key == key } }

    /// Applies one event from the phone. True when the list changed.
    @discardableResult
    public mutating func apply(_ e: PhoneEvent) -> Bool {
        switch e {
        case .post(let n):
            items.removeAll { $0.key == n.key }
            items.insert(n, at: 0)
            if items.count > max { items.removeLast(items.count - max) }
            return true
        case .remove(let k):
            return remove(k)
        case .clipboardPush:
            return false
        }
    }

    /// Dismissed on the Mac (or gone on the phone).
    @discardableResult
    public mutating func remove(_ key: String) -> Bool {
        let before = items.count
        items.removeAll { $0.key == key }
        return items.count != before
    }

    /// The phone disconnected: its notifications are no longer current.
    public mutating func clear() { items.removeAll() }
}
