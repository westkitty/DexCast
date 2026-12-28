import XCTest
@testable import DexMirrorProtocol

final class PortraitTests: XCTestCase {
    private func pip() -> MixScene {
        var s = MixScene(); s.layout = .pip; s.slots[0] = "a"; s.slots[1] = "b"
        return s
    }

    func testWindowTurnsUprightAndBackInTheSameCorner() throws {
        var s = pip()
        let wide = try XCTUnwrap(MixEdit.pipRects(s).first)
        XCTAssertTrue(PipEditor.setPortrait(&s, inset: 0, true))
        let tall = try XCTUnwrap(MixEdit.pipRects(s).first)
        XCTAssertTrue(PipEditor.isPortrait(tall))
        XCTAssertEqual(tall.x + tall.w, wide.x + wide.w, accuracy: 0.002)
        XCTAssertEqual(tall.y + tall.h, wide.y + wide.h, accuracy: 0.002)
        XCTAssertFalse(PipEditor.setPortrait(&s, inset: 0, true))
        XCTAssertTrue(PipEditor.setPortrait(&s, inset: 0, false))
        let back = try XCTUnwrap(MixEdit.pipRects(s).first)
        XCTAssertEqual(back.w, wide.w, accuracy: 0.002)
        XCTAssertEqual(back.x, wide.x, accuracy: 0.002)
    }

    func testSizePresetsKeepAPortraitWindowPortrait() throws {
        for size in PipEditor.SizePreset.allCases {
            var s = pip()
            PipEditor.setPortrait(&s, inset: 0, true)
            XCTAssertTrue(PipEditor.applyPreset(&s, inset: 0, size))
            let r = try XCTUnwrap(MixEdit.pipRects(s).first)
            XCTAssertTrue(PipEditor.isPortrait(r))
            XCTAssertTrue(r.x >= 0 && r.y >= 0 && r.x + r.w <= 1.001 && r.y + r.h <= 1.001)
        }
    }

    func testUprightPictureIsNotCroppedInAWideTile() {
        let wide = MixRect(x: 0, y: 0, w: 1920, h: 1080), tall = MixRect(x: 0, y: 0, w: 300, h: 540)
        XCTAssertFalse(LookGeometry.cameraFills(sourceW: 1080, sourceH: 1920, in: wide))
        XCTAssertTrue(LookGeometry.cameraFills(sourceW: 1080, sourceH: 1920, in: tall))
        XCTAssertTrue(LookGeometry.cameraFills(sourceW: 1920, sourceH: 1080, in: wide))
    }
}
