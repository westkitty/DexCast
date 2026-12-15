import Foundation

/// Using a phone's or tablet's microphone from the Webcam Mixer. One device at a time; its sound goes to an
/// output device the person picks (a loopback device such as BlackHole appears in call apps as a microphone).
/// It is silenced whenever Privacy or Rehearsal is on, and nothing plays until an output is chosen.
public struct MicRouting: Equatable {
    /// Source id ("android:…") whose microphone is in use, or nil.
    public var source: String?
    /// Output device UID chosen by the person, or nil (not sent anywhere yet).
    public var outputUID: String?
    public var outputName: String?
    public var privacy = false
    public var rehearsal = false
    public init(source: String? = nil, outputUID: String? = nil, outputName: String? = nil) {
        self.source = source; self.outputUID = outputUID; self.outputName = outputName
    }

    /// Seconds without a packet before the microphone counts as silent/stopped.
    public static let staleSeconds = 1.0

    public func shouldPlay(from id: String) -> Bool {
        source == id && outputUID != nil && !privacy && !rehearsal
    }

    /// Whether a name looks like a loopback device a call app can use as a microphone.
    public static func looksLikeLoopback(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["blackhole", "loopback", "soundflower", "virtual", "vb-cable"].contains { n.contains($0) }
    }

    /// One line for the mixer, honest about each missing piece.
    public func status(sourceName: String?, packetAge: Double?) -> String? {
        guard source != nil else { return nil }
        let who = sourceName ?? "the device"
        if privacy { return "Microphone from \(who): silenced by Privacy" }
        if rehearsal { return "Microphone from \(who): silenced during Rehearsal" }
        guard let out = outputName ?? outputUID else { return "Microphone from \(who): choose where to send it (tile menu ▸ Send Microphone To)" }
        guard let age = packetAge, age <= Self.staleSeconds else {
            return "Microphone from \(who) → \(out): no sound arriving. On \(who), turn on “Send microphone to the Mac”."
        }
        let hint = Self.looksLikeLoopback(out) ? " · in the call app pick “\(out)” as the microphone" : " · this is a speaker, not a call microphone"
        return "Microphone from \(who) → \(out)" + hint
    }
}
