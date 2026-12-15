import Foundation

// Confidence release, recording batch (Q43, Q44, M09). The session manifest is a JSON sidecar next to the
// media; media is never re-encoded or rewritten to add markers.

public struct RecordingMarker: Codable, Equatable {
    public var number: Int
    public var name: String?
    /// Seconds from the first recorded frame (the recording's own timeline).
    public var seconds: Double
    public var label: String { name.map { "\(number). \($0)" } ?? "Marker \(number)" }
}

public struct RecordingManifest: Codable, Equatable {
    public struct File: Codable, Equatable {
        public var name: String        // relative to the manifest's folder
        public var role: String        // "program", "camera", "screen", "tablet"
        public var label: String
        public init(name: String, role: String, label: String) { self.name = name; self.role = role; self.label = label }
    }
    public static let currentSchema = 1
    public static let sessionFileName = "session.dexcast.json"
    public var schema = RecordingManifest.currentSchema
    public var session: String
    public var source: String
    public var files: [File]
    public var startedAt: Date
    public var endedAt: Date?
    public var finalized = false
    public var duration: Double?
    public var markers: [RecordingMarker] = []
    public var audio: Bool
    public var note: String?

    public init(session: String, source: String, files: [File], startedAt: Date, audio: Bool) {
        self.session = session; self.source = source; self.files = files; self.startedAt = startedAt; self.audio = audio
    }

    /// Adds a marker at `seconds` on the recording timeline. Names are trimmed; empty means numbered only.
    @discardableResult
    public mutating func addMarker(at seconds: Double, name: String? = nil) -> RecordingMarker {
        let n = (markers.map(\.number).max() ?? 0) + 1
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80).description
        let m = RecordingMarker(number: n, name: (clean?.isEmpty ?? true) ? nil : clean, seconds: max(0, seconds))
        markers.append(m)
        markers.sort { $0.seconds < $1.seconds || ($0.seconds == $1.seconds && $0.number < $1.number) }
        return m
    }

    public mutating func finish(at date: Date, duration: Double?) {
        endedAt = date; self.duration = duration; finalized = true
    }

    /// Sidecar for a single movie: "Clip.mov" -> "Clip.dexcast.json".
    public static func sidecarName(for movie: String) -> String {
        let base = (movie as NSString).deletingPathExtension
        return base + ".dexcast.json"
    }

    public static func decode(_ data: Data) -> RecordingManifest? {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        guard let m = try? d.decode(RecordingManifest.self, from: data), m.schema <= currentSchema else { return nil }
        return m
    }
    public func encoded() -> Data? {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? e.encode(self)
    }

    /// Markers as plain text for the clipboard or an editor: "00:01:23.4  2. Intro".
    public func markerText() -> String {
        markers.map { "\(Self.timecode($0.seconds))  \($0.label)" }.joined(separator: "\n")
    }
    public static func timecode(_ s: Double) -> String {
        let t = max(0, s), h = Int(t) / 3600, m = Int(t) / 60 % 60, sec = t.truncatingRemainder(dividingBy: 60)
        return String(format: "%02d:%02d:%04.1f", h, m, sec)
    }
}

/// M09 / Q44: disk checks before and during recording.
public enum DiskAdmission {
    public static let minimumToStart: Int64 = 2 * 1_000_000_000
    public static let stopBelow: Int64 = 500 * 1_000_000
    /// nil when recording may start; otherwise the reason it may not.
    public static func check(freeBytes: Int64?, minimum: Int64 = minimumToStart) -> String? {
        guard let f = freeBytes else { return "Couldn't read how much space is free on the disk" }
        guard f >= minimum else {
            return "Only \(ByteCountFormatter.string(fromByteCount: f, countStyle: .file)) free; recording needs at least \(ByteCountFormatter.string(fromByteCount: minimum, countStyle: .file))"
        }
        return nil
    }
    public static func shouldStop(freeBytes: Int64?) -> Bool { (freeBytes ?? .max) < stopBelow }
}

/// Q44: one row of the recording browser.
public struct RecordingEntry: Equatable {
    public enum Status: Equatable {
        case complete, recording, incomplete, missingFiles([String]), noDetails
        public var label: String {
            switch self {
            case .complete: return "Complete"
            case .recording: return "Recording now"
            case .incomplete: return "Incomplete — DexCast stopped before finishing; the file may not play"
            case .missingFiles(let f): return "Missing \(f.count == 1 ? f[0] : "\(f.count) files")"
            case .noDetails: return "No session details (older recording)"
            }
        }
    }
    public var title: String
    public var location: String          // the movie, or the session folder
    public var manifest: RecordingManifest?
    public var bytes: Int64
    public var modified: Date
    public var status: Status

    public init(title: String, location: String, manifest: RecordingManifest?, bytes: Int64, modified: Date, present: Set<String>, active: Bool) {
        self.title = title; self.location = location; self.manifest = manifest; self.bytes = bytes; self.modified = modified
        if active { status = .recording }
        else if let m = manifest {
            let missing = m.files.map(\.name).filter { !present.contains($0) }
            status = !missing.isEmpty ? .missingFiles(missing) : m.finalized ? .complete : .incomplete
        } else { status = .noDetails }
    }

    public var duration: Double? { manifest?.duration }

    /// Case-insensitive search over the title, source, file labels and marker names.
    public func matches(_ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return true }
        var hay = [title, manifest?.source ?? "", manifest?.session ?? ""]
        hay += manifest?.files.map(\.label) ?? []
        hay += manifest?.markers.compactMap(\.name) ?? []
        return q.split(separator: " ").allSatisfy { w in hay.contains { $0.lowercased().contains(w) } }
    }

    /// Newest first.
    public static func sorted(_ e: [RecordingEntry]) -> [RecordingEntry] { e.sorted { $0.modified > $1.modified } }
}
