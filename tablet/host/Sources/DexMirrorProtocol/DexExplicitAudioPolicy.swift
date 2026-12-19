import Foundation

/// Pure checks shared by the AUHAL device binding edge and its unit tests.
public enum DexExplicitAudioPolicy {
    /// The caller supplies an actual device readback, never the requested value as a substitute.
    public static func matches(expected: UInt32, uid: String, readback: UInt32?, discoveredUID: String?, isAlive: Bool) -> Bool {
        expected != 0 && !uid.isEmpty && isAlive && readback == expected && discoveredUID == uid
    }

    public static func format(of packet: AudioPacket) -> (rate: Int, channels: Int)? {
        let rate = Int(packet.sampleRate), channels = Int(packet.channels)
        guard packet.format == AudioPacket.formatPCM16, (1...8).contains(channels), rate >= 8000,
              !packet.payload.isEmpty, packet.payload.count <= 65536,
              packet.payload.count.isMultiple(of: channels * 2) else { return nil }
        // A single packet must fit inside the full 120 ms queue.
        guard packet.payload.count <= (rate * 120 / 1000) * channels * 2 else { return nil }
        return (rate, channels)
    }
}
