import XCTest
@testable import DexMirrorProtocol

/// Confidence release: PiP grip (P0), snapping/guides (Q01/Q02), locks (Q04), nudging (Q05),
/// precise frames (Q06), size presets (Q07).
final class PipEditTests: XCTestCase {
    func pip(_ n: Int = 2) -> MixScene {
        var s = MixScene(); s.layout = .pip; s.transition = .cut
        for i in 0..<n { s.slots[i] = "cam\(i)" }
        return s
    }
    /// Several preview sizes, including letterboxed ones (bars left/right and top/bottom).
    let sizes: [(Double, Double)] = [(960, 540), (640, 480), (1280, 600), (420, 236), (1600, 900)]

    func gripCentre(_ s: MixScene, _ k: PointScale, inset: Int = 0) -> (x: Double, y: Double)? {
        guard let g = PipEditor.grips(s, scale: k).first(where: { $0.index == inset }) else { return nil }
        return (g.rect.x + g.rect.w / 2, g.rect.y + g.rect.h / 2)
    }

    // MARK: P0 grip

    func testGripVisibleTopCentreAtEverySize() {
        let s = pip()
        for (w, h) in sizes {
            let k = PointScale(MixViewMap(width: w, height: h))
            let r = MixEdit.pipRects(s)[0]
            guard let g = PipEditor.grips(s, scale: k).first else { XCTFail("no grip at \(w)x\(h)"); continue }
            XCTAssertGreaterThanOrEqual(g.rect.x, r.x, "\(w)x\(h)")
            XCTAssertLessThanOrEqual(g.rect.x + g.rect.w, r.x + r.w)
            // Below the top resize band, so the top edge still resizes.
            XCTAssertGreaterThan(g.rect.y, r.y + PipGrip.edgeBand * k.y)
            if g.size == .full { XCTAssertEqual(g.rect.h / k.y, 28, accuracy: 0.001) }
            // Never overlaps the ⋯ button's click circle.
            let m = PipEditor.menuPoint(slot: g.slot, in: s)!
            let nearestX = min(max(m.x, g.rect.x), g.rect.x + g.rect.w), nearestY = min(max(m.y, g.rect.y), g.rect.y + g.rect.h)
            XCTAssertGreaterThan(hypot((m.x - nearestX) / k.x, (m.y - nearestY) / k.y), 19, "\(w)x\(h)")
        }
    }

    func testGripDragMovesWholePipWithoutModifierAndKeepsFraming() {
        for (w, h) in sizes {
            var s = pip()
            var look = TileLook(); look.zoom = 1.5; look.panX = 0.1; look.brightness = 0.2
            s.setLook(1, look)
            let k = PointScale(MixViewMap(width: w, height: h))
            let before = MixEdit.pipRects(s)[0]
            guard let c = gripCentre(s, k) else { XCTFail("grip \(w)x\(h)"); continue }
            guard case let .drag(d)? = PipEditor.resolve(s, x: c.x, y: c.y, scale: k) else {
                XCTFail("grip did not resolve to a move at \(w)x\(h)"); continue
            }
            guard case .pipMove = d else { XCTFail("not a move"); continue }
            MixEdit.drag(&s, d, x: c.x - 0.1, y: c.y - 0.05)
            let after = MixEdit.pipRects(s)[0]
            XCTAssertEqual(after.x, before.x - 0.1, accuracy: 1e-9)
            XCTAssertEqual(after.y, before.y - 0.05, accuracy: 1e-9)
            XCTAssertEqual(after.w, before.w, accuracy: 1e-12)          // size preserved
            XCTAssertEqual(after.h, before.h, accuracy: 1e-12)
            XCTAssertEqual(s.look(1), look)                              // framing and look untouched
        }
    }

    func testPictureDragStillPansAndOptionDragStillMoves() {
        let s = pip()
        let k = PointScale(MixViewMap(width: 960, height: 540))
        let r = MixEdit.pipRects(s)[0]
        let lower = (x: r.midX, y: r.y + r.h * 0.75)
        XCTAssertEqual(PipEditor.resolve(s, x: lower.x, y: lower.y, scale: k), .pan(slot: 1))
        guard case .drag(.pipMove)? = PipEditor.resolve(s, x: lower.x, y: lower.y, scale: k, moveTile: true) else {
            return XCTFail("Option-drag must move the PiP")
        }
        // Main tile background pans the main camera.
        XCTAssertEqual(PipEditor.resolve(s, x: 0.2, y: 0.3, scale: k), .pan(slot: 0))
    }

    func testEdgesResizeAndMenuWins() {
        let s = pip()
        let k = PointScale(MixViewMap(width: 960, height: 540))
        let r = MixEdit.pipRects(s)[0]
        guard case .drag(.pipResize(0, .bottomRight))? = PipEditor.resolve(s, x: r.x + r.w, y: r.y + r.h, scale: k) else {
            return XCTFail("corner should resize")
        }
        guard case .drag(.pipResize(0, .left))? = PipEditor.resolve(s, x: r.x, y: r.midY, scale: k) else {
            return XCTFail("left edge should resize")
        }
        guard case .drag(.pipResize(0, .top))? = PipEditor.resolve(s, x: r.x + r.w * 0.25, y: r.y, scale: k) else {
            return XCTFail("top edge still resizes beside the grip")
        }
        let m = PipEditor.menuPoint(slot: 1, in: s)!
        XCTAssertEqual(PipEditor.resolve(s, x: m.x, y: m.y, scale: k), .menu(slot: 1))
    }

    func testTinyInsetFallsBackToCompactOrNone() {
        var s = pip()
        var p = MixParams(); p.pip = [MixRect(x: 0.5, y: 0.5, w: 0.1, h: 0.1)]; s.currentParams = p
        let mid = PointScale(MixViewMap(width: 1000, height: 562.5))     // tile = 100 × 56 pt
        let small = PointScale(MixViewMap(width: 420, height: 236))
        XCTAssertEqual(PipEditor.grips(s, scale: PointScale(MixViewMap(width: 1600, height: 900))).first?.size, .full)
        XCTAssertEqual(PipEditor.grips(s, scale: mid).first?.size, .compact)
        XCTAssertTrue(PipEditor.grips(s, scale: small).isEmpty)       // too small: Option-drag / keyboard instead
        // Still movable by Option-drag where the picture is clear of the edges and the ⋯ button.
        guard case .drag(.pipMove)? = PipEditor.resolve(s, x: 0.53, y: 0.5 + 40 / 562.5, scale: mid, moveTile: true) else {
            return XCTFail("tiny tile must still Option-drag")
        }
    }

    func testOverlappingInsetsTopmostGripWins() {
        var s = pip(3)
        var p = MixParams()
        p.pip = [MixRect(x: 0.3, y: 0.3, w: 0.3, h: 0.3), MixRect(x: 0.32, y: 0.31, w: 0.3, h: 0.3)]
        s.currentParams = p
        let k = PointScale(MixViewMap(width: 960, height: 540))
        let lowerGrip = PipEditor.grips(s, scale: k).first { $0.index == 0 }!
        let c = (x: lowerGrip.rect.x + lowerGrip.rect.w / 2, y: lowerGrip.rect.y + lowerGrip.rect.h / 2)
        // The lower inset's grip is covered by inset 1 here: it must not move inset 0.
        if case .drag(.pipMove(0, _, _))? = PipEditor.resolve(s, x: c.x, y: c.y, scale: k) {
            XCTFail("a covered grip was grabbed")
        }
        let top = PipEditor.grips(s, scale: k).first { $0.index == 1 }!
        guard case .drag(.pipMove(1, _, _))? = PipEditor.resolve(s, x: top.rect.midX, y: top.rect.midY, scale: k) else {
            return XCTFail("top grip should move inset 1")
        }
    }

    func testEmptyInsetHasGripButNoPan() {
        var s = pip(1)
        _ = TileAssign.addEmptyTile(&s)
        let k = PointScale(MixViewMap(width: 960, height: 540))
        XCTAssertEqual(PipEditor.grips(s, scale: k).count, 1)
        let r = MixEdit.pipRects(s)[0]
        XCTAssertNil(PipEditor.resolve(s, x: r.midX, y: r.y + r.h * 0.8, scale: k))
    }

    func testOutsidePictureGrabsNothing() {
        let k = PointScale(MixViewMap(width: 960, height: 540))
        XCTAssertNil(PipEditor.resolve(pip(), x: -0.01, y: 0.5, scale: k))
        XCTAssertNil(PipEditor.resolve(pip(), x: 0.5, y: 1.2, scale: k))
    }

    func testMoveClampedToCanvas() {
        var s = pip()
        let r = MixEdit.pipRects(s)[0]
        MixEdit.drag(&s, .pipMove(index: 0, dx: 0.01, dy: 0.01), x: 5, y: 5)
        let a = MixEdit.pipRects(s)[0]
        XCTAssertEqual(a.x + a.w, 1, accuracy: 1e-9); XCTAssertEqual(a.y + a.h, 1, accuracy: 1e-9)
        XCTAssertEqual(a.w, r.w, accuracy: 1e-12)
    }

    // MARK: Q04 locks

    func testLockedInsetRejectsEveryGeometryEdit() {
        var s = pip()
        s.setLocked(1, true)
        let k = PointScale(MixViewMap(width: 960, height: 540))
        let r = MixEdit.pipRects(s)[0]
        XCTAssertTrue(PipEditor.grips(s, scale: k).isEmpty)
        XCTAssertNil(PipEditor.resolve(s, x: r.midX, y: r.midY, scale: k))
        XCTAssertNil(PipEditor.resolve(s, x: r.midX, y: r.midY, scale: k, moveTile: true))
        XCTAssertNil(PipEditor.resolve(s, x: r.x + r.w, y: r.y + r.h, scale: k))
        XCTAssertFalse(PipEditor.nudge(&s, inset: 0, dxPx: 10, dyPx: 0))
        XCTAssertFalse(PipEditor.applyPreset(&s, inset: 0, .large))
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: 0, y: 0, w: 400, h: 225, keepAspect: true), .failure(.locked))
        // Menu still opens (to unlock); the main tile is still editable.
        let m = PipEditor.menuPoint(slot: 1, in: s)!
        XCTAssertEqual(PipEditor.resolve(s, x: m.x, y: m.y, scale: k), .menu(slot: 1))
        XCTAssertEqual(PipEditor.resolve(s, x: 0.2, y: 0.3, scale: k), .pan(slot: 0))
        s.setLocked(1, false)
        XCTAssertNil(s.locks)
        XCTAssertTrue(PipEditor.nudge(&s, inset: 0, dxPx: 10, dyPx: 0))
    }

    func testLocksSurviveCodingAndOldScenesLoad() throws {
        var s = pip(); s.setLocked(1, true)
        let back = try JSONDecoder().decode(MixScene.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.locks, [1])
        let old = try JSONDecoder().decode(MixScene.self, from: Data(#"{"layout":"pip","slots":["a","b"],"program":0}"#.utf8))
        XCTAssertNil(old.locks)
        let bad = try JSONDecoder().decode(MixScene.self, from: Data(#"{"layout":"pip","locks":[1,42,-3]}"#.utf8))
        XCTAssertEqual(bad.locks, [1])
    }

    func testDividersLockOnlyWhenAllTilesLocked() {
        var s = MixScene(); s.layout = .sideBySide; s.slots[0] = "a"; s.slots[1] = "b"
        let k = PointScale(MixViewMap(width: 960, height: 540))
        s.setLocked(0, true)
        XCTAssertEqual(PipEditor.resolve(s, x: 0.501, y: 0.5, scale: k), .drag(.splitX))
        s.setLocked(1, true)
        XCTAssertNil(PipEditor.resolve(s, x: 0.501, y: 0.5, scale: k))
    }

    // MARK: Q01/Q02 snapping

    func testSnapToCanvasCentreAndEdge() {
        var s = pip()
        let k = PointScale(MixViewMap(width: 960, height: 540))
        let r = MixEdit.pipRects(s)[0]
        // Drop the inset's centre 3 pt right of the frame centre: it snaps onto x = 0.5.
        let gx = 0.5 + 3 * k.x
        let guides = MixSnap.drag(&s, .pipMove(index: 0, dx: r.w / 2, dy: r.h / 2), x: gx, y: 0.3, scale: k)
        let a = MixEdit.pipRects(s)[0]
        XCTAssertEqual(a.midX, 0.5, accuracy: 1e-9)
        XCTAssertTrue(guides.contains(.vertical(x: 0.5)))
        XCTAssertEqual(a.w, r.w, accuracy: 1e-12)
        // Left edge 2 pt from 0 snaps to 0.
        _ = MixSnap.drag(&s, .pipMove(index: 0, dx: 0, dy: 0), x: 2 * k.x, y: 0.31, scale: k)
        XCTAssertEqual(MixEdit.pipRects(s)[0].x, 0, accuracy: 1e-9)
    }

    func testSnapToNeighbourAndBypass() {
        var s = pip(3)
        var p = MixParams()
        p.pip = [MixRect(x: 0.1, y: 0.1, w: 0.2, h: 0.2), MixRect(x: 0.55, y: 0.6, w: 0.2, h: 0.2)]
        s.currentParams = p
        let k = PointScale(MixViewMap(width: 960, height: 540))
        // Move inset 1 so its top lands 4 pt below inset 0's top: snaps to y = 0.1.
        let want = 0.1 + 4 * k.y
        var bypassed = s
        let g = MixSnap.drag(&s, .pipMove(index: 1, dx: 0, dy: 0), x: 0.55, y: want, scale: k)
        XCTAssertEqual(MixEdit.pipRects(s)[1].y, 0.1, accuracy: 1e-9)
        XCTAssertTrue(g.contains { if case let .horizontal(y) = $0 { return abs(y - 0.1) < 1e-9 }; return false })
        let none = MixSnap.drag(&bypassed, .pipMove(index: 1, dx: 0, dy: 0), x: 0.55, y: want, scale: k, bypass: true)
        XCTAssertEqual(MixEdit.pipRects(bypassed)[1].y, want, accuracy: 1e-9)
        XCTAssertTrue(none.isEmpty)
        // Tolerance 0 = off.
        var off = pip(3); off.currentParams = p
        XCTAssertTrue(MixSnap.drag(&off, .pipMove(index: 1, dx: 0, dy: 0), x: 0.55, y: want, scale: k, points: 0).isEmpty)
    }

    func testSnapResizeKeepsShapeAndAnchor() {
        var s = pip()
        var p = MixParams(); p.pip = [MixRect(x: 0.2, y: 0.2, w: 0.25, h: 0.25)]; s.currentParams = p
        let k = PointScale(MixViewMap(width: 960, height: 540))
        // Pull the right edge to 3 pt short of the frame centre: it snaps to 0.5.
        _ = MixSnap.drag(&s, .pipResize(index: 0, handle: .right), x: 0.5 - 3 * k.x, y: 0.3, scale: k)
        let a = MixEdit.pipRects(s)[0]
        XCTAssertEqual(a.x + a.w, 0.5, accuracy: 1e-9)
        XCTAssertEqual(a.x, 0.2, accuracy: 1e-12)
        XCTAssertEqual(a.w, a.h, accuracy: 1e-12)
    }

    // MARK: Q05 nudge

    func testNudgeMovesByPixelsAndClamps() {
        var s = pip()
        let before = PipEditor.framePx(s, inset: 0)!
        XCTAssertTrue(PipEditor.nudge(&s, inset: 0, dxPx: -1, dyPx: 0))
        XCTAssertEqual(PipEditor.framePx(s, inset: 0)!.x, before.x - 1)
        XCTAssertTrue(PipEditor.nudge(&s, inset: 0, dxPx: 0, dyPx: -10))
        XCTAssertEqual(PipEditor.framePx(s, inset: 0)!.y, before.y - 10)
        XCTAssertTrue(PipEditor.nudge(&s, inset: 0, dxPx: 5000, dyPx: 0))
        let r = MixEdit.pipRects(s)[0]; XCTAssertEqual(r.x + r.w, 1, accuracy: 1e-9)
        XCTAssertFalse(PipEditor.nudge(&s, inset: 0, dxPx: 10, dyPx: 0))       // already at the edge
        var notPip = MixScene(); notPip.layout = .grid; notPip.slots[0] = "a"; notPip.slots[1] = "b"
        XCTAssertFalse(PipEditor.nudge(&notPip, inset: 0, dxPx: 1, dyPx: 0))
    }

    // MARK: Q06 precise frame

    func testPreciseFrameValidation() {
        var s = pip()
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: 100, y: 50, w: 576, h: 0, keepAspect: true),
                       .success(MixRect(x: 100.0 / 1920, y: 50.0 / 1080, w: 0.3, h: 0.3)))
        XCTAssertEqual(PipEditor.framePx(s, inset: 0)!.w, 576)
        XCTAssertEqual(PipEditor.framePx(s, inset: 0)!.h, 324)
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: 0, y: 0, w: 100, h: 0, keepAspect: true), .failure(.tooSmall))
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: 0, y: 0, w: 1800, h: 0, keepAspect: true), .failure(.tooLarge))
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: 1500, y: 0, w: 576, h: 0, keepAspect: true), .failure(.outside))
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 0, x: .nan, y: 0, w: 576, h: 0, keepAspect: true), .failure(.outside))
        // Free aspect.
        guard case .success = PipEditor.setFrame(&s, inset: 0, x: 0, y: 0, w: 576, h: 540, keepAspect: false) else { return XCTFail() }
        XCTAssertEqual(PipEditor.framePx(s, inset: 0)!.h, 540)
        XCTAssertEqual(PipEditor.setFrame(&s, inset: 3, x: 0, y: 0, w: 576, h: 0, keepAspect: true), .failure(.notInset))
    }

    func testResetInsetRestoresDefaultOnlyForThatInset() {
        var s = pip(3)
        let defaults = MixEdit.pipRects(s)
        MixEdit.drag(&s, .pipMove(index: 0, dx: 0, dy: 0), x: 0.1, y: 0.1)
        MixEdit.drag(&s, .pipMove(index: 1, dx: 0, dy: 0), x: 0.4, y: 0.1)
        let moved1 = MixEdit.pipRects(s)[1]
        XCTAssertTrue(PipEditor.resetInset(&s, inset: 0))
        XCTAssertEqual(MixEdit.pipRects(s)[0], defaults[0])
        XCTAssertEqual(MixEdit.pipRects(s)[1], moved1)
        s.setLocked(PipEditor.slot(ofInset: 1, in: s)!, true)
        XCTAssertFalse(PipEditor.resetInset(&s, inset: 1))
    }

    // MARK: Q07 presets

    func testSizePresetsKeepCornerAndMargin() {
        var s = pip()                       // default bottom-right corner
        for preset in PipEditor.SizePreset.allCases {
            XCTAssertTrue(PipEditor.applyPreset(&s, inset: 0, preset))
            let r = MixEdit.pipRects(s)[0]
            XCTAssertEqual(r.w, preset.fraction, accuracy: 1.0 / 1920)   // whole output pixels
            XCTAssertEqual(r.w, r.h, accuracy: 1.0 / 1080)
            XCTAssertEqual(r.x + r.w, 0.98, accuracy: 0.0101)       // stays bottom-right, near the margin
            XCTAssertLessThanOrEqual(r.y + r.h, 1)
        }
        var tl = pip(); tl.corner = .topLeft
        XCTAssertTrue(PipEditor.applyPreset(&tl, inset: 0, .large))
        let r = MixEdit.pipRects(tl)[0]
        XCTAssertLessThan(r.x, 0.05); XCTAssertLessThan(r.y, 0.05)
    }

    func testInsetSlotMapping() {
        var s = pip(3); s.program = 2
        XCTAssertEqual(PipEditor.slot(ofInset: 0, in: s), 0)
        XCTAssertEqual(PipEditor.inset(ofSlot: 1, in: s), 1)
        XCTAssertNil(PipEditor.inset(ofSlot: 2, in: s))           // the main tile is not an inset
    }
}
