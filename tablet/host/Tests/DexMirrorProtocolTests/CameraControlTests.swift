import XCTest
@testable import DexMirrorProtocol

final class CameraControlTests: XCTestCase {
    func testSettingsAndCapabilitiesRoundTrip() throws {
        let patch = CameraSettings(lens: .front, aeAfLock: false, torch: true, preset: .hd30)
        for message: ControlMessage in [
            .cameraControl(patch),
            .cameraState(patch),
            .cameraCapabilities(.init(lenses: [.front, .back], aeAfLock: true, torch: false, presets: [.hd30])),
        ] {
            XCTAssertEqual(try ControlMessage.parse(message.json()), message)
        }
    }

    func testMissingFieldsDoNotChangeSettings() throws {
        let body = Data(#"{"type":"cameraControl","cameraControl":{"torch":false}}"#.utf8)
        XCTAssertEqual(try ControlMessage.parse(body), .cameraControl(CameraSettings(torch: false)))
    }
}
