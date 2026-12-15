import XCTest
@testable import DexMirrorProtocol

/// Editor zoom (Q21), continuity guard (M08), rehearsal truth (C23), shortcuts (Q34).
final class MixerBatch2Tests: XCTestCase {
    func testZoomKeepsHitsExactAndNeverLeavesPicture() {
        for z in EditorZoom.levels {
            for c in [(0.5, 0.5), (0.0, 0.0), (1.0, 1.0), (0.8, 0.3)] {
                let m = MixViewMap(width: 960, height: 600, zoom: EditorZoom(level: z, center: c))
                for p in [(0.1, 0.2), (0.5, 0.5), (0.93, 0.7)] {
                    let v = m.point(x: p.0, y: p.1), back = m.normalized(x: v.x, y: v.y)
                    XCTAssertEqual(back.x, p.0, accuracy: 1e-9); XCTAssertEqual(back.y, p.1, accuracy: 1e-9)
                }
                // The visible frame always shows only picture (no area outside 0…1).
                let f = m.frame
                let tl = m.normalized(x: f.x, y: f.y), br = m.normalized(x: f.x + f.w, y: f.y + f.h)
                XCTAssertGreaterThanOrEqual(tl.x, -1e-9); XCTAssertGreaterThanOrEqual(tl.y, -1e-9)
                XCTAssertLessThanOrEqual(br.x, 1 + 1e-9); XCTAssertLessThanOrEqual(br.y, 1 + 1e-9)
                XCTAssertEqual(br.x - tl.x, 1 / z, accuracy: 1e-9)
                let vis = m.zoom.visible
                XCTAssertEqual(vis.x, tl.x, accuracy: 1e-9); XCTAssertEqual(vis.w, 1 / z, accuracy: 1e-9)
            }
        }
    }

    func testZoomOneIsUnchangedAndStepsClamp() {
        XCTAssertEqual(MixViewMap(width: 800, height: 450).fitted, MixViewMap(width: 800, height: 450, zoom: EditorZoom(level: 1, center: (0.9, 0.1))).fitted)
        var z = EditorZoom()
        z = z.stepped(1); XCTAssertEqual(z.level, 1.5)
        for _ in 0..<10 { z = z.stepped(1) }
        XCTAssertEqual(z.level, 4)
        for _ in 0..<10 { z = z.stepped(-1) }
        XCTAssertTrue(z.isFit)
    }

    func testPanFollowsPointerAndClamps() {
        let m = MixViewMap(width: 960, height: 540, zoom: EditorZoom(level: 2))
        let before = m.normalized(x: 480, y: 270)
        let z = m.zoom.panned(dx: 100, dy: 0, frame: m.frame)
        let m2 = MixViewMap(width: 960, height: 540, zoom: z)
        // The output point that was under x=480 is now under x=580.
        XCTAssertEqual(m2.normalized(x: 580, y: 270).x, before.x, accuracy: 1e-9)
        let far = m.zoom.panned(dx: 100_000, dy: 100_000, frame: m.frame)
        XCTAssertEqual(far.center.x, 0.25, accuracy: 1e-9); XCTAssertEqual(far.center.y, 0.25, accuracy: 1e-9)
    }

    func testContinuityCoversAfterTimeoutAndRecoversWithHysteresis() {
        var g = ContinuityGuard(enabled: true, after: 5, recoverAfter: 3)
        XCTAssertFalse(g.update(now: 0, live: ["a", "b"], ages: [:]), "just went on air")
        XCTAssertFalse(g.update(now: 4, live: ["a", "b"], ages: ["a": 0.1, "b": 0.1]))
        XCTAssertTrue(g.update(now: 10, live: ["a", "b"], ages: ["a": 0.1, "b": 6]))
        XCTAssertTrue(g.update(now: 11, live: ["a", "b"], ages: ["a": 0.1, "b": 0.1]), "needs 3 s of fresh frames")
        XCTAssertTrue(g.update(now: 12, live: ["a", "b"], ages: ["a": 0.1, "b": 2]), "a stall resets recovery")
        XCTAssertTrue(g.update(now: 13, live: ["a", "b"], ages: ["a": 0.1, "b": 0.1]))
        XCTAssertTrue(g.update(now: 15, live: ["a", "b"], ages: ["a": 0.1, "b": 0.1]))
        XCTAssertFalse(g.update(now: 16.1, live: ["a", "b"], ages: ["a": 0.1, "b": 0.1]))
    }

    func testContinuityNeverDeliveredAndDisabled() {
        var g = ContinuityGuard(enabled: true, after: 5)
        XCTAssertFalse(g.update(now: 0, live: ["a"], ages: [:]))
        XCTAssertTrue(g.update(now: 6, live: ["a"], ages: [:]))
        var off = ContinuityGuard(enabled: false, after: 5)
        XCTAssertFalse(off.update(now: 100, live: ["a"], ages: ["a": 60]))
        XCTAssertFalse(g.update(now: 7, live: [], ages: [:]), "nothing on air: nothing to cover")
    }

    func testTruthReportsFallbackAndRehearsal() {
        var i = OutputInputs(); i.sinkConnected = true; i.liveSources = ["a"]; i.sourceAges = ["a": 9]; i.lastSentAge = 0.1
        i.fallbackCard = true
        let t = OutputTruth.evaluate(i)
        XCTAssertEqual(t.state, .fallbackCard); XCTAssertEqual(t.staleSources, ["a"]); XCTAssertNotEqual(t.kind, .live)
        i.rehearsal = true
        XCTAssertEqual(OutputTruth.evaluate(i).state, .rehearsal)
        i.privacy = true
        XCTAssertEqual(OutputTruth.evaluate(i).state, .privacy, "privacy always wins")
    }

    func testShortcutsRefuseReservedTypingAndConflicts() {
        let d: [String: KeyCombo?] = ["Studio ▸ Go Live": KeyCombo(key: "\r", shift: true), "Tile ▸ Lock": KeyCombo(key: "l", option: true),
                                      "Scenes ▸ Save": nil]
        var m = ShortcutMap()
        XCTAssertEqual(m.assign(KeyCombo(key: "q"), to: "Scenes ▸ Save", defaults: d), .reserved)
        XCTAssertEqual(m.assign(KeyCombo(key: "s", command: false), to: "Scenes ▸ Save", defaults: d), .typingKey)
        XCTAssertEqual(m.assign(KeyCombo(key: "l", option: true), to: "Scenes ▸ Save", defaults: d), .usedBy("Tile ▸ Lock"))
        XCTAssertNil(m.assign(KeyCombo(key: "s", option: true), to: "Scenes ▸ Save", defaults: d))
        XCTAssertEqual(m.effective(defaults: d)["Scenes ▸ Save"], KeyCombo(key: "s", option: true))
        XCTAssertNil(m.assign(nil, to: "Tile ▸ Lock", defaults: d))
        XCTAssertEqual(m.effective(defaults: d)["Tile ▸ Lock"], .some(nil), "cleared")
        XCTAssertNil(m.assign(KeyCombo(key: "l", option: true), to: "Scenes ▸ Save", defaults: d), "free again")
        XCTAssertTrue(m.reference(defaults: d).contains("⌥⌘L\tScenes ▸ Save"))
        m.resetAll(); XCTAssertEqual(m.effective(defaults: d)["Tile ▸ Lock"], d["Tile ▸ Lock"])
        let data = try! JSONEncoder().encode(m); XCTAssertEqual(try! JSONDecoder().decode(ShortcutMap.self, from: data), m)
    }
}
