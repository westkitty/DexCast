import Foundation

/// Splits one encoded frame into datagrams and adds XOR parity packets.
public struct Fragmenter {
    /// 1200-byte payloads keep a 32-byte header + UDP/IP well under a 1500 MTU,
    /// including VPN/Wi-Fi overheads.
    public static let defaultFragSize = 1200

    public let fragSize: Int
    /// Data fragments per parity packet; 0 disables FEC (used on the USB/TCP path).
    public let fecGroup: Int

    public init(fragSize: Int = Fragmenter.defaultFragSize, fecGroup: Int = 8) {
        precondition(fragSize > 0 && fragSize <= Int(UInt16.max))
        precondition(fecGroup >= 0 && fecGroup <= Int(UInt8.max))
        self.fragSize = fragSize
        self.fecGroup = fecGroup
    }

    public struct FrameInfo {
        public var stream: UInt8
        public var frameSeq: UInt32
        public var keyframe: Bool
        public var hasParameterSets: Bool
        public var captureUs: UInt64
        public var encodeUs: UInt32
        public init(stream: UInt8, frameSeq: UInt32, keyframe: Bool, hasParameterSets: Bool,
                    captureUs: UInt64, encodeUs: UInt32) {
            self.stream = stream
            self.frameSeq = frameSeq
            self.keyframe = keyframe
            self.hasParameterSets = hasParameterSets
            self.captureUs = captureUs
            self.encodeUs = encodeUs
        }
    }

    /// Returns the datagrams for `frame`, data fragments first, each group's
    /// parity packet right after the group so a receiver can repair early.
    public func packets(for frame: Data, info: FrameInfo) -> [Data] {
        let bytes = [UInt8](frame)
        let dataCount = max(1, (bytes.count + fragSize - 1) / fragSize)
        precondition(dataCount <= Int(UInt16.max), "frame too large")
        var flags: PacketHeader.Flags = []
        if info.keyframe { flags.insert(.keyframe) }
        if info.hasParameterSets { flags.insert(.parameterSets) }

        func header(_ f: PacketHeader.Flags, index: Int) -> PacketHeader {
            PacketHeader(flags: f, stream: info.stream, fecGroup: UInt8(fecGroup), fragSize: UInt16(fragSize),
                         index: UInt16(index), dataCount: UInt16(dataCount), frameSeq: info.frameSeq,
                         frameLen: UInt32(bytes.count), captureUs: info.captureUs, encodeUs: info.encodeUs)
        }

        var out: [Data] = []
        out.reserveCapacity(dataCount + (fecGroup > 0 ? dataCount / fecGroup + 1 : 0))
        var parity = [UInt8](repeating: 0, count: fragSize)
        for i in 0..<dataCount {
            let start = i * fragSize
            let end = min(start + fragSize, bytes.count)
            var pkt = Data(capacity: PacketHeader.size + (end - start))
            header(flags, index: i).encode(into: &pkt)
            if start < end { pkt.append(contentsOf: bytes[start..<end]) }
            out.append(pkt)
            if fecGroup > 0 {
                if start < end { XOR.accumulate(&parity, bytes[start..<end]) }
                let lastInGroup = (i % fecGroup == fecGroup - 1) || i == dataCount - 1
                if lastInGroup {
                    var p = Data(capacity: PacketHeader.size + fragSize)
                    header(flags.union(.parity), index: i / fecGroup).encode(into: &p)
                    p.append(contentsOf: parity)
                    out.append(p)
                    parity = [UInt8](repeating: 0, count: fragSize)
                }
            }
        }
        return out
    }
}

enum XOR {
    static func accumulate(_ acc: inout [UInt8], _ src: ArraySlice<UInt8>) {
        var j = 0
        for b in src { acc[j] ^= b; j += 1 }
    }
    static func accumulate(_ acc: inout [UInt8], _ src: [UInt8]) {
        for j in 0..<min(acc.count, src.count) { acc[j] ^= src[j] }
    }
}
