import XCTest
@testable import DexMirrorProtocol

final class MixerControlTests: XCTestCase {
    func testCommandAndStateRoundTrips() throws {
        let state = MixerState(available: true, layout: "pip", program: 0,
                               slots: [.init(index: 0, name: "Phone", hidden: true)], zoomOutput: false)
        let messages: [ControlMessage] = [
            .mixerState(state),
            .mixerCommand(.init(action: "setLayout", layout: "pip")),
            .mixerCommand(.init(action: "makeMain", slot: 0)),
            .mixerCommand(.init(action: "toggleHide", slot: 8)),
            .mixerCommand(.init(action: "setZoomOutput", enabled: false)),
        ]
        for message in messages { XCTAssertEqual(try ControlMessage.parse(message.json()), message) }
    }

    func testCommandsOnlyEditValidSceneValues() {
        var scene = MixScene()
        scene.slots[1] = "phone"
        XCTAssertFalse(MixerCommand(action: "setLayout", layout: "unknown").apply(to: &scene))
        XCTAssertFalse(MixerCommand(action: "makeMain", slot: 9).apply(to: &scene))
        XCTAssertTrue(MixerCommand(action: "setLayout", layout: "pip").apply(to: &scene))
        XCTAssertTrue(MixerCommand(action: "makeMain", slot: 1).apply(to: &scene))
        XCTAssertTrue(MixerCommand(action: "toggleHide", slot: 1).apply(to: &scene))
        XCTAssertEqual(scene.layout, .pip)
        XCTAssertEqual(scene.program, 1)
        XCTAssertTrue(scene.look(1).hidden)
        XCTAssertFalse(MixerCommand(action: "setZoomOutput").isValid)
    }
}
