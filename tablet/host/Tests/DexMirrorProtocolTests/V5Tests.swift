import XCTest
@testable import DexMirrorProtocol

final class V5Tests: XCTestCase {
    private func roundTrip(_ m: ControlMessage) throws -> ControlMessage {
        try ControlMessage.parse(try m.json())
    }

    func testNewMessagesRoundTrip() throws {
        let msgs: [ControlMessage] = [
            .mouse(phase: "down", x: 0.25, y: 0.75, stream: 1, button: "right"),
            .pen(PenSample(phase: "move", x: 0.5, y: 0.5, stream: 0, pressure: 0.6, tiltX: -0.25, tiltY: 0.5, rotation: 90, barrel: true)),
            .wheel(x: 0.5, y: 0.4, stream: 0, dx: 0, dy: -0.05),
            .gesture(kind: "zoom", phase: "change", scale: 1.3, dir: nil),
            .gesture(kind: "swipe", phase: nil, scale: nil, dir: "left"),
            .wake, .displayMode(extend: true), .restart(reason: "extend"), .autoQuality(fallback: .balanced),
        ]
        for m in msgs { XCTAssertEqual(try roundTrip(m), m) }
    }

    /// The exact JSON the Kotlin side builds (V5Test.kt checks the same strings).
    func testGoldenJSONFromTablet() throws {
        let pen = #"{"type":"pen","phase":"down","x":0.5,"y":0.25,"stream":0,"pressure":0.75,"tiltX":0.1,"tiltY":-0.2,"rotation":45,"barrel":false}"#
        XCTAssertEqual(try ControlMessage.parse(Data(pen.utf8)),
                       .pen(PenSample(phase: "down", x: 0.5, y: 0.25, stream: 0, pressure: 0.75, tiltX: 0.1, tiltY: -0.2, rotation: 45)))
        let mouse = #"{"type":"mouse","phase":"up","x":1,"y":0,"stream":1,"button":"left"}"#
        XCTAssertEqual(try ControlMessage.parse(Data(mouse.utf8)), .mouse(phase: "up", x: 1, y: 0, stream: 1, button: "left"))
        let auto = #"{"type":"quality","preset":"balanced","auto":true}"#
        XCTAssertEqual(try ControlMessage.parse(Data(auto.utf8)), .autoQuality(fallback: .balanced))
        // A 1.3 peer reading the same message still gets a valid preset.
        let plain = #"{"type":"quality","preset":"fast"}"#
        XCTAssertEqual(try ControlMessage.parse(Data(plain.utf8)), .quality(.fast))
    }

    func testHelloWakeAndWelcomeMacAreOptional() throws {
        let h = ControlMessage.hello(.init(proto: 4, deviceToken: String(repeating: "a", count: 64), name: "Tab", maxWidth: 2960,
                                           maxHeight: 1848, maxFps: 120, transport: .udp, wake: true))
        XCTAssertEqual(try roundTrip(h), h)
        let old = #"{"type":"welcome","welcome":{"session":"5","udpPort":47102,"tcpVideoPort":47101,"codec":"hevc","fps":60,"displays":[]}}"#
        guard case .welcome(let w) = try ControlMessage.parse(Data(old.utf8)) else { return XCTFail() }
        XCTAssertNil(w.mac); XCTAssertNil(w.mode)
    }

    func testGlobalPointClampsInsideTheDisplay() {
        let b = InputMath.Rect(x: 1440, y: -200, width: 1920, height: 1080)
        let p = InputMath.globalPoint(x: 0.5, y: 0.5, in: b)
        XCTAssertEqual(p.x, 2400); XCTAssertEqual(p.y, 340)
        let far = InputMath.globalPoint(x: 2, y: -1, in: b)
        XCTAssertEqual(far.x, 1440 + 1919); XCTAssertEqual(far.y, -200)
        let nan = InputMath.globalPoint(x: .nan, y: .infinity, in: b)
        XCTAssertEqual(nan.x, 2400)
    }

    func testWheelPixels() {
        let b = InputMath.Rect(x: 0, y: 0, width: 1000, height: 500)
        let w = InputMath.wheelPixels(dx: 0.1, dy: -0.2, bounds: b)
        XCTAssertEqual(w.dx, 100); XCTAssertEqual(w.dy, -100)
        XCTAssertEqual(InputMath.wheelPixels(dx: 100, dy: 0, bounds: b).dx, 4000)
    }

    func testZoomStepper() {
        var z = ZoomStepper()
        XCTAssertEqual(z.update(scale: 1.1), 0)
        XCTAssertEqual(z.update(scale: 1.3), 1)
        XCTAssertEqual(z.update(scale: 1.6), 1)
        XCTAssertEqual(z.update(scale: 1.0), -2)
        XCTAssertEqual(z.update(scale: 0.5), -3)
        z.reset()
        XCTAssertEqual(z.update(scale: 1.0), 0)
        XCTAssertEqual(z.update(scale: -1), 0)
    }

    func testSwipeMapping() {
        XCTAssertEqual(SwipeAction.forDirection("up"), .missionControl)
        XCTAssertEqual(SwipeAction.forDirection("left"), .spaceRight)
        XCTAssertEqual(SwipeAction.forDirection("right")?.keyCode, 123)
        XCTAssertNil(SwipeAction.forDirection("diagonal"))
    }

    func testClickCounter() {
        var c = ClickCounter()
        XCTAssertEqual(c.down(x: 10, y: 10, now: 0), 1)
        XCTAssertEqual(c.down(x: 12, y: 11, now: 0.2), 2)
        XCTAssertEqual(c.down(x: 12, y: 11, now: 0.4), 3)
        XCTAssertEqual(c.down(x: 12, y: 11, now: 0.6), 3)
        XCTAssertEqual(c.down(x: 200, y: 11, now: 0.7), 1)
        XCTAssertEqual(c.down(x: 200, y: 11, now: 2), 1)
    }

    func testAutoTunerStepsDownFastAndUpSlowly() {
        var t = AutoTuner(start: 2)
        XCTAssertNil(t.update(lossPct: 3, latencyMs: 20))            // one bad second: wait
        XCTAssertEqual(t.update(lossPct: 3, latencyMs: 20), AutoTuner.macLadder[3])
        // Severe loss jumps two levels (after the cooldown)
        XCTAssertNil(t.update(lossPct: 20, latencyMs: 20))   // cooldown after the last step
        XCTAssertEqual(t.update(lossPct: 20, latencyMs: 20), AutoTuner.macLadder[5])
        XCTAssertEqual(t.level.fps, 30)
        var ups = 0
        for _ in 0..<40 { if t.update(lossPct: 0, latencyMs: 10) != nil { ups += 1 } }
        XCTAssertEqual(t.index, 0)
        XCTAssertEqual(ups, 5)
        // Bottom and top are clamped.
        var low = AutoTuner(start: 99)
        XCTAssertEqual(low.index, AutoTuner.macLadder.count - 1)
        XCTAssertNil(low.update(lossPct: 50, latencyMs: 500))
    }

    func testAutoTunerIgnoresMissingLatencyAndMildNoise() {
        var t = AutoTuner(start: 2)
        for _ in 0..<10 { XCTAssertNil(t.update(lossPct: 1, latencyMs: nil)) }
        XCTAssertEqual(t.index, 2)
    }

    func testWakeOnLan() {
        XCTAssertEqual(WakeOnLan.parseMAC("AA:bb:cc:01:02:03"), [0xaa, 0xbb, 0xcc, 1, 2, 3])
        XCTAssertEqual(WakeOnLan.parseMAC("aa-bb-cc-01-02-03"), [0xaa, 0xbb, 0xcc, 1, 2, 3])
        XCTAssertNil(WakeOnLan.parseMAC("00:00:00:00:00:00"))
        XCTAssertNil(WakeOnLan.parseMAC("aa:bb:cc"))
        XCTAssertNil(WakeOnLan.parseMAC("zz:bb:cc:01:02:03"))
        let p = WakeOnLan.magicPacket([1, 2, 3, 4, 5, 6])
        XCTAssertEqual(p.count, 102)
        XCTAssertEqual(Array(p.prefix(6)), [UInt8](repeating: 0xFF, count: 6))
        XCTAssertEqual(Array(p.suffix(6)), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(WakeOnLan.formatMAC([0xaa, 1, 2, 3, 4, 5]), "aa:01:02:03:04:05")
    }

    func testHostTrustFileRoundTrip() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-v5-\(UUID().uuidString)")
        HostTrustFile.url = dir.appendingPathComponent("host-trust.json")
        XCTAssertNil(HostTrustFile.load())
        let tok = DeviceToken.generate()
        HostTrustFile.save(.init(token: tok, name: "SM-X910"))
        XCTAssertEqual(HostTrustFile.load(), .init(token: tok, name: "SM-X910"))
        HostTrustFile.save(.init(token: "nothex"))
        XCTAssertEqual(HostTrustFile.load()?.token, tok)
        HostTrustFile.forget()
        XCTAssertNil(HostTrustFile.load())
        // The host uses DeviceTrust with the stored token: no code needed next time.
        let trust = DeviceTrust(token: tok)
        let gate = PairingGate(code: "123456")
        XCTAssertEqual(trust.accept(deviceToken: tok, pairCode: nil, gate: gate, now: 0), .accepted(token: tok, issuedNew: false))
        XCTAssertEqual(trust.accept(deviceToken: DeviceToken.generate(), pairCode: nil, gate: gate, now: 0), .unknownDevice)
    }

    func testHostCommands() {
        XCTAssertEqual(HostCommand.parse("window 1234\n"), .castWindow(1234))
        XCTAssertEqual(HostCommand.parse("window 0"), .castDisplay)
        XCTAssertEqual(HostCommand.parse("marker"), .marker(nil))
        XCTAssertEqual(HostCommand.parse("marker Dexter waves\n"), .marker("Dexter waves"))
        XCTAssertEqual(HostCommand.parse(HostCommand.marker("A b").line), .marker("A b"))
        XCTAssertEqual(HostCommand.parse("display"), .castDisplay)
        XCTAssertEqual(HostCommand.parse("extend on"), .extend(true))
        XCTAssertEqual(HostCommand.parse("record stop"), .record(false))
        XCTAssertEqual(HostCommand.parse("forget"), .forgetTablet)
        XCTAssertNil(HostCommand.parse("window abc"))
        XCTAssertNil(HostCommand.parse("rm -rf /"))
        XCTAssertNil(HostCommand.parse(""))
        for c in [HostCommand.castWindow(7), .castDisplay, .extend(false), .record(true), .forgetTablet] {
            XCTAssertEqual(HostCommand.parse(c.line), c)
        }
    }

    func testRecordingName() {
        let d = Date(timeIntervalSince1970: 1_796_000_000)
        let n = RecordingName.make(source: "Mac", date: d, ext: "mov", timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(n, "DexCast Mac 2026-11-30 00.53.20.mov")
    }

    func testFeatureList() {
        XCTAssertTrue(Proto14.features.contains("livedrag"))
        XCTAssertTrue(Proto14.has("pen", in: Proto14.features))
        XCTAssertFalse(Proto14.has("pen", in: nil))
    }
}
