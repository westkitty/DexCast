import XCTest
@testable import DexMirrorProtocol

/// 0.9.2: the mixer preview's picture layers (MixerApp.layoutPicture) follow MixViewMap.layerFrames.
final class PreviewLayoutTests: XCTestCase {
    private func eq(_ a: MixRect, _ b: MixRect, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.x, b.x, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(a.y, b.y, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(a.w, b.w, accuracy: 1e-9, file: file, line: line)
        XCTAssertEqual(a.h, b.h, accuracy: 1e-9, file: file, line: line)
    }

    func testExact16by9FillsTheView() {
        let f = MixViewMap(width: 1600, height: 900).layerFrames(flipped: false)
        eq(f.clip, MixRect(x: 0, y: 0, w: 1600, h: 900))
        eq(f.picture, MixRect(x: 0, y: 0, w: 1600, h: 900))
    }

    func testLetterboxedPictureIsCenteredInBothOrigins() {
        let m = MixViewMap(width: 1000, height: 800)          // picture 1000 x 562.5, bars 118.75 top and bottom
        for flipped in [false, true] {
            let f = m.layerFrames(flipped: flipped)
            eq(f.clip, MixRect(x: 0, y: 118.75, w: 1000, h: 562.5))
            eq(f.picture, MixRect(x: 0, y: 0, w: 1000, h: 562.5))
        }
        let p = MixViewMap(width: 1600, height: 600).layerFrames(flipped: false)   // pillarbox
        eq(p.clip, MixRect(x: (1600 - 600 * 16.0 / 9) / 2, y: 0, w: 600 * 16.0 / 9, h: 600))
    }

    func testMagnifiedTopLeftQuarterShowsTheTopOfThePicture() {
        let m = MixViewMap(width: 1000, height: 800, zoom: EditorZoom(level: 2, center: (0.25, 0.25)))
        let up = m.layerFrames(flipped: false)
        eq(up.clip, MixRect(x: 0, y: 118.75, w: 1000, h: 562.5))
        // Bottom-up layer: the picture's top edge (y + h) sits at the clip's top edge (562.5).
        eq(up.picture, MixRect(x: 0, y: -562.5, w: 2000, h: 1125))
        let down = m.layerFrames(flipped: true)
        eq(down.picture, MixRect(x: 0, y: 0, w: 2000, h: 1125))
    }

    func testUnlaidOutViewGivesATinyPicture() {
        // Why layoutPicture must measure a laid-out preview (and skip a zero one): 0 x 0 maps to a 1-point picture.
        let f = MixViewMap(width: 0, height: 0).layerFrames(flipped: false)
        XCTAssertLessThanOrEqual(f.picture.w, 1)
        XCTAssertLessThan(f.picture.h, 1)
    }
}
