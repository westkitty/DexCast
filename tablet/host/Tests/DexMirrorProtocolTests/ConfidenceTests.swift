import XCTest
@testable import DexMirrorProtocol

/// C04 output truth, Q20/C10/C13 readiness, C09 lifecycle, C06 menu gate, C15 snapshots.
final class ConfidenceTests: XCTestCase {
    func healthy() -> OutputInputs {
        var i = OutputInputs()
        i.sinkConnected = true
        i.deviceName = "OBS Virtual Camera"
        i.liveSources = ["a", "b"]
        i.sourceAges = ["a": 0.1, "b": 0.2]
        i.lastSentAge = 0.05
        return i
    }

    // MARK: C04

    func testSendingFreshOnlyWithFreshFramesAndNeverClaimsConsumer() {
        let t = OutputTruth.evaluate(healthy())
        XCTAssertEqual(t.state, .sendingFresh)
        XCTAssertEqual(t.kind, .live)
        XCTAssertTrue(t.text.contains("call app use unknown"))
        XCTAssertTrue(t.text.contains("OBS Virtual Camera"))
    }

    func testConnectedIsNotLiveWithoutFrames() {
        var i = healthy(); i.lastSentAge = nil
        XCTAssertEqual(OutputTruth.evaluate(i).state, .notTakingFrames)
        i.lastSentAge = 3
        XCTAssertEqual(OutputTruth.evaluate(i).kind, .problem)
        var w = healthy(); w.sourceAges = [:]
        XCTAssertEqual(OutputTruth.evaluate(w).state, .waitingForFrames)
        XCTAssertEqual(OutputTruth.evaluate(w).staleSources, ["a", "b"])
    }

    func testStaleSourcesAreNamed() {
        var i = healthy(); i.sourceAges["b"] = 5
        let t = OutputTruth.evaluate(i) { $0 == "b" ? "Tablet" : $0 }
        XCTAssertEqual(t.state, .stale)
        XCTAssertEqual(t.kind, .waiting)
        XCTAssertTrue(t.text.contains("Tablet"))
        i.sourceAges["a"] = 4
        XCTAssertEqual(OutputTruth.evaluate(i).kind, .problem)          // everything frozen: a problem, not "live"
    }

    func testPrecedenceStoppedPrivacyPausedPermissionVirtualCamera() {
        var i = healthy()
        i.running = false
        XCTAssertEqual(OutputTruth.evaluate(i).state, .stopped)
        i.running = true; i.privacy = true; i.outputEnabled = false
        XCTAssertEqual(OutputTruth.evaluate(i).state, .privacy)         // privacy wins over everything but stopped
        i.privacy = false
        XCTAssertEqual(OutputTruth.evaluate(i).state, .paused)
        i.outputEnabled = true; i.needsCameraPermission = true; i.cameraPermission = .denied
        XCTAssertEqual(OutputTruth.evaluate(i).state, .waitingForPermission)
        XCTAssertEqual(OutputTruth.evaluate(i).kind, .problem)
        i.cameraPermission = .notDetermined
        XCTAssertEqual(OutputTruth.evaluate(i).kind, .waiting)
        i.cameraPermission = .granted; i.sinkConnected = false; i.sinkError = "no-virtual-camera"
        XCTAssertEqual(OutputTruth.evaluate(i).state, .noVirtualCamera)
        i.sinkError = "busy: another app"
        let c = OutputTruth.evaluate(i)
        XCTAssertEqual(c.state, .connecting)
        XCTAssertTrue(c.text.contains("another app"))
        i.sinkConnected = true; i.breakCard = true
        XCTAssertEqual(OutputTruth.evaluate(i).state, .breakCard)
        i.breakCard = false; i.liveSources = []
        XCTAssertEqual(OutputTruth.evaluate(i).state, .noCameras)
    }

    func testTruthCodable() throws {
        let t = OutputTruth.evaluate(healthy())
        XCTAssertEqual(try JSONDecoder().decode(OutputTruth.self, from: JSONEncoder().encode(t)), t)
    }

    // MARK: Q20 / C10 / C13

    func testReadinessShowsOnlyUnresolvedAndNeverFalseGreen() {
        var i = ReadinessInputs()
        i.needsCamera = true
        i.cameraPermission = .unknown
        i.virtualCameraNames = ["FaceTime HD Camera"]
        i.sinkConnected = false
        i.sources = [.init(id: "a", label: "Phone", age: nil), .init(id: "b", label: "Tablet", age: 0.2)]
        let items = Readiness.evaluate(i)
        let open = Readiness.unresolved(items).map(\.id)
        XCTAssertEqual(open, ["camera-permission", "virtual-camera", "output", "frames:a"])
        XCTAssertNil(items.first { $0.id == "camera-permission" }?.ok)    // unknown is not a pass
        XCTAssertFalse(Readiness.isReady(items))
        XCTAssertTrue(Readiness.unresolved(items).allSatisfy { $0.ok == nil || $0.fix != nil })
    }

    func testReadyWhenEverythingObserved() {
        var i = ReadinessInputs()
        i.needsCamera = true; i.cameraPermission = .granted
        i.virtualCameraNames = ["OBS Virtual Camera"]; i.sinkConnected = true
        i.sources = [.init(id: "a", label: "Phone", age: 0.3)]
        XCTAssertTrue(Readiness.isReady(Readiness.evaluate(i)))
        i.privacy = true
        XCTAssertEqual(Readiness.unresolved(Readiness.evaluate(i)).map(\.id), ["privacy"])
        i.privacy = false; i.sources = []
        XCTAssertEqual(Readiness.unresolved(Readiness.evaluate(i)).map(\.id), ["scene"])
        i.sources = [.init(id: "a", label: "Phone", age: 7)]
        let stale = Readiness.evaluate(i).first { $0.id == "frames:a" }!
        XCTAssertEqual(stale.ok, false)
        XCTAssertTrue(stale.detail.contains("7"))
    }

    // MARK: C09

    func testLifecycleRejectsDuplicatesAndStaleEvents() {
        var l = SessionLifecycle(startTimeout: 10)
        let g1 = l.requestStart(now: 0)!
        XCTAssertNil(l.requestStart(now: 0.1))                     // double click
        XCTAssertTrue(l.confirmRunning(generation: g1))
        XCTAssertNil(l.requestStart(now: 1))                       // hotkey while running
        let s = l.requestStop()!
        XCTAssertFalse(l.confirmRunning(generation: g1))           // late event from the old start
        XCTAssertFalse(l.fail(generation: g1, "late"))
        XCTAssertTrue(l.confirmStopped(generation: s))
        XCTAssertEqual(l.phase, .idle)
        XCTAssertNil(l.requestStop())                              // nothing to stop
    }

    func testStopWorksWhileStartingAndTimeoutFails() {
        var l = SessionLifecycle(startTimeout: 10)
        let g = l.requestStart(now: 0)!
        let s = l.requestStop()!                                   // Stop while connecting
        XCTAssertFalse(l.confirmRunning(generation: g))
        XCTAssertTrue(l.confirmStopped(generation: s))
        let g2 = l.requestStart(now: 100)!
        XCTAssertFalse(l.checkTimeout(now: 105))
        XCTAssertTrue(l.checkTimeout(now: 111))
        XCTAssertEqual(l.phase, .failed)
        XCTAssertNotNil(l.lastError)
        XCTAssertFalse(l.confirmRunning(generation: g2))
        XCTAssertNotNil(l.requestStart(now: 120))                  // Retry allowed after failure
    }

    // MARK: C06

    func testHundredUpdatesDuringMenuTrackingRunOnceAfter() {
        var g = MenuTrackingGate()
        XCTAssertTrue(g.request())
        g.began()
        var ranDuring = 0
        for _ in 0..<100 { if g.request() { ranDuring += 1 } }
        XCTAssertEqual(ranDuring, 0)
        XCTAssertEqual(g.deferredCount, 100)
        g.began()                                                   // submenu
        XCTAssertFalse(g.ended())
        XCTAssertTrue(g.ended())                                    // last menu closed: one refresh
        XCTAssertFalse(g.ended())
        XCTAssertTrue(g.request())
    }

    // MARK: C15

    func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-test-\(UUID().uuidString)/scene.json")
    }

    func testSnapshotKeepsPreviousAndRecoversFromCorruption() throws {
        let url = tempURL()
        let store = SnapshotStore<[String]>(url: url, schema: 1)
        XCTAssertEqual(store.load().source, .none)
        try store.save(["one"])
        try store.save(["two"])
        XCTAssertEqual(store.load().value, ["two"])
        try Data("{ not json".utf8).write(to: url)
        let r = store.load(now: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(r.value, ["one"])
        XCTAssertEqual(r.source, .previous)
        XCTAssertNotNil(r.movedCorrupt)
        XCTAssertTrue(FileManager.default.fileExists(atPath: r.movedCorrupt!.path))    // never deleted
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testSnapshotRejectsNewerSchemaAndSkipsIdenticalSave() throws {
        let url = tempURL()
        try SnapshotStore<Int>(url: url, schema: 2).save(5)
        XCTAssertNil(SnapshotStore<Int>(url: url, schema: 1).load().value)     // never misread a newer format
        let s = SnapshotStore<Int>(url: url, schema: 2)
        try s.save(5)                                                            // unchanged: previous not rotated
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.previousURL.path))
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testRunMarkerDistinguishesInterruptedFromClean() {
        let m = RunMarker(url: tempURL())
        XCTAssertFalse(m.wasInterrupted)
        m.started()
        XCTAssertTrue(m.wasInterrupted)              // as the next launch would see it after a crash
        m.stoppedCleanly()
        XCTAssertFalse(m.wasInterrupted)
    }
}

final class RecoveryAdviceTests: XCTestCase {
    func testFixTargetsOnlyTheFailedCameras() {
        let t = OutputTruth(state: .stale, kind: .problem, text: "", staleSources: ["android:Tab"])
        let a = RecoveryAdvice.for(t)
        XCTAssertEqual(a.fix, .reconnect(["android:Tab"]))
        XCTAssertEqual(a.fixTitle, "Reconnect This Camera")
        XCTAssertTrue(a.callSees.contains("held"))
    }

    func testSafeStatesOfferNoFixAndSayWhatTheCallSees() {
        for s in [OutputState.privacy, .breakCard, .rehearsal] {
            let a = RecoveryAdvice.for(OutputTruth(state: s, kind: .paused, text: ""))
            XCTAssertNil(a.fix)
            XCTAssertTrue(a.callSees.contains("nothing private"))
        }
        XCTAssertNil(RecoveryAdvice.for(OutputTruth(state: .sendingFresh, kind: .live, text: "")).fix)
    }

    func testEveryProblemSaysWhatTheCallSees() {
        for s in OutputState.allCases where s != .sendingFresh && s != .stopped {
            XCTAssertFalse(RecoveryAdvice.for(OutputTruth(state: s, kind: .problem, text: "")).callSees.isEmpty, s.rawValue)
        }
    }
}
