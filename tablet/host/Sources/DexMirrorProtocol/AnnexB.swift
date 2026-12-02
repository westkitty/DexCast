import Foundation

/// Converts VideoToolbox output (AVCC/HVCC: each NAL prefixed by a big-endian
/// length) into an Annex B byte stream (each NAL prefixed by 00 00 00 01),
/// which Android's MediaCodec accepts directly.
public enum AnnexB {
    public static let startCode: [UInt8] = [0, 0, 0, 1]

    public enum ConversionError: Error, Equatable { case badLengthHeader(Int), truncated }

    /// - Parameters:
    ///   - avcc: sample data with length-prefixed NAL units.
    ///   - lengthSize: NAL length field size (VideoToolbox reports this; normally 4).
    ///   - parameterSets: VPS/SPS/PPS to put in front (for keyframes).
    public static func convert(avcc: Data, lengthSize: Int = 4, parameterSets: [Data] = []) throws -> Data {
        guard [1, 2, 4].contains(lengthSize) else { throw ConversionError.badLengthHeader(lengthSize) }
        let bytes = [UInt8](avcc)
        var out = Data(capacity: bytes.count + 16 * (parameterSets.count + 4))
        for ps in parameterSets {
            out.append(contentsOf: startCode)
            out.append(ps)
        }
        var pos = 0
        while pos < bytes.count {
            guard pos + lengthSize <= bytes.count else { throw ConversionError.truncated }
            var len = 0
            for i in 0..<lengthSize { len = len << 8 | Int(bytes[pos + i]) }
            pos += lengthSize
            guard len > 0, pos + len <= bytes.count else { throw ConversionError.truncated }
            out.append(contentsOf: startCode)
            out.append(contentsOf: bytes[pos..<(pos + len)])
            pos += len
        }
        return out
    }
}
