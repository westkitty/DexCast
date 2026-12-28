import XCTest
@testable import DexMirrorProtocol

final class LostNoticeTests: XCTestCase {
    func testSaysWhetherTheDeviceStoppedOrWentQuiet() {
        XCTAssertEqual(LostNotice.title, "Connection lost")
        XCTAssertTrue(LostNotice(device: "Phone", closedByDevice: true).detail.hasPrefix("Phone stopped sharing."))
        XCTAssertTrue(LostNotice(device: "Tablet", closedByDevice: false).detail.hasPrefix("Can't reach Tablet."))
    }
}
