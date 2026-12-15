import XCTest
@testable import DexMirrorProtocol

final class SourceHealthTests: XCTestCase {
    func testHoldExpiryAndFirstNewFrame() {
        XCTAssertEqual(SourceHealth.at(9, lastFrame: nil), .offline)
        XCTAssertEqual(SourceHealth.at(10.9, lastFrame: 10), .live)
        XCTAssertEqual(SourceHealth.at(11, lastFrame: 10), .stale)
        XCTAssertEqual(SourceHealth.at(12, lastFrame: 10), .reconnecting)
        XCTAssertEqual(SourceHealth.at(29.9, lastFrame: 10), .reconnecting)
        XCTAssertEqual(SourceHealth.at(30, lastFrame: 10), .offline)
        XCTAssertEqual(SourceHealth.at(31, lastFrame: 31), .live)
    }

    func testBackoffCapsAndResets() {
        var policy = ReconnectPolicy()
        XCTAssertEqual((0..<7).map { _ in policy.nextDelay() }, [1, 2, 4, 8, 10, 10, 10])
        policy.reset()
        XCTAssertEqual(policy.nextDelay(), 1)
    }
}
