import XCTest
@testable import DexMirrorProtocol

final class FacadeTests: XCTestCase {
    func testLegacyOverlayDoesNotActivateFacade() throws {
        let legacy = #"{"lowerThird":{"title":"Camera"}}"#
        let value = try JSONDecoder().decode(MixOverlays.self, from: Data(legacy.utf8))
        XCTAssertNil(value.facade)
        XCTAssertEqual(value.lowerThird?.title, "Camera")
    }

    func testStageSequenceStopsAtReturnAndRoundTrips() throws {
        var facade = FacadeSettings(enabled: true)
        XCTAssertEqual(facade.stage, .ready)
        facade.advance()
        XCTAssertEqual(facade.stage, .induction)
        facade.advance()
        XCTAssertEqual(facade.stage, .mainLoop)
        facade.advance()
        XCTAssertEqual(facade.stage, .sealAndReturn)
        facade.advance()
        XCTAssertFalse(facade.enabled)
        let encoded = try JSONEncoder().encode(facade)
        XCTAssertEqual(try JSONDecoder().decode(FacadeSettings.self, from: encoded), facade)
    }

    func testDraftIsolationAndImmediateHide() {
        var studio = StudioModeState()
        studio.setEnabled(true)
        var s = studio.draftScene
        s.overlays = MixOverlays(facade: .init(enabled: true))
        studio.edit(s)
        XCTAssertNotEqual(studio.liveScene.overlays?.facade?.enabled, true)
        XCTAssertTrue(studio.goLive())
        XCTAssertEqual(studio.liveScene.overlays?.facade?.enabled, true)
        studio.hideFacade()
        XCTAssertNotEqual(studio.liveScene.overlays?.facade?.enabled, true)
        XCTAssertNotEqual(studio.draftScene.overlays?.facade?.enabled, true)
    }

    func testSavedSceneDisarmsLiveEffectAndPreservesOtherOverlays() {
        var s = MixScene()
        s.overlays = MixOverlays(lowerThird: .init(title: "Camera"), facade: .init(enabled: true, stage: .mainLoop))
        let saved = s.forFacadePersistence()
        XCTAssertFalse(saved.overlays!.facade!.enabled)
        XCTAssertEqual(saved.overlays!.facade!.stage, .ready)
        XCTAssertEqual(saved.overlays?.lowerThird?.title, "Camera")
        XCTAssertEqual(s.overlays?.facade?.enabled, true)
    }

    func testManualCueAndStageReset() {
        var settings = FacadeSettings(enabled: true, stage: .mainLoop)
        settings.manualCue = .hold
        XCTAssertEqual(settings.cue(at: 99).title, "Hold")
        settings.advance()
        XCTAssertNil(settings.manualCue)
    }

    func testDeterministicCueAndPauseClock() {
        var clock = FacadeClock()
        var settings = FacadeSettings(enabled: true, stage: .mainLoop)
        XCTAssertEqual(clock.elapsed(settings, now: 100), 0)
        XCTAssertEqual(clock.elapsed(settings, now: 103), 3)
        settings.paused = true
        XCTAssertEqual(clock.elapsed(settings, now: 104), 3)
        XCTAssertEqual(clock.elapsed(settings, now: 108), 3)
        settings.paused = false
        XCTAssertEqual(clock.elapsed(settings, now: 110), 3)
        XCTAssertEqual(clock.elapsed(settings, now: 112), 5)
        XCTAssertNotEqual(settings.cue(at: 0).title, settings.cue(at: 6).title)
        settings.advance()
        XCTAssertEqual(clock.elapsed(settings, now: 113), 0)
    }
}
