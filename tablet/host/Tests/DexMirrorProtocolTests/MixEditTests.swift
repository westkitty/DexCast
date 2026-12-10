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
}
