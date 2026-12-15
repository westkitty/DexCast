import XCTest
@testable import DexMirrorProtocol

final class FeedLockTests: XCTestCase {
    private func tmp() -> String { NSTemporaryDirectory() + "dexcast-feedlock-\(UUID().uuidString)/vcam.lock" }

    func testOnlyOneFeederAtATime() {
        let p = tmp()
        let a = FeedLock(path: p), b = FeedLock(path: p)
        XCTAssertNil(FeedLock.currentOwner(path: p))
        XCTAssertTrue(a.acquire(owner: "View window: SM-G996U camera"))
        XCTAssertFalse(b.acquire(owner: "Webcam Mixer"))
        XCTAssertEqual(FeedLock.currentOwner(path: p), "View window: SM-G996U camera")
        a.release()
        XCTAssertNil(FeedLock.currentOwner(path: p))
        XCTAssertTrue(b.acquire(owner: "Webcam Mixer"))
        XCTAssertEqual(FeedLock.currentOwner(path: p), "Webcam Mixer")
        XCTAssertTrue(b.acquire(owner: "Webcam Mixer"))   // idempotent
        b.release()
    }

    func testLockGoesAwayWithItsOwner() {
        let p = tmp()
        do { let a = FeedLock(path: p); XCTAssertTrue(a.acquire(owner: "x")) }   // deinit = process exit
        XCTAssertTrue(FeedLock(path: p).acquire(owner: "y"))
    }
}
