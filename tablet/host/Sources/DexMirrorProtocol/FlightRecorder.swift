import Foundation

/// C17: bounded local record of what happened (timestamps, transitions, errors, command outcomes). Never uploaded.
/// Values under sensitive keys are replaced before they are stored, so a report can't leak them later.
public final class FlightRecorder {
    public struct Entry: Equatable {
        public let time: Date
        public let event: String
        public let fields: [String: String]
    }

    /// Keys whose values are never kept (pairing codes, secrets, clipboard text, frame data).
    public static let sensitive: Set<String> = ["code", "pin", "pairingcode", "token", "secret", "password", "key",
                                                "clipboard", "text_clipboard", "frame", "image", "pixels", "cookie"]
    public let capacity: Int
    private var ring: [Entry] = []
    private var head = 0
    private let lock = NSLock()

    public init(capacity: Int = 500) { self.capacity = max(1, capacity) }

    public static func redact(_ obj: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in obj where k != "event" {
            let lk = k.lowercased()
            if sensitive.contains(lk) || sensitive.contains(where: { lk.hasSuffix($0) && $0.count >= 4 }) { out[k] = "‹redacted›"; continue }
            var s = "\(v)"
            if s.count > 200 { s = String(s.prefix(200)) + "…" }
            out[k] = s
        }
        return out
    }

    public func record(_ obj: [String: Any], now: Date = Date()) {
        let e = Entry(time: now, event: obj["event"] as? String ?? "?", fields: Self.redact(obj))
        lock.lock(); defer { lock.unlock() }
        if ring.count < capacity { ring.append(e) } else { ring[head] = e; head = (head + 1) % capacity }
    }

    /// Oldest first.
    public var entries: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return ring.count < capacity ? ring : Array(ring[head...] + ring[..<head])
    }

    public func text(since: Date? = nil) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return entries.filter { since == nil || $0.time >= since! }.map { e in
            f.string(from: e.time) + "  " + e.event + (e.fields.isEmpty ? "" : "  " + e.fields.keys.sorted().map { "\($0)=\(e.fields[$0]!)" }.joined(separator: " "))
        }.joined(separator: "\n")
    }
}

/// C17: plain-text diagnostic report. Sections are given by the app; this only formats and redacts.
public enum DiagnosticReport {
    public static func make(build: String, os: String, sections: [(String, [String: String])], recorder: FlightRecorder, now: Date = Date()) -> String {
        var lines = ["DexCast diagnostic report", "Created: \(ISO8601DateFormatter().string(from: now))", "Build: \(build)", "macOS: \(os)",
                     "This file stays on this Mac unless you share it. Pairing codes, clipboard text and camera frames are never included.", ""]
        for (title, kv) in sections {
            lines.append("== \(title) ==")
            let safe = FlightRecorder.redact(kv)
            for k in safe.keys.sorted() { lines.append("\(k): \(safe[k]!)") }
            lines.append("")
        }
        lines.append("== Recent events (oldest first, at most \(recorder.capacity)) ==")
        lines.append(recorder.text())
        return lines.joined(separator: "\n") + "\n"
    }
}
