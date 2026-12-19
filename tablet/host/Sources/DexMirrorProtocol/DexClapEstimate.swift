import Foundation

/// Local-only analysis of PCM16 (little endian, interleaved). No samples are retained.
public struct DexMicLevel: Equatable {
    public let peak: Double
    public let rms: Double
    public let clips: Bool
    public var peakDBFS: Double { 20 * log10(max(0.0001, peak)) }
    public var rmsDBFS: Double { 20 * log10(max(0.0001, rms)) }

    public static func read(_ data: Data, channels: Int) -> Self? {
        guard (1...8).contains(channels), !data.isEmpty, data.count <= 65536,
              data.count.isMultiple(of: 2 * channels) else { return nil }
        return data.withUnsafeBytes { raw -> Self in
            var peak = 0.0, sum = 0.0
            var clips = false
            let samples = raw.count / 2
            for i in 0..<samples {
                let code = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
                let value = Double(code) / 32768.0
                let magnitude = abs(value)
                peak = max(peak, magnitude)
                sum += value * value
                clips = clips || code == Int16.min || code == Int16.max
            }
            return Self(peak: peak, rms: (sum / Double(samples)).squareRoot(), clips: clips)
        }
    }
}

/// Signal timestamps are measured in one Mac monotonic clock. This is only an arrival estimate.
public struct DexClapEstimate {
    public static let duration: Double = 5
    public enum Result: Equatable {
        case estimate(audioAfterVideoMs: Int)
        case unclear
    }
    private struct Hit { let time: Double; let strength: Double }
    public let startedAt: Double
    private var audio: [Hit] = []
    private var frames: [Hit] = []

    public init(startedAt: Double) { self.startedAt = startedAt }

    public mutating func addAudio(at time: Double, peak: Double, rms: Double) {
        guard contains(time), peak >= 0.25, rms >= 0.032, audio.count < 800 else { return }
        audio.append(Hit(time: time, strength: peak * rms))
    }

    public mutating func addVideo(at time: Double, motion: Double) {
        guard contains(time), motion >= 0.035, motion <= 1, frames.count < 300 else { return }
        frames.append(Hit(time: time, strength: motion))
    }

    private func contains(_ time: Double) -> Bool {
        time.isFinite && time - startedAt >= 0.35 && time - startedAt < Self.duration
    }

    private static func singlePeak(_ hits: [Hit], isolation: Double) -> Hit? {
        guard let strongest = hits.max(by: { $0.strength < $1.strength }),
              !hits.contains(where: { abs($0.time - strongest.time) > isolation &&
                  $0.strength >= 0.72 * strongest.strength }) else { return nil }
        return strongest
    }

    public func result(now: Double) -> Result? {
        guard now.isFinite, now - startedAt >= Self.duration else { return nil }
        guard let a = Self.singlePeak(audio, isolation: 0.11),
              let v = Self.singlePeak(frames, isolation: 0.18),
              abs(a.time - v.time) <= 0.75 else { return .unclear }
        let ms = Int(((a.time - v.time) * 100).rounded()) * 10
        return .estimate(audioAfterVideoMs: ms)
    }
}
