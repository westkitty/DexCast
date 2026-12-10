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
        XCTAssertEqual(grid.reduce(0) { $0 + $1.w * $1.h }, W * H)      // tiles the frame exactly
        XCTAssertEqual(grid[3], MixRect(x: 960, y: 540, w: 960, h: 540))
        for l in MixLayout.allCases { XCTAssertEqual(MixGeometry.rects(l).count, l.slots) }
    }

    func testPipInsetSitsBottomRightInsideTheFrame() {
        let r = MixGeometry.rects(.pip)
        XCTAssertEqual(r[0], MixRect(x: 0, y: 0, w: 1920, h: 1080))
        let inset = r[1]
        XCTAssertEqual(inset.w, 576); XCTAssertEqual(inset.h, 324)
        XCTAssertLessThan(inset.x + inset.w, 1920); XCTAssertLessThan(inset.y + inset.h, 1080)
        XCTAssertGreaterThan(inset.midX, 960); XCTAssertGreaterThan(inset.midY, 540)
        XCTAssertEqual(inset.w / inset.h, 1920.0 / 1080.0, accuracy: 0.01)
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
        XCTAssertEqual(s.visible(), ["android:S21", "mac-cam:1", "screen", nil])
        s.layout = .pip
        XCTAssertEqual(s.visible().count, 2)
        XCTAssertEqual(s.usedSources, ["android:S21", "mac-cam:1", "screen"])
        s.program = 7
        s.layout = .single
        XCTAssertEqual(s.visible(), [nil])                           // out-of-range program shows black, no crash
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
