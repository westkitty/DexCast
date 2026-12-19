import Foundation

/// A scene stores only the desired source. Decoding, saving and recalling do not arm capture.
public enum DexSceneAudioSource: Equatable, Hashable, Codable {
    case off
    case mac(inputUID: String)
    case remote(deviceID: String)

    private enum Key: String, CodingKey { case kind, id }
    private enum Kind: String, Codable { case off, mac, remote }

    public init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: Key.self),
              let kind = try? c.decode(Kind.self, forKey: .kind),
              let id = try? c.decode(String.self, forKey: .id), Self.usable(id) else {
            self = .off
            return
        }
        switch kind {
        case .off: self = .off
        case .mac: self = .mac(inputUID: id)
        case .remote: self = .remote(deviceID: id)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch normalized {
        case .off:
            try c.encode(Kind.off, forKey: .kind)
        case .mac(let id):
            try c.encode(Kind.mac, forKey: .kind)
            try c.encode(id, forKey: .id)
        case .remote(let id):
            try c.encode(Kind.remote, forKey: .kind)
            try c.encode(id, forKey: .id)
        }
    }

    public var normalized: Self {
        switch self {
        case .off: return .off
        case .mac(let id), .remote(let id): return Self.usable(id) ? self : .off
        }
    }

    private static func usable(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && !id.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0)
        }
    }
}

/// One authority for the live scene's sound selection. Keep mutation and route admission on one
/// serialized owner. Physical capture and packet callbacks must bind their ticket when the route
/// starts, not fetch the current ticket at delivery. Stop and flush the old path at every ticket
/// change before starting a new one. This value never touches AVFoundation or requests permission.
public struct DexSceneAudioController {
    public struct Ticket: Equatable {
        public let generation: UUID
        public let source: DexSceneAudioSource
        public let outputUID: String
        fileprivate let openedAt: Double
    }

    public enum OutputState: Equatable {
        case off
        case mutedByPrivacyOrRehearsal
        case unavailable
        case needsOutput
        case needsArm
        case waitingForAudio
        /// The selected local output accepted audio; not evidence of a conferencing app's microphone.
        case sendingLocally
    }

    private struct Arm: Equatable {
        let source: DexSceneAudioSource
        let outputUID: String
    }

    public private(set) var draft: DexSceneAudioSource
    public private(set) var program: DexSceneAudioSource
    public private(set) var draftRevision = UUID()
    public private(set) var ticket: Ticket?
    public var draftIsArmed: Bool { draftArm != nil }

    private var available: Set<DexSceneAudioSource> = []
    private var outputUID: String?
    private var inhibited = false
    private var draftArm: Arm?
    private var lastOutputAt: Double?

    public init(saved: DexSceneAudioSource? = nil) {
        let source = saved?.normalized ?? .off
        draft = source
        program = source
    }

    /// Rebind even if the new scene chooses the same source; the old approval belonged to a draft.
    public mutating func stage(_ saved: DexSceneAudioSource?) {
        draft = saved?.normalized ?? .off
        draftRevision = UUID()
        draftArm = nil
    }

    /// An explicit UI action can authorize this exact draft, but never starts a live capture.
    @discardableResult
    public mutating func armDraft(revision: UUID) -> Bool {
        guard revision == draftRevision else { return false }
        draftArm = eligible(draft)
        return draftArm != nil
    }

    /// Go Live switches video first/alongside this cut. Without a matching explicit arm, audio is muted.
    public mutating func takeDraft(revision: UUID, now: Double) -> Ticket? {
        guard revision == draftRevision else { return nil }
        let armed = draftArm
        stop()
        program = draft
        draftRevision = UUID()
        guard let armed, eligible(program) == armed else { return nil }
        return open(armed, now: now)
    }

    /// Explicitly enable the current live selection, e.g. after a device was restored.
    public mutating func armProgram(now: Double) -> Ticket? {
        guard let arm = eligible(program), now.isFinite, now >= 0 else { return nil }
        stop()
        return open(arm, now: now)
    }

    /// Availability means the paired/authorized endpoint is present, not that it has sent frames.
    /// Only report outputUID for the exact device the operator selected and the host can use.
    public mutating func updateAvailability(inputs: Set<DexSceneAudioSource>, outputUID: String?) {
        available = Set(inputs.filter { $0 != .off && $0 == $0.normalized })
        self.outputUID = outputUID.flatMap { $0.isEmpty ? nil : $0 }
        if let draftArm, eligible(draft) != draftArm { self.draftArm = nil }
        if let ticket, eligible(program) != Arm(source: ticket.source, outputUID: ticket.outputUID) {
            invalidateRoute()
        }
    }

    public mutating func setInhibited(privacy: Bool, rehearsal: Bool) {
        inhibited = privacy || rehearsal
        if inhibited { stop() } // Clearing Privacy never restarts audio without a new explicit arm.
    }

    public mutating func stop() {
        draftArm = nil
        invalidateRoute()
    }

    /// Call under the same route owner that can revoke the token, immediately before real playback.
    public func accepts(_ delivery: Ticket, from source: DexSceneAudioSource) -> Bool {
        !inhibited && ticket == delivery && delivery.source == source
    }

    /// Update only after a valid PCM packet was accepted by that exact selected local output.
    @discardableResult
    public mutating func acknowledgeOutput(_ delivery: Ticket, from source: DexSceneAudioSource, at time: Double) -> Bool {
        guard accepts(delivery, from: source), time.isFinite, time >= delivery.openedAt,
              time >= (lastOutputAt ?? delivery.openedAt) else { return false }
        lastOutputAt = time
        return true
    }

    public func outputState(now: Double) -> OutputState {
        if program == .off { return .off }
        if inhibited { return .mutedByPrivacyOrRehearsal }
        if !available.contains(program) { return .unavailable }
        if outputUID == nil { return .needsOutput }
        if ticket == nil { return .needsArm }
        if let at = lastOutputAt, now.isFinite, now >= at, now - at <= 0.8 { return .sendingLocally }
        return .waitingForAudio
    }

    private func eligible(_ source: DexSceneAudioSource) -> Arm? {
        guard !inhibited, source != .off, available.contains(source), let outputUID else { return nil }
        return Arm(source: source, outputUID: outputUID)
    }

    private mutating func invalidateRoute() {
        ticket = nil
        lastOutputAt = nil
    }

    private mutating func open(_ arm: Arm, now: Double) -> Ticket? {
        guard now.isFinite, now >= 0 else { return nil }
        let next = Ticket(generation: UUID(), source: arm.source, outputUID: arm.outputUID, openedAt: now)
        ticket = next
        return next
    }
}
