import XCTest
@testable import DexMirrorProtocol

final class DeviceHealthTests: XCTestCase {
    func testRoundTripAndSanitize() throws {
        let h = DeviceHealth(battery: 80, charging: true, temperatureC: 31.5, thermal: "none", wifiRssi: -55, linkMbps: 866)
        let m = ControlMessage.deviceHealth(h)
        XCTAssertEqual(try ControlMessage.parse(m.json()), m)
        let bad = try ControlMessage.parse(Data(#"{"type":"deviceHealth","deviceHealth":{"battery":250,"temperatureC":400,"thermal":"lava","wifiRssi":5}}"#.utf8))
        XCTAssertEqual(bad, .deviceHealth(DeviceHealth()), "impossible values are dropped, not shown")
    }

    func testUnknownAndStaleAreExplicit() {
        XCTAssertEqual(DeviceHealth().line(age: 1), "Battery battery unknown · temperature unknown (thermal unknown) · Wi-Fi unknown")
        XCTAssertTrue(DeviceHealth(battery: 50).line(age: 45).contains("stale"))
        XCTAssertTrue(DeviceHealth(battery: 50, charging: false).line(age: 2).hasPrefix("Battery 50%"))
    }

    func testWarnings() {
        XCTAssertNotNil(DeviceHealth(thermal: "severe").warning)
        XCTAssertNotNil(DeviceHealth(battery: 10, charging: false).warning)
        XCTAssertNil(DeviceHealth(battery: 10, charging: true).warning)
        XCTAssertNotNil(DeviceHealth(wifiRssi: -80).warning)
        XCTAssertNil(DeviceHealth(battery: 90, thermal: "none", wifiRssi: -50).warning)
    }
}
