import XCTest
@testable import DexMirrorProtocol

final class RoutineTests: XCTestCase {
    func testRunsInOrderAndSkipsWhatIsAlreadyTrue() {
        var r = RoutineRun(.prepareCall)
        XCTAssertEqual(r.next(), .startWebcam)
        XCTAssertNil(r.next(), "one step at a time")
        r.complete(alreadyTrue: true)
        XCTAssertEqual(r.next(), .openMixer); r.complete()
        XCTAssertEqual(r.next(), .waitForLiveOutput); r.complete()
        XCTAssertNil(r.next())
        XCTAssertTrue(r.succeeded); XCTAssertTrue(r.finished)
        XCTAssertEqual(r.states[0], .alreadyDone)
        XCTAssertEqual(r.summary, "Prepare My Call: done")
    }

    func testFailureStopsAndRetryRepeatsOnlyTheFailedPart() {
        var r = RoutineRun(.prepareCall)
        _ = r.next(); r.complete()
        _ = r.next(); r.fail("window didn't open")
        XCTAssertNil(r.next(), "nothing after a failure runs")
        XCTAssertEqual(r.failure?.step, .openMixer)
        XCTAssertTrue(r.summary.contains("Open the Webcam Mixer"))
        XCTAssertTrue(r.retryFailed())
        XCTAssertEqual(r.states[0], .done, "the step that worked is not repeated")
        XCTAssertEqual(r.next(), .openMixer)
    }

    func testCancelLeavesFinishedStepsAlone() {
        var r = RoutineRun(.prepareCall)
        _ = r.next(); r.complete()
        _ = r.next()
        r.cancel()
        XCTAssertEqual(r.states, [.done, .canceled, .canceled])
        XCTAssertNil(r.next())
        XCTAssertEqual(r.summary, "Prepare My Call was stopped")
        XCTAssertTrue(r.retryFailed())
        XCTAssertEqual(r.next(), .openMixer)
    }

    func testNoRoutineRecordsOrSharesByItself() {
        for routine in RoutineLibrary().all(phone: "Pixel") {
            XCTAssertFalse(routine.affects.contains { $0.lowercased().contains("record") }, routine.name)
        }
        XCTAssertEqual(Routine.prepareCall.affects, ["Virtual camera (what calls receive)", "Webcam Mixer window"])
    }

    func testLibraryPersistsCustomAndLastSuccessful() throws {
        var lib = RoutineLibrary()
        lib.save(Routine(id: "x", name: "Mine", steps: [.openMixer], builtIn: true))
        lib.lastSuccessful = "x"
        let back = try JSONDecoder().decode(RoutineLibrary.self, from: JSONEncoder().encode(lib))
        XCTAssertEqual(back, lib)
        XCTAssertFalse(back.custom[0].builtIn)
        XCTAssertEqual(back.all(phone: nil).count, 4)
        lib.remove("x"); XCTAssertTrue(lib.custom.isEmpty)
    }
}

final class SetupReadinessTests: XCTestCase {
    func testOnlyUnresolvedAndRememberedSteps() {
        let checks = [
            SetupCheck(id: "camera", title: "Camera", ok: true, nextStep: ""),
            SetupCheck(id: "screen", title: "Screen", ok: false, nextStep: "Allow"),
            SetupCheck(id: "vcam", title: "Virtual camera", ok: nil, nextStep: "Install"),
            SetupCheck(id: "access", title: "Accessibility", ok: nil, nextStep: "Allow"),
        ]
        let seen: Set<String> = ["access", "screen"]
        XCTAssertEqual(SetupReadiness.unresolved(checks, seenOK: seen).map { $0.id }, ["screen", "vcam"])
        XCTAssertEqual(SetupReadiness.remember(checks, seenOK: seen), ["camera", "access"])
    }
}
