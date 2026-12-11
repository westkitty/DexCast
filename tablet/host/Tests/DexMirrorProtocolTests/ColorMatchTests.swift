import XCTest
@testable import DexMirrorProtocol

final class ColorMatchTests: XCTestCase {
    func testDarkCoolCameraAndBrightWarmCamera() {
        let dark = FrameColorStats(meanLuma: 0.22, stdLuma: 0.15, rGain: 0.91, bGain: 1.1)
        let warm = FrameColorStats(meanLuma: 0.53, stdLuma: 0.15, rGain: 1.09, bGain: 0.88)
        var look = TileLook()
        look.zoom = 2
        let brighter = ColorMatch.solve(target: dark, reference: warm, look: look)
        XCTAssertGreaterThan(brighter.brightness, 0)
        XCTAssertGreaterThan(brighter.warmth, 0)
        XCTAssertEqual(brighter.zoom, 2)
        let darker = ColorMatch.solve(target: warm, reference: dark)
        XCTAssertLessThan(darker.brightness, 0)
        XCTAssertLessThan(darker.warmth, 0)
    }

    func testContrastClampsAndSolidColorStaysStable() {
        let flat = FrameColorStats(meanLuma: 0.5, stdLuma: 0, rGain: 1, bGain: 1)
        let high = FrameColorStats(meanLuma: 0.5, stdLuma: 0.4, rGain: 1, bGain: 1)
        let low = FrameColorStats(meanLuma: 0.5, stdLuma: 0.05, rGain: 1, bGain: 1)
        XCTAssertEqual(ColorMatch.solve(target: flat, reference: high).contrast, 1)
        XCTAssertEqual(ColorMatch.solve(target: low, reference: high).contrast, 1.8)
        XCTAssertEqual(ColorMatch.solve(target: high, reference: low).contrast, 0.55)
    }
}
