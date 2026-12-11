import XCTest
@testable import DexMirrorProtocol

final class MixPanelTests: XCTestCase {
    func testOneFramingListReadsBothStoredFields() {
        var l = TileLook()
        XCTAssertEqual(TileFramingChoice.current(look: l, framing: nil), .auto)
        XCTAssertEqual(TileFramingChoice.current(look: l, framing: .fit), .fit)
        l.fit = .stretch
        XCTAssertEqual(TileFramingChoice.current(look: l, framing: .fit), .stretch)
        l.fit = .fill
        XCTAssertEqual(TileFramingChoice.current(look: l, framing: .fit), .fill, "the feed's own fit wins, like LookGeometry.mode")
    }

    func testApplyingAChoiceMatchesTheRenderedMode() {
        var s = MixScene()
        var l = TileLook(); l.fit = .stretch; l.zoom = 1.5
        s.setLook(1, l)
        for c in TileFramingChoice.allCases {
            c.apply(to: &s, slot: 1)
            XCTAssertEqual(TileFramingChoice.current(look: s.look(1), framing: s.framing[1]), c)
            XCTAssertEqual(s.look(1).zoom, 1.5, accuracy: 1e-9, "framing never resets zoom")
        }
        TileFramingChoice.fit.apply(to: &s, slot: 1)
        XCTAssertEqual(LookGeometry.mode(s.look(1), framing: s.framing[1], sourcePrefersFill: true), .fit)
        TileFramingChoice.auto.apply(to: &s, slot: 1)
        XCTAssertNil(s.framing[1])
        XCTAssertEqual(LookGeometry.mode(s.look(1), framing: s.framing[1], sourcePrefersFill: true), .fill)
    }

    func testRowsFollowTheFilledSlots() {
        var s: [String?] = Array(repeating: nil, count: 9)
        XCTAssertEqual(MixPanel.visibleRows(s), 1)
        s[0] = "a"; s[1] = "b"
        XCTAssertEqual(MixPanel.visibleRows(s), 1)
        s[2] = "c"
        XCTAssertEqual(MixPanel.visibleRows(s), 2, "row A–C full: show D–F to add one")
        s = Array(repeating: nil, count: 9); s[0] = "a"; s[3] = "tablet"
        XCTAssertEqual(MixPanel.visibleRows(s), 2, "a camera in D keeps its row")
        s[8] = "screen"
        XCTAssertEqual(MixPanel.visibleRows(s), 3)
        XCTAssertEqual(MixPanel.visibleRows(Array(repeating: "x", count: 9)), 3)
    }

    func testPairCodeAcceptsSpacesAndDashes() {
        XCTAssertEqual(MixPanel.pairCode("123456"), "123456")
        XCTAssertEqual(MixPanel.pairCode(" 123 456 "), "123456")
        XCTAssertEqual(MixPanel.pairCode("123-456"), "123456")
        XCTAssertNil(MixPanel.pairCode("12345"))
        XCTAssertNil(MixPanel.pairCode("12a456"))
        XCTAssertNil(MixPanel.pairCode("١٢٣٤٥٦"), "only plain 0-9")
    }
}
