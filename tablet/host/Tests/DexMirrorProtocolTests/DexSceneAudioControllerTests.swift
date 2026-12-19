import Foundation
import XCTest
@testable import DexMirrorProtocol

final class DexSceneAudioControllerTests: XCTestCase {
    private let phone = DexSceneAudioSource.remote(deviceID: "android:phone")
    private let tablet = DexSceneAudioSource.remote(deviceID: "android:tablet")
    private let mac = DexSceneAudioSource.mac(inputUID: "USB-123")

    func testLegacyOrUnknownDataDoesNotArmOrSelectDevice() throws {
        struct Scene: Codable { var audio: DexSceneAudioSource? }
        let legacy = try JSONDecoder().decode(Scene.self, from: Data("{}".utf8))
        XCTAssertEqual(DexSceneAudioController(saved: legacy.audio).program, .off)
        let unknown = try JSONDecoder().decode(Scene.self, from: Data(#"{"audio":{"kind":"future","id":"known"}}"#.utf8))
        XCTAssertEqual(unknown.audio, .off)
        let blank = try JSONDecoder().decode(Scene.self, from: Data(#"{"audio":{"kind":"remote","id":""}}"#.utf8))
        XCTAssertEqual(blank.audio, .off)
        let decoded = try JSONDecoder().decode(DexSceneAudioSource.self, from: JSONEncoder().encode(mac))
        XCTAssertEqual(decoded, mac)
        XCTAssertNil(DexSceneAudioController(saved: decoded).ticket)
    }

    func testDraftApprovalIsNotLiveAndUnarmedTakeMutesPriorMic() throws {
        var mix = DexSceneAudioController(saved: phone)
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "known")
        let old = try XCTUnwrap(mix.armProgram(now: 0))
        mix.stage(tablet)
        XCTAssertEqual(mix.ticket, old)
        XCTAssertNil(mix.takeDraft(revision: mix.draftRevision, now: 1))
        XCTAssertEqual(mix.program, tablet)
        XCTAssertNil(mix.ticket)
        XCTAssertEqual(mix.outputState(now: 1), .needsArm)
        XCTAssertFalse(mix.accepts(old, from: phone))
    }

    func testTakeChangesGenerationAndRejectsStaleOrWrongInput() throws {
        var mix = DexSceneAudioController(saved: phone)
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "known")
        let old = try XCTUnwrap(mix.armProgram(now: 0))
        mix.stage(tablet)
        let revision = mix.draftRevision
        XCTAssertTrue(mix.armDraft(revision: revision))
        XCTAssertEqual(mix.ticket, old)
        let new = try XCTUnwrap(mix.takeDraft(revision: revision, now: 1))
        XCTAssertNotEqual(new.generation, old.generation)
        XCTAssertEqual(new.source, tablet)
        XCTAssertFalse(mix.accepts(old, from: phone))
        XCTAssertFalse(mix.accepts(new, from: phone))
        XCTAssertTrue(mix.accepts(new, from: tablet))
        XCTAssertFalse(mix.armDraft(revision: revision))
        XCTAssertNil(mix.takeDraft(revision: revision, now: 2))
        XCTAssertEqual(mix.ticket, new)
    }

    func testLateApprovalCannotArmReselectedSameInput() {
        var mix = DexSceneAudioController()
        mix.updateAvailability(inputs: [phone], outputUID: "known")
        mix.stage(phone)
        let old = mix.draftRevision
        mix.stage(phone)
        XCTAssertFalse(mix.armDraft(revision: old))
        XCTAssertFalse(mix.draftIsArmed)
        XCTAssertNil(mix.takeDraft(revision: mix.draftRevision, now: 1))
    }

    func testDeviceRemovalDoesNotFallBackOrRestartWhenReconnected() throws {
        var mix = DexSceneAudioController(saved: phone)
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "known")
        let old = try XCTUnwrap(mix.armProgram(now: 0))
        mix.updateAvailability(inputs: [tablet], outputUID: "known")
        XCTAssertEqual(mix.outputState(now: 1), .unavailable)
        XCTAssertNil(mix.ticket)
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "known")
        XCTAssertEqual(mix.outputState(now: 2), .needsArm)
        let new = try XCTUnwrap(mix.armProgram(now: 2))
        XCTAssertNotEqual(new.generation, old.generation)
    }

    func testChangedOutputDisarmsDraftAndLive() throws {
        var mix = DexSceneAudioController(saved: phone)
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "known")
        _ = try XCTUnwrap(mix.armProgram(now: 0))
        mix.stage(tablet)
        XCTAssertTrue(mix.armDraft(revision: mix.draftRevision))
        mix.updateAvailability(inputs: [phone, tablet], outputUID: "different")
        XCTAssertFalse(mix.draftIsArmed)
        XCTAssertNil(mix.ticket)
        XCTAssertNil(mix.takeDraft(revision: mix.draftRevision, now: 1))
        mix.updateAvailability(inputs: [phone, tablet], outputUID: nil)
        XCTAssertEqual(mix.outputState(now: 1), .needsOutput)
    }

    func testPrivacyAndRehearsalRevokeAndNeverResumeMicAutomatically() throws {
        var mix = DexSceneAudioController(saved: mac)
        mix.updateAvailability(inputs: [mac], outputUID: "known")
        let old = try XCTUnwrap(mix.armProgram(now: 0))
        mix.setInhibited(privacy: true, rehearsal: false)
        XCTAssertEqual(mix.outputState(now: 1), .mutedByPrivacyOrRehearsal)
        XCTAssertFalse(mix.acknowledgeOutput(old, from: mac, at: 1))
        mix.setInhibited(privacy: false, rehearsal: true)
        XCTAssertEqual(mix.outputState(now: 2), .mutedByPrivacyOrRehearsal)
        mix.setInhibited(privacy: false, rehearsal: false)
        XCTAssertEqual(mix.outputState(now: 3), .needsArm)
        XCTAssertNil(mix.ticket)
    }

    func testActualLocalStateNeedsFreshSinkAcknowledgement() throws {
        var mix = DexSceneAudioController(saved: phone)
        mix.updateAvailability(inputs: [phone], outputUID: "known")
        let t = try XCTUnwrap(mix.armProgram(now: 10))
        XCTAssertEqual(mix.outputState(now: 10), .waitingForAudio)
        XCTAssertFalse(mix.acknowledgeOutput(t, from: phone, at: 9))
        XCTAssertFalse(mix.acknowledgeOutput(t, from: tablet, at: 10))
        XCTAssertTrue(mix.acknowledgeOutput(t, from: phone, at: 10.1))
        XCTAssertFalse(mix.acknowledgeOutput(t, from: phone, at: 10.05))
        XCTAssertEqual(mix.outputState(now: 10.4), .sendingLocally)
        XCTAssertEqual(mix.outputState(now: 11.1), .waitingForAudio)
    }
}
