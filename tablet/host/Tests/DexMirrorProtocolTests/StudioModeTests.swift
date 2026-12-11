import XCTest
@testable import DexMirrorProtocol

final class StudioModeTests: XCTestCase {
    func testPreviewCanBeDiscardedOrTakenLive() {
        var state = StudioModeState()
        var edited = state.liveScene
        edited.slots[0] = "phone"
        state.setEnabled(true)
        state.edit(edited)
        XCTAssertTrue(state.hasPendingChanges)
        XCTAssertNil(state.liveScene.slots[0])
        state.discardDraft()
        XCTAssertFalse(state.hasPendingChanges)
        state.edit(edited)
        XCTAssertTrue(state.goLive())
        XCTAssertEqual(state.liveScene, edited)
        XCTAssertFalse(state.goLive())
    }

    func testTurningStudioOffKeepsLiveSceneAndResumesDirectEdits() {
        var state = StudioModeState()
        var edit = state.liveScene
        edit.slots[0] = "mac"
        state.setEnabled(true)
        state.edit(edit)
        state.setEnabled(false)
        XCTAssertNil(state.draftScene.slots[0])
        state.edit(edit)
        XCTAssertEqual(state.liveScene, edit)
        XCTAssertFalse(state.hasPendingChanges)
    }
}
