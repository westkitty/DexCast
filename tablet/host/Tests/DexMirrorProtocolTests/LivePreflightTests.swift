import XCTest
@testable import DexMirrorProtocol

final class LivePreflightTests: XCTestCase {
    func testDropoutNeverAdoptsAnAvailableSubstituteAndRequiresStableRecovery() {
        var guardrail = ProgramSafety.Guard()
        func step(_ now: Double, _ ages: [String: Double]) -> ProgramSafety.Decision {
            guardrail.update(now: now, live: ["phone"], ages: ages, privacy: false, rehearsal: false, breakCard: false)
        }
        XCTAssertEqual(step(0, ["phone": 0]).picture, .scene)
        XCTAssertEqual(step(1.1, ["tablet": 0]).missing, ["phone"])
        XCTAssertEqual(step(1.2, ["tablet": 0]).picture, .reconnecting)
        XCTAssertEqual(step(2, ["phone": 0]).picture, .reconnecting)
        XCTAssertEqual(step(3, ["phone": 1.01]).picture, .reconnecting)
        XCTAssertEqual(step(4, ["phone": 0]).picture, .reconnecting)
        XCTAssertEqual(step(6.9, ["phone": 0]).picture, .reconnecting)
        XCTAssertEqual(step(7, ["phone": 0]).picture, .scene)
    }

    func testPrivacyRehearsalAndBreakCardAreNotOverridden() {
        var g = ProgramSafety.Guard()
        XCTAssertEqual(g.update(now: 0, live: ["phone"], ages: [:], privacy: true, rehearsal: false, breakCard: true).picture, .privacy)
        XCTAssertEqual(g.update(now: 1, live: ["phone"], ages: [:], privacy: false, rehearsal: true, breakCard: true).picture, .privacy)
        XCTAssertEqual(g.update(now: 2, live: ["phone"], ages: [:], privacy: false, rehearsal: false, breakCard: true).picture, .breakCard)
        XCTAssertEqual(g.update(now: 3, live: [], ages: ["tablet": 0], privacy: false, rehearsal: false, breakCard: false).picture, .noCamera)
        XCTAssertEqual(g.update(now: 4, live: ["phone"], ages: ["phone": .nan], privacy: false, rehearsal: false, breakCard: false).picture, .reconnecting)
    }

    private func result(changeAt: Int? = nil, dropAt: Int? = nil, sinkAt: Int? = nil,
                        queueAt: Int? = nil, gap: Bool = false) -> LivePreflight.Result? {
        var p = LivePreflight()
        var result: LivePreflight.Result?
        for tick in 0...20 {
            if gap && (5...10).contains(tick) { continue }
            let route = tick == changeAt ? ["tablet"] : ["phone"]
            let observation = LivePreflight.Observation(route: route, fresh: tick == dropAt ? [] : route,
                                                        connected: tick != sinkAt, hasRecentProgramEnqueue: tick != queueAt)
            result = p.sample(at: Double(tick) / 4, observation)
            if tick < 20 { XCTAssertNil(result) }
        }
        return result
    }

    func testFiveSecondsAndIndependentEvidence() {
        XCTAssertEqual(result()?.camerasVerified, true)
        XCTAssertEqual(result()?.outputVerified, true)
        XCTAssertEqual(result(dropAt: 7)?.camerasVerified, false)
        XCTAssertEqual(result(dropAt: 7)?.outputVerified, true)
        XCTAssertEqual(result(sinkAt: 7)?.outputVerified, false)
        XCTAssertEqual(result(queueAt: 7)?.outputVerified, false)
        XCTAssertEqual(result(gap: true)?.camerasVerified, false)
        XCTAssertEqual(result(gap: true)?.outputVerified, false)
        XCTAssertEqual(result(changeAt: 7)?.changedRoute, true)
        XCTAssertEqual(result(changeAt: 7)?.camerasVerified, false)
        XCTAssertEqual(result(changeAt: 7)?.outputVerified, false)
    }

    func testConnectedAloneCannotPass() {
        var p = LivePreflight()
        let connected = LivePreflight.Observation(route: ["phone"], fresh: [], connected: true, hasRecentProgramEnqueue: false)
        for t in 0..<5 { XCTAssertNil(p.sample(at: Double(t), connected)) }
        let r = p.sample(at: 5, connected)
        XCTAssertEqual(r?.camerasVerified, false)
        XCTAssertEqual(r?.outputVerified, false)
    }
}
