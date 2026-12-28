import Foundation

/// Tells a still screen from a broken stream.
///
/// Android stops sending pictures about a second after a screen goes still, so silence alone is not a fault.
/// A sender with the "still-refresh" feature redraws when asked; if it stays silent after that, the video is broken.
public struct VideoGap {
    public static let feature = "still-refresh"
    public enum Action: Equatable { case none, ask, reconnect }
    public enum State: Equatable { case live, still, paused }

    static let askAfter: TimeInterval = 3
    static let giveUpAfter: TimeInterval = 8

    private var lastFrame: TimeInterval?
    private var firstAsk: TimeInterval?
    private var lastAsk: TimeInterval = -.infinity
    public private(set) var state = State.live

    public init() {}

    public mutating func frame(at now: TimeInterval) {
        lastFrame = now
        firstAsk = nil
    }

    /// Call about once a second while connected.
    public mutating func tick(at now: TimeInterval, canRefresh: Bool) -> Action {
        guard let lastFrame else { return .none }
        let gap = now - lastFrame
        if gap < 1 {
            // The redraw we just asked for (and its second of repeats) isn't movement; don't flicker to "live".
            if state != .still || now - lastAsk > 2.5 { state = .live }
            return .none
        }
        // Older senders can't redraw, so a gap there proves nothing.
        guard canRefresh else { state = .still; return .none }
        if let firstAsk {
            if now - firstAsk >= Self.giveUpAfter { return .reconnect }
            if now - firstAsk >= 2 { state = .paused }
            if now - lastAsk >= 2 { lastAsk = now; return .ask }
            return .none
        }
        state = .still
        guard gap >= Self.askAfter else { return .none }
        firstAsk = now; lastAsk = now
        return .ask
    }
}
