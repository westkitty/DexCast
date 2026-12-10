import XCTest
@testable import DexMirrorProtocol

/// v8 Webcam Mixer: layout math, scene rules, output choice, camera commands, per-device trust.
final class MixerTests: XCTestCase {
    func testViewTabletFeedsZoomOnlyForCameraStreams() {
        XCTAssertTrue(CameraFeed.isCameraStream("SM-X910 camera"))      // Tab S9 Ultra, DexCast → Camera
        XCTAssertTrue(CameraFeed.isCameraStream("SM-G996U Camera"))
        XCTAssertFalse(CameraFeed.isCameraStream("SM-X910"))             // a shared screen
        XCTAssertFalse(CameraFeed.isCameraStream("Galaxy Tab"))
        XCTAssertFalse(CameraFeed.isCameraStream("camera roll viewer"))
    }

    func testSinkReconnectsOnlyAfterAStall() {
        var r = SinkHealth.check(queueFull: false, fullSince: nil, now: 10)
        XCTAssertNil(r.fullSince); XCTAssertFalse(r.reconnect)
        r = SinkHealth.check(queueFull: true, fullSince: nil, now: 10)          // first full queue: just note it
        XCTAssertEqual(r.fullSince, 10); XCTAssertFalse(r.reconnect)
        r = SinkHealth.check(queueFull: true, fullSince: 10, now: 11)            // a hiccup is fine
        XCTAssertFalse(r.reconnect)
        r = SinkHealth.check(queueFull: true, fullSince: 10, now: 12.1)          // stuck for 2 s: reconnect
        XCTAssertTrue(r.reconnect)
        r = SinkHealth.check(queueFull: false, fullSince: 10, now: 12.1)         // drained again: reset
        XCTAssertNil(r.fullSince); XCTAssertFalse(r.reconnect)
    }

    func testLayoutsCoverTheFrameWithoutOverlap() {
        let W = 1920.0, H = 1080.0
        XCTAssertEqual(MixGeometry.rects(.single), [MixRect(x: 0, y: 0, w: W, h: H)])
        let sbs = MixGeometry.rects(.sideBySide)
        XCTAssertEqual(sbs.count, 2)
        XCTAssertEqual(sbs[0].w + sbs[1].w, W)
        XCTAssertEqual(sbs[1].x, sbs[0].w)
        let grid = MixGeometry.rects(.grid)
        XCTAssertEqual(grid.count, 4)
        XCTAssertEqual(grid[3], MixRect(x: 960, y: 540, w: 960, h: 540))
        for l in MixLayout.allCases { XCTAssertEqual(MixGeometry.rects(l).count, l.slots, l.rawValue) }
        // Tiling layouts cover the frame exactly, at every source count.
        for l in [MixLayout.sideBySide, .stacked, .grid, .grid3, .bigStrip, .sidebar] {
            for n in 1...l.slots {
                let tiles = MixGeometry.tiles(l, count: n)
                XCTAssertEqual(tiles.count, n, "\(l.rawValue) n=\(n)")
                let area = tiles.reduce(0) { $0 + $1.rect.w * $1.rect.h }
                let fullRows = l == .grid || l == .grid3 ? (n == 1 || n == 4 || n == 9 || n == 2 || n == 6) : true
                if fullRows { XCTAssertEqual(area, W * H, accuracy: 1, "\(l.rawValue) n=\(n)") }
                else { XCTAssertLessThanOrEqual(area, W * H) }   // a short last row is centred, gaps at its sides
                for t in tiles {
                    XCTAssertGreaterThanOrEqual(t.rect.x, 0); XCTAssertGreaterThanOrEqual(t.rect.y, 0)
                    XCTAssertLessThanOrEqual(t.rect.x + t.rect.w, W + 0.5); XCTAssertLessThanOrEqual(t.rect.y + t.rect.h, H + 0.5)
                }
            }
        }
    }

    func testTenLayoutsEachShowTwoCamerasAtOnce() {
        XCTAssertEqual(MixLayout.allCases.count, 10)
        for l in MixLayout.allCases where l != .single {
            var s = MixScene(); s.layout = l
            s.add("android:SM-X910"); s.add("android:SM-G996U")
            XCTAssertEqual(s.visible(), ["android:SM-X910", "android:SM-G996U"], l.rawValue)
            let tiles = s.tiles()
            XCTAssertEqual(tiles.count, 2, l.rawValue)
            let a = MixGeometry.probe(tiles, 0), b = MixGeometry.probe(tiles, 1)
            XCTAssertNotNil(a, l.rawValue); XCTAssertNotNil(b, l.rawValue)
            XCTAssertFalse(a! == b!, l.rawValue)
        }
    }

    func testLayoutsAdaptToTheNumberOfSources() {
        XCTAssertEqual(MixGeometry.tiles(.grid3, count: 5).count, 5)
        XCTAssertEqual(MixGeometry.tiles(.grid3, count: 12).count, 9)          // capped
        XCTAssertEqual(MixGeometry.tiles(.sideBySide, count: 1), [MixTile(MixRect(x: 0, y: 0, w: 1920, h: 1080))])
        XCTAssertEqual(MixGeometry.tiles(.spotlight, count: 4).count, 4)
        XCTAssertEqual(MixGeometry.tiles(.grid, count: 0), [])
        var s = MixScene(); s.layout = .grid
        s.slots[0] = "a"; s.slots[5] = "b"                                       // gaps between slots don't leave holes
        XCTAssertEqual(s.visible(), ["a", "b"])
        XCTAssertEqual(s.tiles().count, 2)
    }

    func testPipCornerAndDiagonal() {
        for c in PipCorner.allCases {
            let t = MixGeometry.tiles(.pip, count: 2, corner: c)
            let inset = t[1].rect
            let left = c == .topLeft || c == .bottomLeft, top = c == .topLeft || c == .topRight
            XCTAssertEqual(inset.midX < 960, left, c.rawValue)
            XCTAssertEqual(inset.midY < 540, top, c.rawValue)
        }
        let d = MixGeometry.tiles(.diagonal, count: 2)
        XCTAssertEqual(d.map { $0.clip }, [.diagonalA, .diagonalB])
        XCTAssertTrue(MixGeometry.onDiagonalA(x: 384, y: 540))
        XCTAssertFalse(MixGeometry.onDiagonalA(x: 1536, y: 540))
    }

    /// The 0.8.3.2 bug: adding the second Android camera replaced the first in slot A (and the scene
    /// stayed on Single), so Zoom showed only one camera.
    func testAddingASecondCameraKeepsTheFirstAndShowsBoth() {
        var s = MixScene()
        XCTAssertEqual(s.add("android:DexCast SM-G996U"), 0)
        XCTAssertEqual(s.layout, .single)
        XCTAssertEqual(s.add("android:DexCast SM-X910"), 1)
        XCTAssertEqual(s.slots[0], "android:DexCast SM-G996U")
        XCTAssertEqual(s.layout, .sideBySide)
        XCTAssertEqual(s.visible().count, 2)
        XCTAssertEqual(s.add("android:DexCast SM-X910"), 1)                  // adding again is a no-op
        s.layout = .grid; XCTAssertEqual(s.add("mac-cam:1"), 2); XCTAssertEqual(s.layout, .grid)   // chosen layout kept
    }

    func testOldSavedScenesStillLoadAndNewOnesRoundTrip() throws {
        let old = #"{"layout":"2x2","slots":["android:S21",null,"screen",null],"program":0,"transition":"cut"}"#
        let s = try JSONDecoder().decode(MixScene.self, from: Data(old.utf8))
        XCTAssertEqual(s.layout, .grid); XCTAssertEqual(s.slots.count, 9); XCTAssertEqual(s.slots[2], "screen")
        XCTAssertEqual(s.corner, .bottomRight)
        var n = s; n.layout = .spotlight; n.corner = .topLeft; n.framing = [0: .fit]
        let back = try JSONDecoder().decode(MixScene.self, from: JSONEncoder().encode(n))
        XCTAssertEqual(back, n)
        XCTAssertFalse(back.fills(slot: 0, sourcePrefersFill: true))
        XCTAssertTrue(back.fills(slot: 2, sourcePrefersFill: true))
        let junk = try JSONDecoder().decode(MixScene.self, from: Data(#"{"layout":"hexagon"}"#.utf8))
        XCTAssertEqual(junk.layout, .single)
    }

    func testFitAndFill() {
        let box = MixRect(x: 0, y: 0, w: 960, h: 1080)
        let fit = MixGeometry.fit(sourceW: 1920, sourceH: 1080, in: box)    // screen: bars top and bottom
        XCTAssertEqual(fit.w, 960); XCTAssertEqual(fit.h, 540); XCTAssertEqual(fit.y, 270)
        let fill = MixGeometry.fill(sourceW: 1920, sourceH: 1080, in: box)  // camera: covers, sides cropped
        XCTAssertEqual(fill.h, 1080); XCTAssertEqual(fill.w, 1920); XCTAssertEqual(fill.x, -480)
        // Portrait phone video into a 16:9 frame
        let p = MixGeometry.fill(sourceW: 1080, sourceH: 1920, in: MixRect(x: 0, y: 0, w: 1920, h: 1080))
        XCTAssertEqual(p.w, 1920); XCTAssertGreaterThan(p.h, 1080)
    }

    func testFadeProgressIsSmoothAndClamped() {
        XCTAssertEqual(MixGeometry.fadeProgress(elapsed: -1), 0)
        XCTAssertEqual(MixGeometry.fadeProgress(elapsed: 0), 0)
        XCTAssertEqual(MixGeometry.fadeProgress(elapsed: 0.25, duration: 0.5), 0.5, accuracy: 1e-9)
        XCTAssertEqual(MixGeometry.fadeProgress(elapsed: 9), 1)
        XCTAssertEqual(MixGeometry.fadeProgress(elapsed: 0.1, duration: 0), 1)
    }

    func testSceneVisibleSlotsAndFadeRule() {
        var s = MixScene()
        s.slots = ["android:S21", "mac-cam:1", "screen", nil]
        XCTAssertEqual(s.visible(), ["android:S21"])
        var next = s; next.program = 1
        XCTAssertEqual(next.visible(), ["mac-cam:1"])
        XCTAssertTrue(s.shouldFade(to: next))
        next.transition = .cut
        XCTAssertFalse(s.shouldFade(to: next))                     // the new scene's setting decides
        XCTAssertFalse(s.shouldFade(to: s))                         // nothing changed: no fade
        s.layout = .grid
        XCTAssertEqual(s.visible(), ["android:S21", "mac-cam:1", "screen"])
        s.layout = .pip; s.program = 1
        XCTAssertEqual(s.visible(), ["mac-cam:1", "android:S21", "screen"])   // main first
        XCTAssertEqual(s.usedSources, ["android:S21", "mac-cam:1", "screen"])
        s.program = 7
        s.layout = .single
        XCTAssertEqual(s.visible(), [])                              // empty/out-of-range main shows black, no crash
    }

    func testVirtualCameraChoicePrefersOurOwnThenOBS() {
        XCTAssertEqual(VirtualCameraChoice.pick(["FaceTime HD Camera", "OBS Virtual Camera"]), "OBS Virtual Camera")
        XCTAssertEqual(VirtualCameraChoice.pick(["OBS Virtual Camera", "DexCast Camera"]), "DexCast Camera")
        XCTAssertNil(VirtualCameraChoice.pick(["FaceTime HD Camera"]))
        XCTAssertTrue(VirtualCameraChoice.isVirtual("OBS Virtual Camera"))
        XCTAssertTrue(VirtualCameraChoice.isVirtual("NDI Virtual Camera"))
        XCTAssertFalse(VirtualCameraChoice.isVirtual("FaceTime HD Camera"))
    }

    func testCameraCommandMatchesTheAndroidParser() throws {
        let d = try XCTUnwrap(CameraCommand.json(facing: "flip"))
        XCTAssertEqual(String(data: d, encoding: .utf8), #"{"facing":"flip","type":"camera"}"#)
        XCTAssertNil(CameraCommand.json(facing: "up"))
        let f = try XCTUnwrap(CameraCommand.framed(facing: "front"))
        var deframer = StreamDeframer(width: .u32)
        let msgs = try deframer.push(f)
        XCTAssertEqual(msgs.count, 1)
        let o = try XCTUnwrap(JSONSerialization.jsonObject(with: msgs[0]) as? [String: String])
        XCTAssertEqual(o, ["type": "camera", "facing": "front"])
    }

    func testPerDeviceTrustFilesDoNotTouchTheViewTabletToken() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-mixer-\(UUID().uuidString)")
        let previous = ViewerTrustFile.url
        ViewerTrustFile.url = dir.appendingPathComponent("viewer-trust.json")
        defer { ViewerTrustFile.url = previous; try? FileManager.default.removeItem(at: dir) }
        let tablet = String(repeating: "a", count: 64), phone = String(repeating: "b", count: 64)
        ViewerTrustFile.remember(token: tablet, bonjour: "DexCast SM-X910")
        let phoneFile = dir.appendingPathComponent(CameraTrust.fileName(forDevice: "DexCast SM-G996B"))
        ViewerTrustFile.remember(token: phone, bonjour: "DexCast SM-G996B", at: phoneFile)
        XCTAssertEqual(ViewerTrustFile.load()?.token, tablet)
        XCTAssertEqual(ViewerTrustFile.load(at: phoneFile)?.token, phone)
        XCTAssertEqual(CameraTrust.fileName(forDevice: "DexCast SM/G996B"), "camera-trust-DexCast_SM_G996B.json")
    }
}
