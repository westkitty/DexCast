import Foundation

/// Wire format of one video datagram (protocol v1). All integers are big-endian.
///
/// ```
/// off size field
///   0   2  magic      0x444D ("DM")
///   2   1  version    1
///   3   1  flags      bit0 keyframe, bit1 parity packet, bit2 frame starts with parameter sets
///   4   1  stream     0 = built-in display, 1 = external display
///   5   1  fecGroup   data fragments per XOR parity packet (0 = no FEC)
///   6   2  fragSize   payload size of every data fragment except the last
///   8   2  index      data fragment index, or parity group index when bit1 is set
///  10   2  dataCount  number of data fragments in the frame
///  12   4  frameSeq   per-stream frame counter
///  16   4  frameLen   total Annex B bytes in the frame
///  20   8  captureUs  host clock (microseconds) when the frame was captured
///  28   4  encodeUs   capture -> encoder output, microseconds
///  32   ..  payload
/// ```
public struct PacketHeader: Equatable {
    public static let magic: UInt16 = 0x444D
    public static let version: UInt8 = 1
    public static let size = 32

    public struct Flags: OptionSet, Equatable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let keyframe = Flags(rawValue: 1 << 0)
        public static let parity = Flags(rawValue: 1 << 1)
        public static let parameterSets = Flags(rawValue: 1 << 2)
    }

    public var flags: Flags
    public var stream: UInt8
    public var fecGroup: UInt8
    public var fragSize: UInt16
    public var index: UInt16
    public var dataCount: UInt16
    public var frameSeq: UInt32
    public var frameLen: UInt32
    public var captureUs: UInt64
    public var encodeUs: UInt32

    public init(flags: Flags, stream: UInt8, fecGroup: UInt8, fragSize: UInt16, index: UInt16,
                dataCount: UInt16, frameSeq: UInt32, frameLen: UInt32, captureUs: UInt64, encodeUs: UInt32) {
        self.flags = flags
        self.stream = stream
        self.fecGroup = fecGroup
        self.fragSize = fragSize
        self.index = index
        self.dataCount = dataCount
        self.frameSeq = frameSeq
        self.frameLen = frameLen
        self.captureUs = captureUs
        self.encodeUs = encodeUs
    }

    public func encode(into data: inout Data) {
        data.appendBE(PacketHeader.magic)
        data.append(PacketHeader.version)
        data.append(flags.rawValue)
        data.append(stream)
        data.append(fecGroup)
        data.appendBE(fragSize)
        data.appendBE(index)
        data.appendBE(dataCount)
        data.appendBE(frameSeq)
        data.appendBE(frameLen)
        data.appendBE(captureUs)
        data.appendBE(encodeUs)
    }

    public enum DecodeError: Error, Equatable {
        case tooShort, badMagic, unsupportedVersion(UInt8)
    }

    /// Parses the header at the start of `packet`. The payload is `packet[size...]`.
    public static func decode(_ packet: Data) throws -> PacketHeader {
        guard packet.count >= size else { throw DecodeError.tooShort }
        var r = ByteReader(packet)
        guard r.u16() == magic else { throw DecodeError.badMagic }
        let v = r.u8()
        guard v == version else { throw DecodeError.unsupportedVersion(v) }
        return PacketHeader(flags: Flags(rawValue: r.u8()), stream: r.u8(), fecGroup: r.u8(),
                            fragSize: r.u16(), index: r.u16(), dataCount: r.u16(),
                            frameSeq: r.u32(), frameLen: r.u32(), captureUs: r.u64(), encodeUs: r.u32())
    }
}

/// Datagram a client sends to the host's UDP port (and first bytes on the TCP video
/// socket) so the host learns where to send video: "DMC1" + 8-byte session token.
public enum ClientHello {
    public static let prefix: [UInt8] = Array("DMC1".utf8)
    public static let size = 12

    public static func encode(token: UInt64) -> Data {
        var d = Data(prefix)
        d.appendBE(token)
        return d
    }

    public static func decode(_ d: Data) -> UInt64? {
        guard d.count == size, Array(d.prefix(4)) == prefix else { return nil }
        var r = ByteReader(d)
        _ = r.u32()
        return r.u64()
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var be = v.bigEndian
        Swift.withUnsafeBytes(of: &be) { append(contentsOf: $0) }
    }
}

struct ByteReader {
    private let bytes: [UInt8]
    private var pos = 0
    init(_ d: Data) { bytes = [UInt8](d) }
    mutating func u8() -> UInt8 { defer { pos += 1 }; return bytes[pos] }
    mutating func u16() -> UInt16 { UInt16(u8()) << 8 | UInt16(u8()) }
    mutating func u32() -> UInt32 { UInt32(u16()) << 16 | UInt32(u16()) }
    mutating func u64() -> UInt64 { UInt64(u32()) << 32 | UInt64(u32()) }
}
