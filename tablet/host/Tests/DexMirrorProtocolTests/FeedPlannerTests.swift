import XCTest
@testable import DexMirrorProtocol

final class FeedPlannerTests: XCTestCase {
    func testDemandFollowsTileSizeAndScene() {
        var live = MixScene(); live.layout = .pip
        live.slots[0] = "big"; live.slots[1] = "inset"
        var single = MixScene(); single.slots[0] = "big"; single.slots[1] = "hidden"
        XCTAssertNil(FeedDemand.from(live: single, draft: nil)["hidden"], "a source in no visible tile has no demand")
        var draft = MixScene(); draft.layout = .single; draft.slots[0] = "next"
        let d = FeedDemand.from(live: live, draft: draft)
        XCTAssertEqual(d["big"]?.tier, .full)
        XCTAssertEqual(d["inset"]?.tier, .small)
        XCTAssertEqual(d["next"]?.tier, .full, "draft feeds are prewarmed before Go Live")
        XCTAssertEqual(d["next"]?.onAir, false)
    }

    func testUpgradeIsImmediateDowngradeWaits() {
        var p = FeedPlanner()
        let full = ["a": FeedDemand(area: 1, onAir: true, inDraft: false)]
        XCTAssertEqual(p.update(demand: full, sources: ["a"], now: 0)["a"], .full)
        // Hidden: no change until 10 s of steady demand.
        XCTAssertTrue(p.update(demand: [:], sources: ["a"], now: 1).isEmpty)
        XCTAssertTrue(p.update(demand: [:], sources: ["a"], now: 10.9).isEmpty)
        XCTAssertEqual(p.update(demand: [:], sources: ["a"], now: 11)["a"], .standby)
        // Back on air: at once.
        XCTAssertEqual(p.update(demand: full, sources: ["a"], now: 11.1)["a"], .full)
    }

    func testFlappingDoesNotOscillate() {
        var p = FeedPlanner()
        let on = ["a": FeedDemand(area: 1, onAir: true, inDraft: false)]
        _ = p.update(demand: on, sources: ["a"], now: 0)
        var changes = 0
        for i in 1...60 {   // hidden for 1 s, shown for 1 s, for a minute
            let t = Double(i)
            changes += p.update(demand: i % 2 == 0 ? on : [:], sources: ["a"], now: t).count
        }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(p.current["a"], .full)
    }

    func testPinWinsAndRemovedSourcesForget() {
        var p = FeedPlanner()
        p.pinned["a"] = .full
        XCTAssertEqual(p.update(demand: [:], sources: ["a"], now: 0)["a"], .full)
        XCTAssertTrue(p.update(demand: [:], sources: ["a"], now: 100).isEmpty)
        _ = p.update(demand: [:], sources: [], now: 101)
        XCTAssertNil(p.current["a"])
    }

    func testTierPresets() {
        XCTAssertEqual(FeedTier.full.preset, .sharp)
        XCTAssertEqual(FeedTier.standby.preset, .fast)
        XCTAssertTrue(FeedTier.standby < FeedTier.full)
    }
}
