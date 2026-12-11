import XCTest
@testable import DexMirrorProtocol

final class TileLookTests: XCTestCase {
    let full = MixRect(x: 0, y: 0, w: 1920, h: 1080)

    func testDefaultPlacementMatchesFill() {
        let p = LookGeometry.placement(sourceW: 1280, sourceH: 720, in: full, look: TileLook(), mode: .fill)
        XCTAssertEqual(p.x, 0, accuracy: 0.001); XCTAssertEqual(p.y, 0, accuracy: 0.001)
        XCTAssertEqual(p.drawnW, 1920, accuracy: 0.001); XCTAssertEqual(p.drawnH, 1080, accuracy: 0.001)
        let fit = LookGeometry.placement(sourceW: 1024, sourceH: 768, in: full, look: TileLook(), mode: .fit)
        XCTAssertEqual(fit.drawnW, 1440, accuracy: 0.001); XCTAssertEqual(fit.x, 240, accuracy: 0.001)
    }

    func testZoomAndPullOut() {
        var l = TileLook(); l.zoom = 2
        let p = LookGeometry.placement(sourceW: 1280, sourceH: 720, in: full, look: l, mode: .fill)
        XCTAssertEqual(p.drawnW, 3840, accuracy: 0.001); XCTAssertEqual(p.x, -960, accuracy: 0.001)
        l.zoom = 0.5
        let o = LookGeometry.placement(sourceW: 1280, sourceH: 720, in: full, look: l, mode: .fill)
        XCTAssertEqual(o.drawnW, 960, accuracy: 0.001); XCTAssertEqual(o.x, 480, accuracy: 0.001)
    }

    func testRotationSwapsContentSizeAndStretch() {
        var l = TileLook(); l.rotation = 90
        let c = LookGeometry.contentSize(sourceW: 1280, sourceH: 720, look: l)
        XCTAssertEqual(c.w, 720); XCTAssertEqual(c.h, 1280)
        l.rotation = 0; l.fit = .stretch
        let p = LookGeometry.placement(sourceW: 800, sourceH: 600, in: full, look: l, mode: .stretch)
        XCTAssertEqual(p.drawnW, 1920, accuracy: 0.001); XCTAssertEqual(p.drawnH, 1080, accuracy: 0.001)
    }

    func testZoomKeepsPointUnderPointer() {
        var l = TileLook()
        let px = 1400.0, py = 300.0
        let before = LookGeometry.placement(sourceW: 1280, sourceH: 720, in: full, look: l, mode: .fill)
        let qx = (px - before.x) / before.scaleX, qy = (py - before.y) / before.scaleY
        LookGeometry.zoom(&l, factor: 1.5, at: px, py, sourceW: 1280, sourceH: 720, in: full, mode: .fill)
        XCTAssertEqual(l.zoom, 1.5, accuracy: 1e-9)
        let after = LookGeometry.placement(sourceW: 1280, sourceH: 720, in: full, look: l, mode: .fill)
        XCTAssertEqual(after.x + qx * after.scaleX, px, accuracy: 0.01)
        XCTAssertEqual(after.y + qy * after.scaleY, py, accuracy: 0.01)
    }

    func testZoomLimitsAndPanClamp() {
        var l = TileLook()
        LookGeometry.zoom(&l, factor: 100, at: 960, 540, sourceW: 1280, sourceH: 720, in: full, mode: .fill)
        XCTAssertEqual(l.zoom, TileLook.maxZoom)
        LookGeometry.zoom(&l, factor: 0.0001, at: 960, 540, sourceW: 1280, sourceH: 720, in: full, mode: .fill)
        XCTAssertEqual(l.zoom, TileLook.minZoom)
        var p = TileLook()
        LookGeometry.pan(&p, dx: 100000, dy: 0, sourceW: 1280, sourceH: 720, in: full, mode: .fill)
        XCTAssertLessThan(p.panX, 1.0)
        XCTAssertGreaterThan(p.panX, 0.3)
    }

    func testSceneRoundTripAndOldScenes() throws {
        var s = MixScene(); s.slots[0] = "a"; s.layout = .sideBySide
        var l = TileLook(); l.zoom = 1.8; l.panX = 0.1; l.saturation = 0; l.rotation = 270; l.flipH = true
        s.setLook(0, l)
        let d = try JSONEncoder().encode(s)
        let back = try JSONDecoder().decode(MixScene.self, from: d)
        XCTAssertEqual(back, s)
        let old = #"{"layout":"pip","slots":["a","b"],"program":0,"transition":"fade","corner":"bottom-right"}"#
        let o = try JSONDecoder().decode(MixScene.self, from: Data(old.utf8))
        XCTAssertNil(o.looks); XCTAssertEqual(o.look(1), TileLook()); XCTAssertEqual(o.layout, .pip)
        var r = s; r.setLook(0, TileLook())
        XCTAssertNil(r.looks)
    }

    func testBrokenLookValuesFallBack() throws {
        let j = #"{"zoom":"big","brightness":5,"gamma":0,"rotation":45,"fit":"weird"}"#
        let l = try JSONDecoder().decode(TileLook.self, from: Data(j.utf8))
        XCTAssertEqual(l.zoom, 1); XCTAssertEqual(l.brightness, 1); XCTAssertEqual(l.gamma, 0.25)
        XCTAssertEqual(l.rotation, 0); XCTAssertEqual(l.fit, .scene)
    }

    func testModeChoice() {
        var l = TileLook()
        XCTAssertEqual(LookGeometry.mode(l, framing: nil, sourcePrefersFill: true), .fill)
        XCTAssertEqual(LookGeometry.mode(l, framing: .fit, sourcePrefersFill: true), .fit)
        l.fit = .stretch
        XCTAssertEqual(LookGeometry.mode(l, framing: .fit, sourcePrefersFill: true), .stretch)
    }
}
