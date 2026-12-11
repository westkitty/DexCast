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

final class MixPanelRound2Tests: XCTestCase {
    func testCameraStatusKinds() {
        XCTAssertEqual(CameraStatusKind.of("on"), .live)
        XCTAssertEqual(CameraStatusKind.of("Streaming 1920×1080 30 fps"), .live)
        XCTAssertEqual(CameraStatusKind.of("connecting…"), .waiting)
        XCTAssertEqual(CameraStatusKind.of("not started"), .waiting)
        XCTAssertEqual(CameraStatusKind.of("needs the pairing code shown on the phone/tablet"), .waiting)
        XCTAssertEqual(CameraStatusKind.of("camera permission is off (System Settings → …)"), .problem)
        XCTAssertEqual(CameraStatusKind.of("needs Screen Recording permission (System Settings)"), .problem)
        XCTAssertEqual(CameraStatusKind.of("couldn't open FaceTime HD Camera"), .problem)
        XCTAssertEqual(CameraStatusKind.of("stopped"), .problem)
    }

    func testLayoutKeysCoverAllTenLayoutsOnce() {
        let keys = MixLayout.allCases.indices.compactMap { MixPanel.layoutKey($0) }
        XCTAssertEqual(keys, ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"])
        XCTAssertEqual(Set(keys).count, MixLayout.allCases.count)
        XCTAssertNil(MixPanel.layoutKey(10))
    }

    func testTileStepWraps() {
        let tiles = [0, 3, 5]
        XCTAssertEqual(MixPanel.step(from: nil, through: tiles, by: 1), 0)
        XCTAssertEqual(MixPanel.step(from: nil, through: tiles, by: -1), 5)
        XCTAssertEqual(MixPanel.step(from: 0, through: tiles, by: 1), 3)
        XCTAssertEqual(MixPanel.step(from: 5, through: tiles, by: 1), 0)
        XCTAssertEqual(MixPanel.step(from: 0, through: tiles, by: -1), 5)
        XCTAssertEqual(MixPanel.step(from: 7, through: tiles, by: 1), 0, "a slot that's no longer shown starts over")
        XCTAssertNil(MixPanel.step(from: 0, through: [], by: 1))
    }
}

final class LookPanelLogicTests: XCTestCase {
    func testReadouts() {
        XCTAssertEqual(LookReadout.percent.text(-0.155), "-16 %")
        XCTAssertEqual(LookReadout.percent.text(1), "100 %")
        XCTAssertEqual(LookReadout.degrees.text(-45.4), "-45°")
        XCTAssertEqual(LookReadout.factor.text(1), "1.00")
        XCTAssertEqual(LookReadout.factor.text(2.345), "2.35")
    }

    func testResetCropLeavesTheRest() {
        var l = TileLook(); l.cropLeft = 0.2; l.cropBottom = 0.1; l.zoom = 2; l.brightness = 0.3
        l.resetCrop()
        XCTAssertFalse(l.hasCrop)
        XCTAssertEqual(l.zoom, 2); XCTAssertEqual(l.brightness, 0.3)
    }
}

final class DisplayFrameWireTests: XCTestCase {
    func testFrameIsOptionalOnTheWire() throws {
        let old = #"{"stream":1,"name":"LG","width":1920,"height":1080,"builtin":false}"#
        let d = try JSONDecoder().decode(ControlMessage.Display.self, from: Data(old.utf8))
        XCTAssertNil(d.frameX)
        let enc = String(decoding: try JSONEncoder().encode(d), as: UTF8.self)
        XCTAssertFalse(enc.contains("frame"), "older tablets see exactly the old fields")
        let withFrame = ControlMessage.Display(stream: 1, name: "LG", width: 1920, height: 1080, builtin: false,
                                               frameX: 1470, frameY: -200, frameW: 1920, frameH: 1080)
        let back = try JSONDecoder().decode(ControlMessage.Display.self, from: try JSONEncoder().encode(withFrame))
        XCTAssertEqual(back, withFrame)
        XCTAssertEqual(back.frameX, 1470)
    }
}
