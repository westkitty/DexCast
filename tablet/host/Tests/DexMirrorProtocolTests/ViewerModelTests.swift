import XCTest
@testable import DexMirrorProtocol

final class ViewerModelTests: XCTestCase {
    func testViewOnlySendsNothing() {
        var g = ViewerInputGate(controlling: false)
        XCTAssertNil(g.filter(.pointer(action: .down, x: 0.5, y: 0.5)))
        XCTAssertNil(g.filter(.key("home")))
        XCTAssertNil(g.filter(.text("a")))
        XCTAssertEqual(g.label, "View only")
    }

    func testLeavingControlReleasesHeldPointer() {
        var g = ViewerInputGate()
        XCTAssertNotNil(g.filter(.pointer(action: .down, x: 0.1, y: 0.2)))
        _ = g.filter(.pointer(action: .move, x: 0.3, y: 0.4))
        let r = g.setControlling(false)
        XCTAssertEqual(r, [.pointer(action: .up, x: 0.3, y: 0.4)])
        XCTAssertFalse(g.controlling)
        XCTAssertEqual(g.setControlling(false), [])
        XCTAssertEqual(g.setControlling(true), [])
        _ = g.filter(.pointer(action: .down, x: 0.1, y: 0.1)); _ = g.filter(.pointer(action: .up, x: 0.1, y: 0.1))
        XCTAssertEqual(g.setControlling(false), [], "nothing held, nothing to release")
    }

    func testClipboardPolicyDirections() {
        XCTAssertTrue(ClipboardPolicy.both.sends && ClipboardPolicy.both.receives)
        XCTAssertTrue(ClipboardPolicy.macToDevice.sends && !ClipboardPolicy.macToDevice.receives)
        XCTAssertTrue(!ClipboardPolicy.deviceToMac.sends && ClipboardPolicy.deviceToMac.receives)
        XCTAssertTrue(!ClipboardPolicy.off.sends && !ClipboardPolicy.off.receives)
    }

    func testNewDeviceStartsOffAndChoicesPersist() throws {
        var p = ClipboardPolicies()
        p.legacyDefault = .both
        p.knownDevices = ["10.0.0.5"]
        XCTAssertEqual(p.policy(for: "new-tablet"), .off, "no silent enabling on a new device")
        XCTAssertEqual(p.policy(for: "10.0.0.5"), .both, "an older deliberate setting is kept for that device")
        p.set(.deviceToMac, for: "new-tablet")
        let back = try JSONDecoder().decode(ClipboardPolicies.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.policy(for: "new-tablet"), .deviceToMac, "survives reconnects and relaunch")
    }

    func testClipboardEchoLoopIsBroken() {
        var e = ClipboardEcho()
        XCTAssertTrue(e.shouldApply("from tablet"))
        XCTAssertFalse(e.shouldSend("from tablet"), "don't send it straight back")
        XCTAssertTrue(e.shouldSend("typed on mac"))
        XCTAssertFalse(e.shouldApply("typed on mac"), "device echo is ignored")
        XCTAssertTrue(e.shouldSend("something new"))
    }

    func testTransferQueueStatesCancelRetry() {
        var q = TransferQueue(limit: 3)
        let src = URL(fileURLWithPath: "/tmp/a.pdf")
        q.add(.init(id: "1", name: "a.pdf", direction: .toDevice, size: 100, source: src))
        q.update("1") { $0.state = .sending; $0.done = 50 }
        XCTAssertEqual(q.item("1")?.progress, 0.5)
        XCTAssertNil(q.retrySource("1"), "can't retry a running transfer")
        XCTAssertTrue(q.cancel("1"))
        XCTAssertFalse(q.cancel("1"), "already finished")
        XCTAssertEqual(q.retrySource("1"), src)
        q.add(.init(id: "2", name: "b", direction: .fromDevice, size: 0))
        q.update("2") { $0.state = .failed("checksum") }
        XCTAssertNil(q.retrySource("2"), "received files are re-sent from the device, not the Mac")
        XCTAssertEqual(q.active, 0)
        q.add(.init(id: "3", name: "c", direction: .toDevice, size: 1))
        q.add(.init(id: "4", name: "d", direction: .toDevice, size: 1))
        XCTAssertEqual(q.items.count, 3, "bounded")
        XCTAssertNil(q.item("1"), "oldest finished dropped first")
        q.clearFinished()
        XCTAssertEqual(q.items.map(\.id), ["3", "4"])
    }

    func testNativeSizeAndFit() {
        let n = ViewerSizing.nativeSize(video: (2960, 1848), scale: 2, visible: (1512, 945))
        XCTAssertEqual(n.w, 1480); XCTAssertEqual(n.h, 924); XCTAssertTrue(n.exact)
        let small = ViewerSizing.nativeSize(video: (2960, 1848), scale: 1, visible: (1440, 900))
        XCTAssertFalse(small.exact)
        XCTAssertEqual(small.w / small.h, 2960.0 / 1848, accuracy: 0.01)
        let f = ViewerSizing.fitSize(video: (1848, 2960), visible: (1440, 900))
        XCTAssertLessThanOrEqual(f.h, 810); XCTAssertEqual(f.w / f.h, 1848.0 / 2960, accuracy: 0.01)
    }

    /// Q38 proof: pointer mapping is exact at every size and both orientations, including letterboxing.
    func testPointerMappingAtEachScaleAndOrientation() {
        for video in [(2960.0, 1848.0), (1848.0, 2960.0), (1920.0, 1080.0)] {
            for view in [(1480.0, 924.0), (740.0, 462.0), (1000.0, 1000.0), (600.0, 1200.0), (2960.0, 1848.0)] {
                let r = VideoFit.contentRect(viewWidth: view.0, viewHeight: view.1, videoWidth: video.0, videoHeight: video.1)
                XCTAssertEqual(r.width / r.height, video.0 / video.1, accuracy: 0.001)
                for (nx, ny) in [(0.0, 0.0), (1.0, 1.0), (0.25, 0.75)] {
                    let p = VideoFit.normalize(x: r.x + nx * r.width, y: r.y + ny * r.height, viewWidth: view.0, viewHeight: view.1,
                                               videoWidth: video.0, videoHeight: video.1)
                    XCTAssertEqual(p?.x ?? -1, nx, accuracy: 1e-9); XCTAssertEqual(p?.y ?? -1, ny, accuracy: 1e-9)
                }
                if r.x > 1 { XCTAssertNil(VideoFit.normalize(x: r.x / 2, y: view.1 / 2, viewWidth: view.0, viewHeight: view.1, videoWidth: video.0, videoHeight: video.1), "letterbox is not the device") }
                if r.y > 1 { XCTAssertNil(VideoFit.normalize(x: view.0 / 2, y: r.y / 2, viewWidth: view.0, viewHeight: view.1, videoWidth: video.0, videoHeight: video.1)) }
            }
        }
    }
}
