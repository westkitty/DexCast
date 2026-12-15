import XCTest
@testable import DexMirrorProtocol

final class FramingTests: XCTestCase {
    private func settle(_ t: inout FramingTracker, _ s: (x: Double, y: Double, w: Double, h: Double)?, from: Double = 0, steps: Int = 120) -> Double {
        var now = from
        for _ in 0..<steps { now += 0.1; t.update(subject: s, now: now) }
        return now
    }

    func testFramesAPersonAndKeepsThePictureCoveringTheTile() {
        var t = FramingTracker(sensitivity: .responsive)
        _ = settle(&t, (x: 0.6, y: 0.2, w: 0.2, h: 0.3))
        XCTAssertEqual(t.status, .tracking)
        XCTAssertGreaterThan(t.zoom, 1.5)
        XCTAssertLessThan(t.panX, 0, "person on the right: the picture moves left")
        XCTAssertLessThanOrEqual(abs(t.panX), (t.zoom - 1) / 2 + 1e-9)
        XCTAssertLessThanOrEqual(abs(t.panY), (t.zoom - 1) / 2 + 1e-9)
    }

    func testDeadZoneIgnoresSmallMovements() {
        var t = FramingTracker(sensitivity: .calm)
        _ = settle(&t, (x: 0.4, y: 0.2, w: 0.2, h: 0.4))
        let before = (t.zoom, t.panX, t.panY)
        _ = settle(&t, (x: 0.41, y: 0.205, w: 0.2, h: 0.4), from: 20)
        // Only the residual easing toward the old goal remains (well under a pixel); no new target was taken.
        XCTAssertEqual(t.panX, before.1, accuracy: 1e-3, "a centimetre of movement doesn't move the camera")
        XCTAssertEqual(t.zoom, before.0, accuracy: 1e-3)
    }

    func testHoldsThenReturnsWhenThePersonIsLost() {
        var t = FramingTracker()
        let now = settle(&t, (x: 0.4, y: 0.2, w: 0.2, h: 0.3))
        let z = t.zoom
        t.update(subject: nil, now: now + 1)
        XCTAssertEqual(t.status, .holding)
        XCTAssertEqual(t.zoom, z, accuracy: 0.01, "held, not jumping")
        _ = settle(&t, nil, from: now + 3, steps: 200)
        XCTAssertEqual(t.zoom, 1, accuracy: 0.01)
        XCTAssertTrue([FramingTracker.Status.returning, .searching].contains(t.status))
    }

    func testResetIsImmediateAndAppliedAddsToTheUsersLook() {
        var t = FramingTracker()
        _ = settle(&t, (x: 0.4, y: 0.2, w: 0.2, h: 0.3))
        var look = TileLook(); look.zoom = 1.2; look.panX = 0.05
        let a = t.applied(to: look)
        XCTAssertEqual(a.zoom, 1.2 * t.zoom, accuracy: 1e-9)
        XCTAssertEqual(a.panX, 0.05 + t.panX, accuracy: 1e-9)
        t.reset()
        XCTAssertEqual(t.zoom, 1); XCTAssertEqual(t.panX, 0); XCTAssertEqual(t.status, .searching)
        XCTAssertEqual(t.applied(to: look), look)
    }

    func testSmoothingNeverOvershoots() {
        var t = FramingTracker(sensitivity: .responsive)
        var now = 0.0, last = 1.0
        for _ in 0..<60 {
            now += 0.1
            t.update(subject: (x: 0.4, y: 0.2, w: 0.2, h: 0.25), now: now)
            XCTAssertGreaterThanOrEqual(t.zoom, last - 1e-9); last = t.zoom
        }
        XCTAssertLessThanOrEqual(t.zoom, t.maxZoom)
    }
}
