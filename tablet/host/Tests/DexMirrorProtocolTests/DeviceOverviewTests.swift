import XCTest
@testable import DexMirrorProtocol

final class DeviceOverviewTests: XCTestCase {
    func testRolesAreOnlyWhatWasShown() {
        var reg = DeviceRegistry()
        reg.setNickname("android:DexCast S21", "Desk phone")
        reg.seen("android:DexCast S21", address: "10.0.0.5", roles: ["camera"])
        let rows = DeviceOverview.rows(registry: reg, local: [("mac:abc", "FaceTime HD"), ("screen", "Screen")],
                                       discovered: ["DexCast Tab"], paired: [.init(bonjour: "DexCast S21", needsPairing: false)],
                                       connected: ["mac:abc"], extraRoles: ["android:DexCast S21": ["camera controls"]])
        XCTAssertEqual(rows.map { $0.id }, ["mac:abc", "screen", "android:DexCast S21", "android:DexCast Tab"])
        XCTAssertEqual(rows[0].roles, ["camera"]); XCTAssertTrue(rows[0].connected)
        XCTAssertEqual(rows[1].roles, ["screen capture"])
        XCTAssertEqual(rows[2].name, "Desk phone")
        XCTAssertEqual(rows[2].roles, ["camera", "camera controls"])
        XCTAssertEqual(rows[2].pairing, .paired)
        XCTAssertFalse(rows[2].available)
        XCTAssertEqual(rows[2].statusText, "Not found right now")
        XCTAssertEqual(rows[3].roles, [], "an unpaired device found on the network is not assumed to offer anything")
        XCTAssertEqual(rows[3].statusText, "Found — not paired yet")
    }

    func testNeedsPairingIsExplicit() {
        let rows = DeviceOverview.rows(registry: DeviceRegistry(), local: [], discovered: ["DexCast Tab"],
                                       paired: [.init(bonjour: "DexCast Tab", needsPairing: true)], connected: [])
        XCTAssertEqual(rows.first?.pairing, .needsPairing)
        XCTAssertTrue(rows.first?.statusText.hasPrefix("Needs pairing again") == true)
    }
}
