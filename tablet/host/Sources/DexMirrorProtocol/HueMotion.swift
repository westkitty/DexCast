import Foundation

/// Bounded per-feed color automation. UI chrome is not part of this contract.
public struct HueMotion: Codable, Equatable {
    public enum Curve: String, Codable { case linear, smooth }
    public struct Key: Codable, Equatable {
        public let fraction: Double, degrees: Double
        public init(_ fraction: Double, _ degrees: Double) { self.fraction = fraction; self.degrees = degrees }
    }
    public let duration: Double
    public let repeating: Bool
    public let curve: Curve
    public let keys: [Key]
    public init?(duration: Double, repeating: Bool, curve: Curve, keys: [Key]) {
        guard duration.isFinite, (2...120).contains(duration), (2...16).contains(keys.count),
              keys.first?.fraction == 0, keys.last?.fraction == 1,
              keys.allSatisfy({ $0.fraction.isFinite && $0.degrees.isFinite && (-30...30).contains($0.degrees) }),
              zip(keys, keys.dropFirst()).allSatisfy({ $0.0.fraction < $0.1.fraction }),
              !repeating || keys.first?.degrees == keys.last?.degrees else { return nil }
        self.duration = duration; self.repeating = repeating; self.curve = curve; self.keys = keys
    }
    public static let slowDrift = HueMotion(duration: 16, repeating: true, curve: .smooth,
                                             keys: [.init(0, 0), .init(0.25, 8), .init(0.75, -8), .init(1, 0)])!
    private enum CodingKeys: String, CodingKey { case duration, repeating, curve, keys }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let value = HueMotion(duration: try c.decode(Double.self, forKey: .duration),
                                    repeating: try c.decode(Bool.self, forKey: .repeating),
                                    curve: try c.decode(Curve.self, forKey: .curve),
                                    keys: try c.decode([Key].self, forKey: .keys)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid hue keyframes"))
        }
        self = value
    }
    public func offset(at elapsed: Double) -> Double {
        guard elapsed.isFinite else { return 0 }
        let seconds = max(0, elapsed)
        let t = repeating ? seconds.truncatingRemainder(dividingBy: duration) / duration : min(1, seconds / duration)
        for (a, b) in zip(keys, keys.dropFirst()) where t <= b.fraction {
            let phase = (t - a.fraction) / (b.fraction - a.fraction)
            let eased = curve == .linear ? phase : phase * phase * (3 - 2 * phase)
            return a.degrees + (b.degrees - a.degrees) * eased
        }
        return keys.last?.degrees ?? 0
    }
}
