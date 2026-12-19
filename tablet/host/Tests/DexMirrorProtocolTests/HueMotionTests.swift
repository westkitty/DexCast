import XCTest
@testable import DexMirrorProtocol

final class HueMotionTests: XCTestCase {
    func testDefaultAndLegacyDoNotAnimate() throws {
        XCTAssertNil(TileLook().hueMotion)
        XCTAssertNil(try JSONDecoder().decode(TileLook.self, from: Data("{\"hue\":15}".utf8)).hueMotion)
    }

    func testSlowDriftAndLoopJoin() {
        let motion = HueMotion.slowDrift
        XCTAssertEqual(motion.offset(at: 0), 0)
        XCTAssertEqual(motion.offset(at: 4), 8)
        XCTAssertEqual(motion.offset(at: 12), -8)
        XCTAssertEqual(motion.offset(at: 16), 0)
        XCTAssertEqual(motion.offset(at: 20), 8)
    }

    func testRejectsBadEndpointsAndKeepsBaseColorWhenDecodingBadAutomation() throws {
        XCTAssertNil(HueMotion(duration: 16, repeating: true, curve: .smooth, keys: [.init(0, -8), .init(1, 8)]))
        let old = try JSONDecoder().decode(TileLook.self, from: Data("{\"hue\":4,\"hueMotion\":{\"duration\":1}}".utf8))
        XCTAssertNil(old.hueMotion)
        XCTAssertEqual(old.hue, 4)
    }

    func testRoundTripAndEndHold() throws {
        var look = TileLook()
        look.hueMotion = HueMotion(duration: 8, repeating: false, curve: .linear, keys: [.init(0, 0), .init(1, 10)])
        let restored = try JSONDecoder().decode(TileLook.self, from: JSONEncoder().encode(look))
        XCTAssertEqual(restored, look)
        XCTAssertEqual(restored.hueMotion?.offset(at: 4), 5)
        XCTAssertEqual(restored.hueMotion?.offset(at: 800), 10)
    }
}
