import XCTest
@testable import DexMirrorProtocol

final class ShareKindTests: XCTestCase {
    private let phone = "DexCast SM-G996U", cam = "DexCast SM-G996U camera"
    private let token = String(repeating: "a1", count: 32)

    func testKindFromNameAndDetails() {
        XCTAssertEqual(ShareKind.of(bonjour: phone, txt: "screen"), .screen)
        XCTAssertEqual(ShareKind.of(bonjour: cam, txt: "camera"), .camera)
        XCTAssertEqual(ShareKind.of(bonjour: cam, txt: nil), .camera)
        XCTAssertEqual(ShareKind.of(bonjour: cam + " (2)", txt: nil), .camera)
        XCTAssertEqual(ShareKind.of(bonjour: phone, txt: nil), .unknown)
        XCTAssertEqual(ShareKind.of(bonjour: phone, txt: "something new"), .unknown)
    }

    func testBothSharesAreTheSameDevice() {
        for n in [phone, phone + " (2)", cam, cam + " (2)"] {
            XCTAssertEqual(DeviceKey.model(fromBonjour: n), "SM-G996U")
            XCTAssertEqual(DeviceKey.canonical(n), phone)
            XCTAssertEqual(DeviceKey.fileName(n), DeviceKey.fileName(phone))
        }
    }

    func testEachViewerTakesItsOwnShare() {
        let both: [(name: String, kind: ShareKind)] = [(phone, .screen), (cam, .camera), ("DexCast SM-X910", .screen)]
        XCTAssertEqual(ShareChoice.pick(both, wanted: phone, camera: false), .take(0))
        XCTAssertEqual(ShareChoice.pick(both, wanted: phone, camera: true), .take(1))
    }

    func testNeverTakesTheOtherKind() {
        XCTAssertEqual(ShareChoice.pick([(cam, .camera)], wanted: phone, camera: false), .otherKind)
        XCTAssertEqual(ShareChoice.pick([(phone, .screen)], wanted: phone, camera: true), .otherKind)
        XCTAssertEqual(ShareChoice.pick([("DexCast SM-X910", .camera)], wanted: phone, camera: true), .none)
        XCTAssertEqual(ShareChoice.pick([], wanted: phone, camera: false), .none)
    }

    func testOlderAppsStillWork() {
        XCTAssertEqual(ShareChoice.pick([(phone, .unknown)], wanted: phone, camera: false), .take(0))
        XCTAssertEqual(ShareChoice.pick([(phone, .unknown)], wanted: phone, camera: true), .settle(0))
        XCTAssertEqual(ShareChoice.pick([(phone, .unknown), (cam, .camera)], wanted: phone, camera: true), .take(1))
    }

    func testTwoDevicesOfOneModelStayAmbiguous() {
        XCTAssertEqual(ShareChoice.pick([(phone, .screen), (phone + " (2)", .screen)], wanted: phone, camera: false), .ambiguous)
        XCTAssertEqual(ShareChoice.pick([(cam, .camera), (cam + " (2)", .camera)], wanted: phone, camera: true), .ambiguous)
        XCTAssertEqual(ShareChoice.pick([(phone, .unknown), (phone + " (2)", .unknown)], wanted: phone, camera: true), .ambiguous)
        XCTAssertEqual(ShareChoice.pick([(phone, .screen), ("DexCast SM-X910", .screen)], wanted: "", camera: false), .ambiguous)
    }

    func testRememberedPortsAreKeptApart() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = DeviceTrustStore(base: dir)
        s.remember(bonjour: phone, token: token, host: "10.0.0.2", port: 47110)
        XCTAssertEqual(s.load(phone)?.rememberedPort(camera: false), 47110)
        XCTAssertNil(s.load(phone)?.rememberedPort(camera: true))
        s.remember(bonjour: cam, host: "10.0.0.2", port: 50123, camera: true)
        XCTAssertEqual(s.load(phone)?.rememberedPort(camera: false), 47110)
        XCTAssertEqual(s.load(phone)?.rememberedPort(camera: true), 50123)
        // Next time the camera started first and has the usual port: the screen's old port is no longer the screen's.
        s.remember(bonjour: phone, host: "10.0.0.2", port: 47110, camera: true)
        XCTAssertNil(s.load(phone)?.rememberedPort(camera: false))
        XCTAssertEqual(s.load(phone)?.rememberedPort(camera: true), 47110)
        XCTAssertEqual(s.load(phone)?.token, token)
        XCTAssertEqual(s.all().count, 1)
        // Records from before ports were saved: the usual port, for the screen only.
        XCTAssertEqual(TrustedTablet(token: token).rememberedPort(camera: false), 47110)
        XCTAssertNil(TrustedTablet(token: token).rememberedPort(camera: true))
    }
}
