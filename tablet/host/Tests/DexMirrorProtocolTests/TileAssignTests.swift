import XCTest
@testable import DexMirrorProtocol

final class TileAssignTests: XCTestCase {
    func scene(_ layout: MixLayout, _ slots: [String?]) -> MixScene {
        var s = MixScene(); s.layout = layout
        for (i, v) in slots.enumerated() { s.slots[i] = v }
        return s
    }

    func testTilesMatchVisibleSlots() {
        let s = scene(.grid, ["a", nil, "b", "c"])
        let t = TileAssign.tiles(s)
        XCTAssertEqual(t.map { $0.slot }, s.visibleSlots())
        XCTAssertEqual(t.map { $0.slot }, [0, 2, 3])
        XCTAssertEqual(t.count, s.tiles().count)
    }

    func testPipInsetWinsOverMain() {
        let s = scene(.pip, ["a", "b"])
        let tiles = TileAssign.tiles(s)
        let inset = tiles[1].rect
        XCTAssertEqual(TileAssign.tile(at: inset.x + inset.w / 2, y: inset.y + inset.h / 2, in: s)?.slot, tiles[1].slot)
        XCTAssertEqual(TileAssign.tile(at: 0.3, y: 0.3, in: s)?.slot, tiles[0].slot)
        XCTAssertNil(TileAssign.tile(at: -0.1, y: 0.5, in: s))
        XCTAssertNil(TileAssign.tile(at: 0.5, y: 1.2, in: s))
    }

    func testSplitAndDiagonalSides() {
        var s = scene(.sideBySide, ["a", "b"])
        MixEdit.drag(&s, .splitX, x: 0.3, y: 0.5)
        XCTAssertEqual(TileAssign.tile(at: 0.2, y: 0.5, in: s)?.slot, 0)
        XCTAssertEqual(TileAssign.tile(at: 0.4, y: 0.5, in: s)?.slot, 1)
        let d = scene(.diagonal, ["a", "b"])
        XCTAssertEqual(TileAssign.tile(at: 0.1, y: 0.9, in: d)?.clip, .diagonalA)
        XCTAssertEqual(TileAssign.tile(at: 0.9, y: 0.1, in: d)?.clip, .diagonalB)
    }

    func testTileThroughLetterboxedView() {
        let s = scene(.sideBySide, ["a", "b"])
        for (w, h) in [(960.0, 540.0), (1600.0, 540.0), (500.0, 400.0)] {
            let m = MixViewMap(width: w, height: h)
            let l = m.point(x: 0.25, y: 0.5), r = m.point(x: 0.75, y: 0.5)
            XCTAssertEqual(TileAssign.tile(at: m.normalized(x: Double(l.x), y: Double(l.y)).x, y: 0.5, in: s)?.slot, 0, "\(w)x\(h)")
            XCTAssertEqual(TileAssign.tile(at: m.normalized(x: Double(r.x), y: Double(r.y)).x, y: 0.5, in: s)?.slot, 1, "\(w)x\(h)")
            let bar = m.normalized(x: 1, y: 1)
            if m.fitted.x > 5 || m.fitted.y > 5 { XCTAssertNil(TileAssign.tile(at: bar.x, y: bar.y, in: s)) }
        }
    }

    func testAssignSwapsInsteadOfDuplicating() {
        var s = scene(.grid, ["phone", "tablet", "mac"])
        TileAssign.assign(&s, slot: 2, source: "phone")           // phone is in slot 0
        XCTAssertEqual(s.slots[2], "phone")
        XCTAssertEqual(s.slots[0], "mac")                         // swapped
        XCTAssertEqual(s.slots.compactMap { $0 }.filter { $0 == "phone" }.count, 1)
        TileAssign.assign(&s, slot: 1, source: "new")
        XCTAssertEqual(s.slots[1], "new")
        XCTAssertEqual(s.slots[0], "mac")
    }

    func testEmptyTileStaysAndGetsASource() {
        var s = scene(.grid, ["a", "b"])
        XCTAssertEqual(s.visibleSlots(), [0, 1])
        TileAssign.assign(&s, slot: 1, source: nil)               // "Empty / remove"
        XCTAssertEqual(s.visibleSlots(), [0, 1])                  // the tile stays on screen (black)
        XCTAssertNil(s.slots[1])
        TileAssign.assign(&s, slot: 1, source: "c")
        XCTAssertEqual(s.visibleSlots(), [0, 1])
        XCTAssertEqual(s.slots[1], "c")
        XCTAssertNil(s.emptyTiles)
    }

    func testAddEmptyTileRespectsRoom() {
        var s = scene(.grid, ["a"])
        XCTAssertEqual(TileAssign.addEmptyTile(&s), 1)
        XCTAssertEqual(s.visibleSlots(), [0, 1])
        var single = scene(.single, ["a"])
        XCTAssertNil(TileAssign.addEmptyTile(&single))
        var full = scene(.sideBySide, ["a", "b"])
        XCTAssertNil(TileAssign.addEmptyTile(&full))
    }

    func testSavedSceneRoundTripAndOldScene() throws {
        var s = scene(.grid, ["a", "b"])
        TileAssign.assign(&s, slot: 1, source: nil)
        let back = try JSONDecoder().decode(MixScene.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.emptyTiles, [1])
        XCTAssertEqual(back.visibleSlots(), [0, 1])
        let old = #"{"layout":"pip","slots":["a","b",null,null],"program":0,"transition":"fade","corner":"topLeft"}"#
        let o = try JSONDecoder().decode(MixScene.self, from: Data(old.utf8))
        XCTAssertNil(o.emptyTiles)
        XCTAssertEqual(o.visibleSlots(), [0, 1])
    }

    func testMakeMain() {
        var s = scene(.pip, ["a", "b", "c"])
        TileAssign.makeMain(&s, slot: 2)
        XCTAssertEqual(s.program, 2)
        XCTAssertEqual(s.visibleSlots().first, 2)
    }

    func testButtonPositionsInsideTiles() {
        let s = scene(.pip, ["a", "b", "c"])
        for ref in TileAssign.tiles(s) where ref.clip == .rect {
            let b = TileAssign.button(ref, in: s)
            XCTAssertTrue(b.x > ref.rect.x && b.x < ref.rect.x + ref.rect.w)
            XCTAssertTrue(b.y > ref.rect.y && b.y < ref.rect.y + ref.rect.h)
        }
        let d = scene(.diagonal, ["a", "b"])
        let refs = TileAssign.tiles(d)
        let ba = TileAssign.button(refs[0], in: d), bb = TileAssign.button(refs[1], in: d)
        XCTAssertLessThan(ba.x, bb.x)
    }
}
