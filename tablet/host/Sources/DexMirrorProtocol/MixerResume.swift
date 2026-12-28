import Foundation

/// When the Webcam Mixer reconnects a phone/tablet whose session stopped for good. A device streams to one
/// viewer at a time, so a View window that takes it ends the mixer's session, which never retries by itself.
public enum MixerResume {
    public static let freshSeconds = 3.0
    /// Longer than the short gap when a device re-announces itself after a Wi-Fi change.
    public static let newShareGap = 3.0

    /// The person picked the device for a tile: reconnect unless its picture is already arriving.
    public static func onPick(gaveUp: Bool, frameAge: Double?) -> Bool {
        gaveUp || (frameAge.map { $0 > freshSeconds } ?? true)
    }

    /// The device appeared on the network. Resume only for a new share, never take a device back from a
    /// viewer that is still watching it, and never retry a pairing the device refused.
    public static func onAppear(gaveUp: Bool, refused: Bool, goneFor: Double?) -> Bool {
        guard gaveUp, !refused, let goneFor else { return false }
        return goneFor >= newShareGap
    }
}
