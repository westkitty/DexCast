import Foundation

public enum SourceHealth: Equatable {
    case live, stale, reconnecting, offline

    /// Times use the same monotonic clock. A frame is eligible for a hold for at most 20 seconds.
    public static func at(_ now: TimeInterval, lastFrame: TimeInterval?) -> Self {
        guard let lastFrame else { return .offline }
        switch max(0, now - lastFrame) {
        case ..<1: return .live
        case ..<2: return .stale
        case ..<20: return .reconnecting
        default: return .offline
        }
    }
}

public struct ReconnectPolicy {
    private static let delays: [TimeInterval] = [1, 2, 4, 8, 10]
    private var attempt = 0

    public init() {}

    public mutating func nextDelay() -> TimeInterval {
        let delay = Self.delays[attempt]
        attempt = min(attempt + 1, Self.delays.count - 1)
        return delay
    }

    public mutating func reset() { attempt = 0 }
}
