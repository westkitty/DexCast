import XCTest
@testable import DexMirrorProtocol

final class VideoGapTests: XCTestCase {
    func testMovingPictureIsLeftAlone() {
        var g = VideoGap()
        for t in 0..<30 { g.frame(at: Double(t)); XCTAssertEqual(g.tick(at: Double(t) + 0.1, canRefresh: true), .none) }
        XCTAssertEqual(g.state, .live)
    }

    func testStillScreenThatAnswersNeverReconnects() {
        var g = VideoGap()
        g.frame(at: 0)
        var asks = 0
        for t in 1...600 {
            switch g.tick(at: Double(t), canRefresh: true) {
            case .ask: asks += 1; g.frame(at: Double(t) + 0.2)
            case .reconnect: XCTFail("a still screen is not a fault")
            case .none: break
            }
            XCTAssertNotEqual(g.state, .paused)
        }
        XCTAssertGreaterThan(asks, 0)
    }

    func testStatusDoesNotFlickerWhileStillButFollowsRealMovement() {
        var g = VideoGap()
        g.frame(at: 0)
        for t in 1...3 { _ = g.tick(at: Double(t), canRefresh: true) }
        for i in 0...10 { g.frame(at: 3.2 + Double(i) / 10) }
        _ = g.tick(at: 4, canRefresh: true); XCTAssertEqual(g.state, .still)
        _ = g.tick(at: 5, canRefresh: true); XCTAssertEqual(g.state, .still)
        for i in 0...20 { g.frame(at: 5 + Double(i) / 10) }
        _ = g.tick(at: 7, canRefresh: true); XCTAssertEqual(g.state, .live)
    }

    func testFrozenVideoReconnectsWithinTwelveSeconds() {
        var g = VideoGap()
        g.frame(at: 0)
        var at: Int?
        for t in 1...20 where at == nil { if g.tick(at: Double(t), canRefresh: true) == .reconnect { at = t } }
        XCTAssertEqual(g.state, .paused)
        XCTAssertLessThanOrEqual(try XCTUnwrap(at), 12)
    }

    func testOlderSenderIsNeverCalledBroken() {
        var g = VideoGap()
        g.frame(at: 0)
        for t in 1...120 { XCTAssertEqual(g.tick(at: Double(t), canRefresh: false), .none) }
        XCTAssertEqual(g.state, .still)
    }

    func testNothingHappensBeforeTheFirstPicture() {
        var g = VideoGap()
        XCTAssertEqual(g.tick(at: 100, canRefresh: true), .none)
    }
}
