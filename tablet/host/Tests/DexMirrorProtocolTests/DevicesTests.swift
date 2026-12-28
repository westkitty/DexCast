import XCTest
@testable import DexMirrorProtocol

final class DevicesTests: XCTestCase {
    private var dir: URL!
    private let tabletTok = String(repeating: "a1", count: 32)
    private let phoneTok = String(repeating: "b2", count: 32)
    private let otherTok = String(repeating: "c3", count: 32)

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dexdev-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testDirectRemembersAdvertisedPortWithoutBreakingLegacyRecord() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let s = DeviceTrustStore(base: base), key = "DexCast SM-X910"
        let token = String(repeating: "a", count: 64)
        try ViewerTrustFile.save(TrustedTablet(token: token, host: "10.0.0.1", bonjour: key), at: s.url(for: key))
        XCTAssertNil(s.load(key)?.port)
        s.remember(bonjour: key, token: token, host: "10.0.0.2", port: 47118)
        XCTAssertEqual(s.load(key)?.port, 47118)
        XCTAssertEqual(s.load(key)?.host, "10.0.0.2")
        XCTAssertEqual(s.load(key)?.token, token)
    }

    func testReplacedViewerStopsInsteadOfFighting() {
        let r = ShareReplaced.reason(by: "DexCast Webcam Mixer")
        XCTAssertTrue(r.hasPrefix(ShareReplaced.prefix))
        XCTAssertEqual(ShareReplaced.viewer(from: r), "DexCast Webcam Mixer")
        XCTAssertEqual(ShareReplaced.viewer(from: "replaced:"), "another viewer")
    }

    func testKeysComeFromTheDeviceNotTheIP() {
        XCTAssertEqual(DeviceKey.model(fromScreenName: "SM-X910 camera"), "SM-X910")
        XCTAssertEqual(DeviceKey.model(fromScreenName: "SM-G996U"), "SM-G996U")
        XCTAssertEqual(DeviceKey.model(fromBonjour: "DexCast SM-X910 (2)"), "SM-X910")
        XCTAssertEqual(DeviceKey.bonjour(forScreenName: "SM-G996U camera"), "DexCast SM-G996U")
        XCTAssertTrue(DeviceKey.sameDevice(bonjour: "DexCast SM-X910", screenName: "SM-X910 camera"))
        XCTAssertFalse(DeviceKey.sameDevice(bonjour: "DexCast SM-G996U", screenName: "SM-X910 camera"))
        XCTAssertNotEqual(DeviceKey.fileName("DexCast SM-X910"), DeviceKey.fileName("DexCast SM-G996U"))
    }

    func testTabletAndPhoneKeepSeparateChannels() {
        let s = DeviceTrustStore(base: dir)
        s.remember(bonjour: "DexCast SM-X910", token: tabletTok, host: "192.168.1.20", name: "SM-X910")
        s.remember(bonjour: "DexCast SM-G996U", token: phoneTok, host: "192.168.1.30", name: "SM-G996U camera")
        XCTAssertEqual(s.load("DexCast SM-X910")?.token, tabletTok)
        XCTAssertEqual(s.load("DexCast SM-X910")?.host, "192.168.1.20")
        XCTAssertEqual(s.load("DexCast SM-G996U")?.token, phoneTok)
        XCTAssertEqual(s.load("DexCast SM-G996U")?.host, "192.168.1.30")
        XCTAssertEqual(s.all().count, 2)
        // Re-pairing the phone touches only the phone.
        s.remember(bonjour: "DexCast SM-G996U", token: otherTok, host: "192.168.1.31")
        XCTAssertEqual(s.load("DexCast SM-X910")?.token, tabletTok)
        XCTAssertEqual(s.load("DexCast SM-X910")?.host, "192.168.1.20")
        XCTAssertEqual(s.load("DexCast SM-G996U")?.token, otherTok)
    }

    func testRejectedLegacyPairingStaysInSetupAndKeepsAddress() throws {
        let key = "DexCast SM-X910"
        let legacy = dir.appendingPathComponent("viewer-trust.json")
        try ViewerTrustFile.save(TrustedTablet(token: tabletTok, host: "192.168.1.20", bonjour: key, name: "SM-X910"), at: legacy)
        let store = DeviceTrustStore(base: dir)
        store.markPairingRequired(key, rejectedToken: phoneTok)
        XCTAssertNotEqual(store.load(key)?.requiresPairing, true)
        store.markPairingRequired(key, rejectedToken: tabletTok)
        XCTAssertEqual(store.load(key)?.requiresPairing, true)
        XCTAssertEqual(store.load(key)?.host, "192.168.1.20")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path))
        store.remember(bonjour: key, token: otherTok)
        XCTAssertNotEqual(store.load(key)?.requiresPairing, true)
        XCTAssertEqual(store.load(key)?.token, otherTok)
    }

    func testSecondIncomingViewerDoesNotReplaceFirstPairing() {
        let gate = PairingGate(code: "123456")
        let host = DeviceTrust(token: tabletTok, capacity: 8)
        guard case .accepted(let phone, true) = host.accept(deviceToken: nil, pairCode: "123456", gate: gate, now: 0) else {
            return XCTFail("The phone should pair")
        }
        let restarted = DeviceTrust(token: phone, previous: Array(host.tokens.dropLast()), capacity: 8)
        XCTAssertEqual(restarted.accept(deviceToken: tabletTok, pairCode: nil, gate: gate, now: 1),
                       .accepted(token: tabletTok, issuedNew: false))
        XCTAssertEqual(restarted.accept(deviceToken: phone, pairCode: nil, gate: gate, now: 2),
                       .accepted(token: phone, issuedNew: false))
    }

    func testForgettingOrLosingOneDeviceLeavesTheOther() {
        let s = DeviceTrustStore(base: dir)
        s.remember(bonjour: "DexCast SM-X910", token: tabletTok, name: "SM-X910")
        s.remember(bonjour: "DexCast SM-G996U", token: phoneTok, name: "SM-G996U")
        s.forget("DexCast SM-G996U")
        XCTAssertNil(s.load("DexCast SM-G996U"))
        XCTAssertEqual(s.load("DexCast SM-X910")?.token, tabletTok)
        XCTAssertEqual(s.all().map { $0.bonjour }, ["DexCast SM-X910"])
    }

    func testMigratesGoodOldFilesAndRefusesTheCrossWiredOne() throws {
        // What the MacBook had: View Tablet file naming the TABLET but keyed to the PHONE, plus a v8.0 camera file.
        try ViewerTrustFile.save(TrustedTablet(token: otherTok, host: nil, bonjour: "DexCast SM-G996U", name: "SM-X910 camera"),
                                 at: dir.appendingPathComponent("viewer-trust.json"))
        try ViewerTrustFile.save(TrustedTablet(token: tabletTok, host: nil, bonjour: "DexCast SM-X910", name: "SM-X910 camera"),
                                 at: dir.appendingPathComponent(CameraTrust.fileName(forDevice: "DexCast SM-X910")))
        let s = DeviceTrustStore(base: dir)
        XCTAssertEqual(s.migrate(), ["DexCast SM-X910"])
        XCTAssertEqual(s.load("DexCast SM-X910")?.token, tabletTok)
        XCTAssertNil(s.load("DexCast SM-G996U"))                              // cross-wired: phone pairs once with its code
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("viewer-trust.json").path))  // nothing deleted
        XCTAssertEqual(s.migrate(), [])                                        // idempotent
    }

    func testMigratesAConsistentSingleTabletFile() throws {
        try ViewerTrustFile.save(TrustedTablet(token: tabletTok, host: "10.0.0.5", bonjour: "DexCast SM-X910", name: "SM-X910"),
                                 at: dir.appendingPathComponent("viewer-trust.json"))
        let s = DeviceTrustStore(base: dir)
        XCTAssertEqual(s.load("DexCast SM-X910")?.host, "10.0.0.5")            // works before migration too
        XCTAssertEqual(s.migrate(), ["DexCast SM-X910"])
        XCTAssertEqual(s.load("DexCast SM-X910")?.token, tabletTok)
    }
}
