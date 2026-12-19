import XCTest
@testable import DexMirrorProtocol

final class CameraCommandGateTests: XCTestCase {
    let grant = CameraCommandGate.Grant(allowedDevices: ["tablet"], allowedActions: Set(CameraCommandGate.Action.allCases))

    func dev(program: Bool = false, reachable: Bool = true, armed: Bool = true) -> CameraCommandGate.Device {
        .init(paired: true, available: reachable, connected: reachable, explicitRemoteCaptureAllowed: armed,
              isUsedByProgram: program, draftScenes: ["B"])
    }

    func testPreviewOnlyAndDoesNotTouchSharedLiveHardware() {
        let r = CameraCommandGate.Request(id: UUID(), action: .switchLens, device: "tablet", draftScene: "B", lens: .rear, issuedAt: 9)
        XCTAssertEqual(CameraCommandGate.evaluate(r, grant: grant, device: dev(), now: 10, previousRequests: []), .requestDraftChange)
        XCTAssertEqual(CameraCommandGate.evaluate(r, grant: grant, device: dev(program: true), now: 10, previousRequests: []),
                       .block("That hardware is currently on air"))
    }

    func testOfflinePermissionsAndExpiry() {
        let r = CameraCommandGate.Request(id: UUID(), action: .start, device: "tablet", draftScene: "B", lens: .front, issuedAt: 8)
        for d in [dev(reachable: false), dev(armed: false)] {
            XCTAssertEqual(CameraCommandGate.evaluate(r, grant: grant, device: d, now: 9, previousRequests: []),
                           .block("Open DexCast on the paired device and allow this action there"))
        }
        for args in [(14.0, Set<UUID>()), (9.0, [r.id])] {
            XCTAssertEqual(CameraCommandGate.evaluate(r, grant: grant, device: dev(), now: args.0, previousRequests: args.1),
                           .block("Request expired or was already handled"))
        }
    }

    func testStopCanTakePriorityOverPreviewGuardButOtherDeviceCannot() {
        let r = CameraCommandGate.Request(id: UUID(), action: .stop, device: "tablet", draftScene: nil, lens: nil, issuedAt: 9)
        XCTAssertEqual(CameraCommandGate.evaluate(r, grant: grant, device: dev(program: true), now: 10, previousRequests: []), .requestStop)
        let no = CameraCommandGate.Grant(allowedDevices: ["phone"], allowedActions: [.stop])
        XCTAssertEqual(CameraCommandGate.evaluate(r, grant: no, device: dev(), now: 10, previousRequests: []),
                       .block("Not authorized for this paired device and action"))
    }
}
