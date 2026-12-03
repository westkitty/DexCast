import XCTest
@testable import DexMirrorProtocol

/// Protocol 1.3 (DexCast v4). Golden vectors are shared with Kotlin (V4Test.kt) and Python (test_v4.py).
final class V4Tests: XCTestCase {
    static let goldenAudioHeader = "444101010200bb800000002a0011223344556677"

    func roundTrip(_ m: ControlMessage) throws -> ControlMessage {
        var d = StreamDeframer(width: .u32)
        return try ControlMessage.parse(try d.push(try m.framed()).first!)
    }

    func testAudioHeaderGolden() {
        let p = AudioPacket(seq: 42, captureUs: 0x0011223344556677, payload: Data([1, 2, 3, 4]))
        let enc = p.encode()
        XCTAssertEqual(enc.prefix(20).map { String(format: "%02x", $0) }.joined(), Self.goldenAudioHeader)
        XCTAssertEqual(AudioPacket.decode(enc), p)
        XCTAssertTrue(AudioPacket.isAudio(enc))
        XCTAssertNil(AudioPacket.decode(enc.prefix(19)))
        // A video packet is never mistaken for audio.
        var v = Data(); PacketHeader(flags: [], stream: 0, fecGroup: 0, fragSize: 1200, index: 0, dataCount: 1, frameSeq: 1,
                                     frameLen: 1, captureUs: 0, encodeUs: 0).encode(into: &v)
        XCTAssertFalse(AudioPacket.isAudio(v))
    }

    func testPCMRoundTrip() {
        let f: [Float] = [0, 0.5, -0.5, 1, -1]
        let back = AudioPacket.floats(fromPCM16: AudioPacket.pcm16(fromFloat: f))
        for (a, b) in zip(f, back) { XCTAssertEqual(a, b, accuracy: 0.001) }
        XCTAssertEqual([UInt8](AudioPacket.pcm16(fromFloat: [1])), [0xFF, 0x7F])
    }

    func testJitterPolicyDropsOldAndOverflow() {
        var j = AudioJitterPolicy(targetMs: 20, maxMs: 60)
        XCTAssertEqual(j.decide(seq: 10, queuedMs: 0), .play)
        XCTAssertEqual(j.decide(seq: 10, queuedMs: 5), .drop)     // duplicate
        XCTAssertEqual(j.decide(seq: 9, queuedMs: 5), .drop)      // late
        XCTAssertEqual(j.decide(seq: 11, queuedMs: 100), .drop)   // too far behind
        XCTAssertEqual(j.decide(seq: 12, queuedMs: 10), .play)
    }

    func testNewMessagesRoundTrip() throws {
        let msgs: [ControlMessage] = [
            .quality(.fast), .clipboard("héllo\nworld"), .size(width: 1848, height: 2960),
            .stats(fps: 59.5, latencyMs: 21, lossPct: 0.5), .stats(fps: 30, latencyMs: nil, lossPct: 0),
            .fileBegin(id: "a1-b2", name: "photo.jpg", size: 1234, sha256: String(repeating: "a", count: 64)),
            .fileChunk(id: "a1-b2", offset: 32768, data: Data([0, 1, 2, 255])), .fileEnd(id: "a1-b2"),
            .fileResult(id: "a1-b2", ok: false, reason: "checksum"), .audio(true), .key("selectAll"),
        ]
        for m in msgs { XCTAssertEqual(try roundTrip(m), m) }
    }

    func testWireFormatMatchesProtocolDoc() throws {
        XCTAssertEqual(String(decoding: try ControlMessage.quality(.sharp).json(), as: UTF8.self), #"{"preset":"sharp","type":"quality"}"#)
        XCTAssertEqual(String(decoding: try ControlMessage.size(width: 2, height: 4).json(), as: UTF8.self), #"{"height":4,"type":"size","width":2}"#)
        XCTAssertEqual(try ControlMessage.parse(Data(#"{"type":"file-chunk","id":"x","offset":0,"data":"AAE="}"#.utf8)),
                       .fileChunk(id: "x", offset: 0, data: Data([0, 1])))
        XCTAssertThrowsError(try ControlMessage.parse(Data(#"{"type":"quality","preset":"ultra"}"#.utf8)))
    }

    func testHelloV13FieldsAreOptional() throws {
        let old = #"{"type":"hello","hello":{"proto":2,"name":"Mac","maxWidth":1,"maxHeight":1,"maxFps":60,"transport":"udp"}}"#
        guard case .hello(let h) = try ControlMessage.parse(Data(old.utf8)) else { return XCTFail() }
        XCTAssertNil(h.audio); XCTAssertNil(h.features)
        let new = ControlMessage.hello(.init(proto: 3, name: "Mac", maxWidth: 1, maxHeight: 1, maxFps: 60, transport: .udp,
                                             audio: true, quality: "fast", features: Proto13.features))
        XCTAssertEqual(try roundTrip(new), new)
    }

    func testQualityPresets() {
        XCTAssertEqual(QualityPreset.fromSlider(0), .sharp)
        XCTAssertEqual(QualityPreset.fromSlider(0.5), .balanced)
        XCTAssertEqual(QualityPreset.fromSlider(1), .fast)
        XCTAssertGreaterThan(QualityPreset.sharp.bitrate, QualityPreset.balanced.bitrate)
        XCTAssertGreaterThan(QualityPreset.balanced.bitrate, QualityPreset.fast.bitrate)
        XCTAssertLessThan(QualityPreset.fast.scale, 1)
        for p in QualityPreset.allCases { XCTAssertEqual(QualityPreset.fromSlider(p.sliderValue), p) }
    }

    func testStatusLight() {
        XCTAssertEqual(StatusLight.grade(fps: 60, latencyMs: 20, lossPct: 0), .green)
        XCTAssertEqual(StatusLight.grade(fps: 30, latencyMs: 20, lossPct: 0), .yellow)
        XCTAssertEqual(StatusLight.grade(fps: 60, latencyMs: 80, lossPct: 0), .yellow)
        XCTAssertEqual(StatusLight.grade(fps: 60, latencyMs: 20, lossPct: 5), .yellow)
        XCTAssertEqual(StatusLight.grade(fps: 5, latencyMs: 20, lossPct: 0), .red)
        XCTAssertEqual(StatusLight.grade(fps: 60, latencyMs: 200, lossPct: 0), .red)
        XCTAssertEqual(StatusLight.grade(fps: 60, latencyMs: nil, lossPct: 0, connected: false), .off)
        XCTAssertEqual(StatusLight.summary(fps: 60, latencyMs: 12.4, lossPct: 0.25), "60 fps · 12 ms · 0.2% loss")
    }

    func testLossMeter() {
        var m = LossMeter()
        m.delivered(98)
        XCTAssertEqual(m.take(totalLost: 2), 2, accuracy: 0.001)
        m.delivered(100)
        XCTAssertEqual(m.take(totalLost: 2), 0, accuracy: 0.001)
        XCTAssertEqual(m.take(totalLost: 2), 0)
    }

    func testClockOffset() {
        var c = ClockOffset()
        c.add(localSendUs: 1000, peerUs: 50_500, localRecvUs: 2000)      // rtt 1000, offset 49000
        c.add(localSendUs: 3000, peerUs: 60_000, localRecvUs: 13_000)    // rtt 10000, worse
        XCTAssertEqual(c.offsetUs, 49_000)
        XCTAssertEqual(c.oneWayUs(peerCaptureUs: 100_000, localArrivalUs: 60_000), 9_000)
    }

    func testSHA256KnownVectors() {
        XCTAssertEqual(SHA256.hex(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(SHA256.hex(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let long = Data(repeating: 0x61, count: 1_000_00)
        var s = SHA256()
        s.update(long.prefix(333)); s.update(long.dropFirst(333))
        XCTAssertEqual(s.finalizeHex(), SHA256.hex(long))
    }

    func testFileReceiverHappyPathAndFailures() throws {
        let body = Data((0..<70_000).map { UInt8($0 % 251) })
        let sha = SHA256.hex(body)
        let r = try FileReceiver(id: "t1", name: "../../etc/passwd", size: Int64(body.count), sha256: sha)
        XCTAssertEqual(r.name, "passwd")
        var off = 0
        while off < body.count {
            let n = min(FileTransfer.chunkBytes, body.count - off)
            _ = try r.chunk(offset: Int64(off), data: body.subdata(in: off..<(off + n)))
            off += n
        }
        XCTAssertNoThrow(try r.finish())

        let bad = try FileReceiver(id: "t2", name: "a", size: 3, sha256: sha)
        _ = try bad.chunk(offset: 0, data: Data([1, 2, 3]))
        XCTAssertThrowsError(try bad.finish()) { XCTAssertEqual($0 as? FileReceiver.Failure, .checksumMismatch) }
        let ooo = try FileReceiver(id: "t3", name: "a", size: 10, sha256: sha)
        XCTAssertThrowsError(try ooo.chunk(offset: 5, data: Data([1]))) { XCTAssertEqual($0 as? FileReceiver.Failure, .outOfOrder) }
        XCTAssertThrowsError(try ooo.chunk(offset: 0, data: Data(count: 11))) { XCTAssertEqual($0 as? FileReceiver.Failure, .overflow) }
        XCTAssertThrowsError(try FileReceiver(id: "t4", name: "a", size: 10, sha256: sha, limit: 5))
        XCTAssertThrowsError(try FileReceiver(id: "../x", name: "a", size: 1, sha256: sha))
        XCTAssertThrowsError(try FileReceiver(id: "x", name: "a", size: 1, sha256: "zz"))
    }

    func testSanitizeAndUniqueNames() {
        XCTAssertEqual(FileTransfer.sanitizeName("..\\..\\x.txt"), "x.txt")
        XCTAssertEqual(FileTransfer.sanitizeName(".hidden"), "hidden")
        XCTAssertEqual(FileTransfer.sanitizeName("a:b*c?.png"), "abc.png")
        XCTAssertEqual(FileTransfer.sanitizeName("   "), "file")
        XCTAssertEqual(FileTransfer.sanitizeName("folder/"), "folder")
        let taken: Set<String> = ["p.jpg", "p (2).jpg"]
        XCTAssertEqual(FileTransfer.uniqueName("p.jpg") { taken.contains($0) }, "p (3).jpg")
        XCTAssertEqual(FileTransfer.uniqueName("q") { _ in false }, "q")
    }

    func testKeyMap() {
        func k(_ code: UInt16, cmd: Bool = false, shift: Bool = false, _ ch: String? = nil) -> String? {
            KeyMap.key(keyCode: code, command: cmd, shift: shift, option: false, control: false, characters: ch)
        }
        XCTAssertEqual(k(0, cmd: true, "a"), "selectAll")
        XCTAssertEqual(k(8, cmd: true, "c"), "copy")
        XCTAssertEqual(k(9, cmd: true, "v"), "paste")
        XCTAssertEqual(k(7, cmd: true, "x"), "cut")
        XCTAssertEqual(k(4, cmd: true, shift: true, "H"), "home")
        XCTAssertEqual(k(15, cmd: true, shift: true, "R"), "recents")
        XCTAssertEqual(k(123), "left")
        XCTAssertEqual(k(123, shift: true), "shiftLeft")
        XCTAssertEqual(k(126), "up")
        XCTAssertEqual(k(48), "tab")
        XCTAssertEqual(k(117), "delete")
        XCTAssertEqual(k(51), "backspace")
        XCTAssertNil(k(0, "a"))   // plain letters are text, not keys
        for name in ["selectAll", "copy", "paste", "cut", "home", "recents", "left", "tab"] {
            XCTAssertTrue(ControlMessage.knownKeys.contains(name))
        }
    }

    func testAutoConnectPolicy() {
        var p = AutoConnectPolicy()
        XCTAssertFalse(p.shouldConnect(enabled: true, paired: true, viewerRunning: false, visibleNames: [], trustedName: "DexCast SM-X910"))
        XCTAssertTrue(p.shouldConnect(enabled: true, paired: true, viewerRunning: false, visibleNames: ["DexCast SM-X910"], trustedName: "DexCast SM-X910"))
        XCTAssertFalse(p.shouldConnect(enabled: false, paired: true, viewerRunning: false, visibleNames: ["DexCast SM-X910"], trustedName: "DexCast SM-X910"))
        XCTAssertFalse(p.shouldConnect(enabled: true, paired: false, viewerRunning: false, visibleNames: ["DexCast SM-X910"], trustedName: nil))
        XCTAssertFalse(p.shouldConnect(enabled: true, paired: true, viewerRunning: true, visibleNames: ["DexCast SM-X910"], trustedName: "DexCast SM-X910"))
        // User pressed Stop: stay closed while the tablet keeps sharing...
        p.userStopped()
        XCTAssertFalse(p.shouldConnect(enabled: true, paired: true, viewerRunning: false, visibleNames: ["DexCast SM-X910"], trustedName: "DexCast SM-X910"))
        // ...until it stops sharing and starts again.
        XCTAssertFalse(p.shouldConnect(enabled: true, paired: true, viewerRunning: false, visibleNames: [], trustedName: "DexCast SM-X910"))
        XCTAssertTrue(p.shouldConnect(enabled: true, paired: true, viewerRunning: false, visibleNames: ["DexCast SM-X910"], trustedName: "DexCast SM-X910"))
        // A different tablet doesn't trigger it.
        XCTAssertFalse(AutoConnectPolicy.matches(visibleNames: ["DexCast Pixel"], trustedName: "DexCast SM-X910"))
        // Paired but the name was never learned: only connect when exactly one tablet is sharing.
        XCTAssertTrue(AutoConnectPolicy.matches(visibleNames: ["DexCast SM-X910"], trustedName: nil))
        XCTAssertFalse(AutoConnectPolicy.matches(visibleNames: ["A", "B"], trustedName: nil))
    }
}
