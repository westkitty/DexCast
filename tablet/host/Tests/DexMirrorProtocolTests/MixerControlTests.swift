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

final class MixerDeckTests: XCTestCase {
    func testSceneRecallAndMarkerCommandsValidate() {
        XCTAssertTrue(MixerCommand(action: "recallScene", scene: "abc").isValid)
        XCTAssertFalse(MixerCommand(action: "recallScene").isValid)
        XCTAssertFalse(MixerCommand(action: "recallScene", scene: String(repeating: "x", count: 65)).isValid)
        XCTAssertTrue(MixerCommand(action: "addMarker").isValid)
        XCTAssertTrue(MixerCommand(action: "addMarker", name: "Intro").isValid)
        XCTAssertFalse(MixerCommand(action: "addMarker", name: String(repeating: "x", count: 81)).isValid)
        var scene = MixScene()
        XCTAssertFalse(MixerCommand(action: "recallScene", scene: "abc").apply(to: &scene), "handled by the app, not the scene model")
    }

    func testStateCarriesScenesRecordingAndAck() throws {
        let s = MixerState(available: true, scenes: [.init(id: "1", name: "Desk")], liveScene: "1", recording: true, ack: "c-7")
        let back = try JSONDecoder().decode(MixerState.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        let old = try JSONDecoder().decode(MixerState.self, from: Data(#"{"available":true}"#.utf8))
        XCTAssertNil(old.scenes, "older mixers simply omit the new fields")
    }
}
