import XCTest
@testable import DexMirrorProtocol

final class MixEditTests: XCTestCase {
    func scene(_ layout: MixLayout, _ n: Int) -> MixScene {
        var s = MixScene()
        s.layout = layout
        for i in 0..<n { s.slots[i] = "cam\(i)" }
        return s
    }

    func testDragSideBySideDivider() {
        var s = scene(.sideBySide, 2)
        XCTAssertEqual(MixEdit.hit(s, x: 0.505, y: 0.5), .splitX)
        XCTAssertNil(MixEdit.hit(s, x: 0.3, y: 0.5))
        MixEdit.drag(&s, .splitX, x: 0.3, y: 0.5)
        let t = s.tiles()
        XCTAssertEqual(t[0].rect.w, 576)
        XCTAssertEqual(t[1].rect.x, 576)
        XCTAssertEqual(t[1].rect.w, 1920 - 576)
        // Clamped so both cameras stay visible.
        MixEdit.drag(&s, .splitX, x: 0.0, y: 0.5)
        XCTAssertEqual(s.currentParams.splitX, 0.1)
    }

    func testStackedBigStripSidebar() {
        var s = scene(.stacked, 2)
        MixEdit.drag(&s, .splitY, x: 0.5, y: 0.25)
        XCTAssertEqual(s.tiles()[0].rect.h, 270)
        var b = scene(.bigStrip, 3)
        XCTAssertEqual(MixEdit.hit(b, x: 0.2, y: 0.78), .splitY)
        MixEdit.drag(&b, .splitY, x: 0.2, y: 0.6)
        XCTAssertEqual(b.tiles()[0].rect.h, 648)
        XCTAssertEqual(b.tiles()[1].rect.y, 648)
        var sb = scene(.sidebar, 3)
        XCTAssertEqual(MixEdit.hit(sb, x: 0.75, y: 0.1), .splitX)
        MixEdit.drag(&sb, .splitX, x: 0.6, y: 0.1)
        XCTAssertEqual(sb.tiles()[0].rect.w, 1152)
        XCTAssertEqual(sb.tiles()[1].rect.x, 1152)
    }

    func testGridCross() {
        var s = scene(.grid, 4)
        MixEdit.drag(&s, .splitX, x: 0.25, y: 0.5)
        MixEdit.drag(&s, .splitY, x: 0.5, y: 0.75)
        let t = s.tiles().map { $0.rect }
        XCTAssertEqual(t[0], MixRect(x: 0, y: 0, w: 480, h: 810))
        XCTAssertEqual(t[3], MixRect(x: 480, y: 810, w: 1440, h: 270))
        // Every pixel is covered exactly once.
        XCTAssertEqual(t.reduce(0) { $0 + $1.w * $1.h }, 1920 * 1080)
    }

    func testDiagonalAngleMoveFlip() {
        var s = scene(.diagonal, 2)
        XCTAssertEqual(MixEdit.hit(s, x: 0.6, y: 0.05), .diagTop)
        XCTAssertEqual(MixEdit.hit(s, x: 0.4, y: 0.95), .diagBottom)
        guard case .diagMove? = MixEdit.hit(s, x: 0.5, y: 0.5) else { return XCTFail("middle grabs the line") }
        MixEdit.drag(&s, .diagTop, x: 0.8, y: 0)
        XCTAssertEqual(MixEdit.diagonal(s).top, 0.8)
        XCTAssertEqual(MixEdit.diagonal(s).bottom, 0.4)
        MixEdit.drag(&s, .diagMove(grab: 0.6, top: 0.8, bottom: 0.4), x: 0.7, y: 0.5)
        XCTAssertEqual(MixEdit.diagonal(s).top, 0.9, accuracy: 1e-9)      // clamped at the edge
        XCTAssertEqual(MixEdit.diagonal(s).bottom, 0.5, accuracy: 1e-9)
        MixEdit.flipDiagonal(&s)
        XCTAssertEqual(MixEdit.diagonal(s).top, 0.5, accuracy: 1e-9)       // "/" became "\"
        XCTAssertEqual(MixEdit.diagonal(s).bottom, 0.9, accuracy: 1e-9)
        let p = s.currentParams
        XCTAssertTrue(MixGeometry.onDiagonalA(x: 900, y: 10, top: p.diagTop!, bottom: p.diagBottom!))
        XCTAssertFalse(MixGeometry.onDiagonalA(x: 1100, y: 10, top: p.diagTop!, bottom: p.diagBottom!))
        // The read-back probes land on the right sides of the moved line.
        let t = s.tiles()
        let a = MixGeometry.probe(t, 0, params: p)!, b = MixGeometry.probe(t, 1, params: p)!
        XCTAssertTrue(MixGeometry.onDiagonalA(x: Double(a.x), y: Double(a.y), top: p.diagTop!, bottom: p.diagBottom!))
        XCTAssertFalse(MixGeometry.onDiagonalA(x: Double(b.x), y: Double(b.y), top: p.diagTop!, bottom: p.diagBottom!))
    }

    func testPipMoveAndResize() {
        var s = scene(.pip, 2)
        let r = MixEdit.pipRects(s)[0]
        guard case let .pipMove(i, dx, dy)? = MixEdit.hit(s, x: r.x + 0.05, y: r.y + 0.05) else { return XCTFail("grabs the PiP") }
        XCTAssertEqual(i, 0)
        XCTAssertEqual(dx, 0.05, accuracy: 1e-9)
        XCTAssertEqual(dy, 0.05, accuracy: 1e-9)
        MixEdit.drag(&s, .pipMove(index: 0, dx: 0.05, dy: 0.05), x: 0.15, y: 0.15)
        var t = s.tiles()
        XCTAssertEqual(t[1].rect.x, 192)
        XCTAssertEqual(t[1].rect.y, 108)
        // Resize from the bottom-right corner; it stays 16:9.
        let r2 = MixEdit.pipRects(s)[0]
        XCTAssertEqual(MixEdit.hit(s, x: r2.x + r2.w, y: r2.y + r2.h), .pipResize(index: 0))
        MixEdit.drag(&s, .pipResize(index: 0), x: 0.6, y: 0.3)
        t = s.tiles()
        XCTAssertEqual(t[1].rect.w, 960)
        XCTAssertEqual(t[1].rect.h, 540)
        // Can't be dragged off screen.
        MixEdit.drag(&s, .pipMove(index: 0, dx: 0, dy: 0), x: 0.9, y: 0.9)
        XCTAssertLessThanOrEqual(MixEdit.pipRects(s)[0].x + MixEdit.pipRects(s)[0].w, 1.0 + 1e-9)
        // Picking a corner puts it back.
        MixEdit.clearPip(&s)
        XCTAssertEqual(s.tiles(), scene(.pip, 2).tiles())
    }

    func testSavedPerLayoutAndReset() throws {
        var s = scene(.sideBySide, 2)
        MixEdit.drag(&s, .splitX, x: 0.3, y: 0.5)
        s.layout = .stacked
        XCTAssertEqual(s.currentParams, MixParams())        // other layouts unaffected
        MixEdit.drag(&s, .splitY, x: 0.5, y: 0.7)
        let back = try JSONDecoder().decode(MixScene.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.params["side-by-side"]?.splitX, 0.3)
        XCTAssertEqual(back.params["stacked"]?.splitY, 0.7)
        s.resetLayout()
        XCTAssertNil(s.params["stacked"])
        XCTAssertEqual(s.params["side-by-side"]?.splitX, 0.3)
        // 0.8.4 scenes (no params) still decode.
        let old = #"{"layout":"pip","slots":["a","b",null,null],"program":0,"transition":"fade","corner":"topLeft"}"#
        let o = try JSONDecoder().decode(MixScene.self, from: Data(old.utf8))
        XCTAssertTrue(o.params.isEmpty)
    }

    func testNoHandlesWhereNothingToDrag() {
        XCTAssertTrue(MixEdit.handles(scene(.single, 1)).isEmpty)
        XCTAssertTrue(MixEdit.handles(scene(.grid3, 9)).isEmpty)
        XCTAssertNil(MixEdit.hit(scene(.spotlight, 4), x: 0.5, y: 0.5))
        XCTAssertEqual(MixEdit.handles(scene(.grid, 4)).count, 2)
    }

    // MARK: v8.6 view mapping, handles, window fit

    func testViewMapAtSeveralSizes() {
        // Exactly 16:9: the picture fills the view.
        let a = MixViewMap(width: 960, height: 540)
        XCTAssertEqual(a.fitted, MixRect(x: 0, y: 0, w: 960, h: 540))
        XCTAssertEqual(a.outputPixel(x: 480, y: 270).x, 960)
        XCTAssertEqual(a.outputPixel(x: 480, y: 270).y, 540)
        // Wide view: bars left and right. 1600x540 -> picture 960 wide, starting at x = 320.
        let b = MixViewMap(width: 1600, height: 540)
        XCTAssertEqual(b.fitted.x, 320, accuracy: 1e-9)
        XCTAssertEqual(b.fitted.w, 960, accuracy: 1e-9)
        XCTAssertEqual(b.normalized(x: 320, y: 0).x, 0, accuracy: 1e-9)
        XCTAssertEqual(b.normalized(x: 1280, y: 540).x, 1, accuracy: 1e-9)
        XCTAssertFalse(b.contains(x: 100, y: 270))            // in the bar
        // Tall/small view: bars top and bottom. 400x400 -> 400x225 at y = 87.5.
        let c = MixViewMap(width: 400, height: 400)
        XCTAssertEqual(c.fitted.h, 225, accuracy: 1e-9)
        XCTAssertEqual(c.fitted.y, 87.5, accuracy: 1e-9)
        XCTAssertEqual(c.outputPixel(x: 200, y: 200).x, 960)
        XCTAssertEqual(c.outputPixel(x: 200, y: 200).y, 540)
        // Round trip at an awkward size.
        let d = MixViewMap(width: 733, height: 611)
        let p = d.point(x: 0.37, y: 0.81), n = d.normalized(x: p.x, y: p.y)
        XCTAssertEqual(n.x, 0.37, accuracy: 1e-9)
        XCTAssertEqual(n.y, 0.81, accuracy: 1e-9)
        // 8 points of grab distance is a bigger fraction of a small preview.
        XCTAssertGreaterThan(c.slop(points: 8).x, a.slop(points: 8).x)
    }

    func testClickOnPipThroughLetterboxedView() {
        // A PiP in the bottom-right; a 1600x540 view letterboxes the picture. Clicking where the PiP is DRAWN grabs it.
        let s = scene(.pip, 2)
        let r = MixEdit.pipRects(s)[0]
        for (w, h) in [(960.0, 540.0), (1600.0, 540.0), (400.0, 400.0), (733.0, 611.0)] {
            let m = MixViewMap(width: w, height: h)
            let c = m.point(x: r.x + r.w / 2, y: r.y + r.h / 2)
            let n = m.normalized(x: c.x, y: c.y), sl = m.slop(points: 8)
            guard case .pipMove(let i, _, _)? = MixEdit.hit(s, x: n.x, y: n.y, slopX: sl.x, slopY: sl.y) else { return XCTFail("no grab at \(w)x\(h)") }
            XCTAssertEqual(i, 0)
            // A click in the letterbox bar never grabs it.
            let bar = m.normalized(x: 2, y: 2)
            XCTAssertNil(MixEdit.hit(s, x: bar.x, y: bar.y, slopX: sl.x, slopY: sl.y))
        }
    }

    func testResizeFromEveryEdgeAndCorner() {
        var s = scene(.pip, 2)
        MixEdit.drag(&s, .pipMove(index: 0, dx: 0, dy: 0), x: 0.4, y: 0.4)       // PiP at (0.4, 0.4) size 0.28
        let r = MixEdit.pipRects(s)[0]
        let sl = (x: 0.01, y: 0.018)
        func grab(_ x: Double, _ y: Double) -> MixDrag? { MixEdit.hit(s, x: x, y: y, slopX: sl.x, slopY: sl.y) }
        XCTAssertEqual(grab(r.x, r.y), .pipResize(index: 0, handle: .topLeft))
        XCTAssertEqual(grab(r.x + r.w, r.y), .pipResize(index: 0, handle: .topRight))
        XCTAssertEqual(grab(r.x, r.y + r.h), .pipResize(index: 0, handle: .bottomLeft))
        XCTAssertEqual(grab(r.x + r.w, r.y + r.h), .pipResize(index: 0, handle: .bottomRight))
        XCTAssertEqual(grab(r.x + r.w / 2, r.y), .pipResize(index: 0, handle: .top))
        XCTAssertEqual(grab(r.x + r.w / 2, r.y + r.h), .pipResize(index: 0, handle: .bottom))
        XCTAssertEqual(grab(r.x, r.y + r.h / 2), .pipResize(index: 0, handle: .left))
        XCTAssertEqual(grab(r.x + r.w, r.y + r.h / 2), .pipResize(index: 0, handle: .right))
        // Top-left drag: the bottom-right corner stays where it was.
        var a = s
        MixEdit.drag(&a, .pipResize(index: 0, handle: .topLeft), x: 0.5, y: 0.5)
        let ra = MixEdit.pipRects(a)[0]
        XCTAssertEqual(ra.x + ra.w, r.x + r.w, accuracy: 1e-9)
        XCTAssertEqual(ra.y + ra.h, r.y + r.h, accuracy: 1e-9)
        XCTAssertEqual(ra.w, 0.18, accuracy: 2e-3)
        XCTAssertEqual(ra.w, ra.h, accuracy: 2e-3)
        // Left edge grows leftwards, keeping the right edge and the top.
        var b = s
        MixEdit.drag(&b, .pipResize(index: 0, handle: .left), x: 0.3, y: 0.5)
        let rb = MixEdit.pipRects(b)[0]
        XCTAssertEqual(rb.x + rb.w, r.x + r.w, accuracy: 1e-9)
        XCTAssertEqual(rb.y, r.y, accuracy: 1e-9)
        XCTAssertEqual(rb.w, 0.38, accuracy: 2e-3)
        // Never bigger than the room it has, never smaller than 10 %.
        var c = s
        MixEdit.drag(&c, .pipResize(index: 0, handle: .bottomRight), x: 5, y: 5)
        XCTAssertLessThanOrEqual(MixEdit.pipRects(c)[0].x + MixEdit.pipRects(c)[0].w, 1.0 + 1e-9)
        MixEdit.drag(&c, .pipResize(index: 0, handle: .bottomRight), x: 0, y: 0)
        XCTAssertEqual(MixEdit.pipRects(c)[0].w, 0.1, accuracy: 1e-9)
    }

    func testDividerGrabIsInViewPoints() {
        let s = scene(.sideBySide, 2)
        for (w, h) in [(960.0, 540.0), (500.0, 281.0), (1600.0, 540.0)] {
            let m = MixViewMap(width: w, height: h), sl = m.slop(points: 8)
            let line = m.point(x: 0.5, y: 0.5)
            let near = m.normalized(x: line.x + 6, y: line.y), far = m.normalized(x: line.x + 14, y: line.y)
            XCTAssertEqual(MixEdit.hit(s, x: near.x, y: near.y, slopX: sl.x, slopY: sl.y), .splitX, "\(w)x\(h)")
            XCTAssertNil(MixEdit.hit(s, x: far.x, y: far.y, slopX: sl.x, slopY: sl.y), "\(w)x\(h)")
        }
    }

    func testWindowFrameFitsScreens() {
        let main = MixRect(x: 0, y: 25, w: 1440, h: 875)             // visible frame (menu bar excluded)
        let left = MixRect(x: -1280, y: 100, w: 1280, h: 700)         // a smaller display to the left
        // First open on the small left display: fits inside it, centered.
        let f = MixWindowFit.frame(saved: nil, screens: [main, left], preferred: 1)
        XCTAssertGreaterThanOrEqual(f.x, left.x)
        XCTAssertLessThanOrEqual(f.x + f.w, left.x + left.w)
        XCTAssertGreaterThanOrEqual(f.y, left.y)
        XCTAssertLessThanOrEqual(f.y + f.h, left.y + left.h)
        XCTAssertGreaterThan(f.h, 600)
        // A saved frame taller than the screen is shrunk to fit; one that was on a now-missing display moves back.
        let big = MixRect(x: -1220, y: 31, w: 1000, h: 936)
        let g = MixWindowFit.frame(saved: big, screens: [left], preferred: 0)
        XCTAssertLessThanOrEqual(g.y + g.h, left.y + left.h)
        XCTAssertGreaterThanOrEqual(g.y, left.y)
        let gone = MixWindowFit.frame(saved: big, screens: [main], preferred: 0)
        XCTAssertGreaterThanOrEqual(gone.x, main.x)
        XCTAssertLessThanOrEqual(gone.x + gone.w, main.x + main.w)
        // A saved frame that is already fine is kept as it was.
        let ok = MixRect(x: 100, y: 100, w: 800, h: 600)
        XCTAssertEqual(MixWindowFit.frame(saved: ok, screens: [main, left], preferred: 0), ok)
        // Tiny display: never below what fits.
        let tiny = MixRect(x: 0, y: 0, w: 500, h: 400)
        let h = MixWindowFit.frame(saved: nil, screens: [tiny], preferred: 0)
        XCTAssertLessThanOrEqual(h.w, 500)
        XCTAssertLessThanOrEqual(h.h, 400)
    }
}
