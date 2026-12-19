import Foundation
import XCTest
@testable import DexMirrorProtocol

final class DexExplicitAudioPolicyTests: XCTestCase {
    private func packet(format: UInt8 = AudioPacket.formatPCM16, channels: UInt8 = 2,
                        rate: UInt16 = 48000, bytes: Int = 960) -> AudioPacket {
        AudioPacket(format: format, channels: channels, sampleRate: rate, seq: 42, captureUs: 1,
                    payload: Data(repeating: 0, count: bytes))
    }

    func testReadbackMustMatchExactDeviceAndUIDAndBeAlive() {
        XCTAssertTrue(DexExplicitAudioPolicy.matches(expected: 17, uid: "loopback", readback: 17, discoveredUID: "loopback", isAlive: true))
        XCTAssertFalse(DexExplicitAudioPolicy.matches(expected: 17, uid: "loopback", readback: nil, discoveredUID: nil, isAlive: false))
        XCTAssertFalse(DexExplicitAudioPolicy.matches(expected: 17, uid: "loopback", readback: 4, discoveredUID: "speaker", isAlive: true))
        XCTAssertFalse(DexExplicitAudioPolicy.matches(expected: 17, uid: "loopback", readback: 17, discoveredUID: "reused-id", isAlive: true))
        XCTAssertFalse(DexExplicitAudioPolicy.matches(expected: 17, uid: "loopback", readback: 17, discoveredUID: "loopback", isAlive: false))
        XCTAssertFalse(DexExplicitAudioPolicy.matches(expected: 0, uid: "loopback", readback: 0, discoveredUID: "loopback", isAlive: true))
    }

    func testAcceptsOnlyBoundedAlignedPCM16() throws {
        let config = try XCTUnwrap(DexExplicitAudioPolicy.format(of: packet()))
        XCTAssertEqual(config.rate, 48000)
        XCTAssertEqual(config.channels, 2)
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(format: 2)))
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(channels: 0)))
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(rate: 7999)))
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(bytes: 0)))
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(bytes: 961)))
        XCTAssertNil(DexExplicitAudioPolicy.format(of: packet(bytes: 23044)))
        XCTAssertNotNil(DexExplicitAudioPolicy.format(of: packet(bytes: 23040)))
    }
}
