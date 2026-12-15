import XCTest
@testable import DexMirrorProtocol

/// Golden vector shared with the Android client's unit tests (android/app/src/test).
let goldenHeaderHex = "444d0105010804b00003000a0102030400002af80011223344556677000010e1"

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

final class PacketHeaderTests: XCTestCase {
    let golden = PacketHeader(flags: [.keyframe, .parameterSets], stream: 1, fecGroup: 8, fragSize: 1200,
                              index: 3, dataCount: 10, frameSeq: 0x0102_0304, frameLen: 11000,
                              captureUs: 0x0011_2233_4455_6677, encodeUs: 4321)

    func testGoldenEncoding() {
        var d = Data()
        golden.encode(into: &d)
        XCTAssertEqual(d.count, PacketHeader.size)
        XCTAssertEqual(hex(d), goldenHeaderHex)
    }

    func testRoundTrip() throws {
        var d = Data()
        golden.encode(into: &d)
        d.append(contentsOf: [1, 2, 3])
        XCTAssertEqual(try PacketHeader.decode(d), golden)
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try PacketHeader.decode(Data([1, 2, 3])))
        var d = Data(repeating: 0, count: 32)
        XCTAssertThrowsError(try PacketHeader.decode(d)) { XCTAssertEqual($0 as? PacketHeader.DecodeError, .badMagic) }
        d[0] = 0x44; d[1] = 0x4D; d[2] = 9
        XCTAssertThrowsError(try PacketHeader.decode(d)) {
            XCTAssertEqual($0 as? PacketHeader.DecodeError, .unsupportedVersion(9))
        }
    }

    func testClientHello() {
        let d = ClientHello.encode(token: 0xDEAD_BEEF_0000_0001)
        XCTAssertEqual(hex(d), "444d4331deadbeef00000001")
        XCTAssertEqual(ClientHello.decode(d), 0xDEAD_BEEF_0000_0001)
        XCTAssertNil(ClientHello.decode(Data([1, 2, 3])))
    }
}

final class FragmentAndReassembleTests: XCTestCase {
    func frame(_ n: Int, seed: UInt8 = 7) -> Data {
        Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) })
    }

    func info(_ seq: UInt32, key: Bool = true) -> Fragmenter.FrameInfo {
        .init(stream: 0, frameSeq: seq, keyframe: key, hasParameterSets: key, captureUs: 1_000, encodeUs: 2_000)
    }

    func deliveredFrames(_ events: [Reassembler.Event]) -> [Reassembler.Frame] {
        events.compactMap { if case .frame(let f) = $0 { return f } else { return nil } }
    }

    func testPacketCountsAndSizes() {
        let f = Fragmenter(fragSize: 1200, fecGroup: 8)
        let pkts = f.packets(for: frame(10_000), info: info(1))
        // 9 data fragments (8 full + 1 partial) + 2 parity packets.
        XCTAssertEqual(pkts.count, 11)
        XCTAssertTrue(pkts.allSatisfy { $0.count <= PacketHeader.size + 1200 })
    }

    func testInOrderDelivery() {
        let data = frame(5_000)
        let r = Reassembler(stream: 0)
        var events: [Reassembler.Event] = []
        for p in Fragmenter().packets(for: data, info: info(1)) { events += r.push(p) }
        let out = deliveredFrames(events)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].data, data)
        XCTAssertTrue(out[0].keyframe)
        XCTAssertEqual(out[0].encodeUs, 2_000)
    }

    func testOutOfOrderDelivery() {
        let data = frame(7_777)
        let r = Reassembler(stream: 0)
        var events: [Reassembler.Event] = []
        for p in Fragmenter().packets(for: data, info: info(1)).reversed() { events += r.push(p) }
        XCTAssertEqual(deliveredFrames(events).first?.data, data)
    }

    func testRecoversOneLossPerGroupIncludingLastFragment() {
        let data = frame(20_123)
        let fr = Fragmenter(fragSize: 1200, fecGroup: 4)
        let pkts = fr.packets(for: data, info: info(1))
        // Drop the first data fragment of every group, and the final (short) fragment.
        var dropped = Set<Int>()
        var groupSeen = Set<Int>()
        var lastDataIdx = 0
        for (i, p) in pkts.enumerated() {
            let h = try! PacketHeader.decode(p)
            if h.flags.contains(.parity) { continue }
            lastDataIdx = i
            let g = Int(h.index) / 4
            if !groupSeen.contains(g) { groupSeen.insert(g); dropped.insert(i) }
        }
        let lastGroup = Int(try! PacketHeader.decode(pkts[lastDataIdx]).index) / 4
        // Make sure the last group's only loss is the short last fragment.
        dropped = dropped.filter { Int(try! PacketHeader.decode(pkts[$0]).index) / 4 != lastGroup }
        dropped.insert(lastDataIdx)
        let r = Reassembler(stream: 0)
        var events: [Reassembler.Event] = []
        for (i, p) in pkts.enumerated() where !dropped.contains(i) { events += r.push(p) }
        let out = deliveredFrames(events)
        XCTAssertEqual(out.count, 1)
        XCTAssertEqual(out[0].data, data)
        XCTAssertEqual(out[0].recoveredFragments, dropped.count)
    }

    func testUnrecoverableLossWaitsForKeyframe() {
        let fr = Fragmenter(fragSize: 1000, fecGroup: 4)
        let r = Reassembler(stream: 0)
        var events: [Reassembler.Event] = []
        for p in fr.packets(for: frame(3000), info: info(1)) { events += r.push(p) }
        XCTAssertEqual(deliveredFrames(events).count, 1)
        // Frame 2 (P-frame) loses two fragments of one group: unrecoverable.
        let f2 = fr.packets(for: frame(3000, seed: 2), info: info(2, key: false))
        for (i, p) in f2.enumerated() where i != 0 && i != 1 { events += r.push(p) }
        // Frame 3 (P-frame) arrives complete, but must not be shown on a broken reference.
        events = []
        for p in fr.packets(for: frame(3000, seed: 3), info: info(3, key: false)) { events += r.push(p) }
        XCTAssertEqual(events, [.needKeyframe(stream: 0)])
        XCTAssertEqual(r.framesLost, 1)
        // A keyframe heals the stream.
        events = []
        let k = frame(3000, seed: 4)
        for p in fr.packets(for: k, info: info(4, key: true)) { events += r.push(p) }
        XCTAssertEqual(deliveredFrames(events).first?.data, k)
    }

    func testIgnoresOtherStreamAndStaleFrames() {
        let r = Reassembler(stream: 1)
        var other = info(1); other.stream = 0
        XCTAssertTrue(Fragmenter().packets(for: frame(100), info: other).flatMap { r.push($0) }.isEmpty)
        var i5 = info(5); i5.stream = 1
        XCTAssertEqual(Fragmenter().packets(for: frame(100), info: i5).flatMap { r.push($0) }.count, 1)
        var i4 = info(4); i4.stream = 1
        XCTAssertTrue(Fragmenter().packets(for: frame(100), info: i4).flatMap { r.push($0) }.isEmpty)
    }

    func testSequenceWraparound() {
        XCTAssertTrue(Reassembler.newer(0, than: UInt32.max))
        XCTAssertFalse(Reassembler.newer(UInt32.max, than: 0))
    }

    func testNoFecPath() {
        let data = frame(4_000)
        let pkts = Fragmenter(fecGroup: 0).packets(for: data, info: info(1))
        XCTAssertEqual(pkts.count, 4)
        let r = Reassembler(stream: 0)
        XCTAssertEqual(deliveredFrames(pkts.flatMap { r.push($0) }).first?.data, data)
    }
}

final class ControlTests: XCTestCase {
    func testRoundTripAll() throws {
        let msgs: [ControlMessage] = [
            .hello(.init(pairCode: "123456", name: "Tab S9 Ultra", maxWidth: 2960, maxHeight: 1848, maxFps: 120, transport: .udp)),
            .welcome(.init(session: "18446744073709551615", udpPort: 47102, tcpVideoPort: 47101, codec: "hevc", fps: 60,
                           displays: [.init(stream: 0, name: "Built-in", width: 2560, height: 1600, builtin: true)])),
            .reject(reason: "bad pairing code"),
            .select(mode: .both, stream: 1),
            .keyframe(stream: 1),
            .ping(clientUs: 123),
            .pong(clientUs: 123, hostUs: 456),
            .state(mode: .single, stream: 0),
        ]
        for m in msgs { XCTAssertEqual(try ControlMessage.parse(try m.json()), m) }
    }

    func testGoldenSelectJSON() throws {
        // The Android client builds this exact shape.
        let s = String(data: try ControlMessage.select(mode: .single, stream: 1).json(), encoding: .utf8)
        XCTAssertEqual(s, #"{"mode":"single","stream":1,"type":"select"}"#)
        XCTAssertEqual(try ControlMessage.parse(Data(#"{"type":"ping","t":42}"#.utf8)), .ping(clientUs: 42))
    }

    func testDeframerHandlesSplitsAndMultiples() throws {
        let a = try ControlMessage.ping(clientUs: 1).framed()
        let b = try ControlMessage.keyframe(stream: 0).framed()
        var all = a + b
        var d = StreamDeframer(width: .u32)
        var out: [Data] = []
        while !all.isEmpty {
            let n = min(3, all.count)
            out += try d.push(all.prefix(n))
            all.removeFirst(n)
        }
        XCTAssertEqual(try out.map { try ControlMessage.parse($0) }, [.ping(clientUs: 1), .keyframe(stream: 0)])
    }

    func testDeframerRejectsHugeLengths() {
        var d = StreamDeframer(width: .u32, maxMessage: 10)
        XCTAssertThrowsError(try d.push(Data([0, 0, 1, 0])))
    }

    func testFrame16() throws {
        var d = StreamDeframer(width: .u16)
        XCTAssertEqual(try d.push(StreamDeframer.frame16(Data([9, 8, 7]))), [Data([9, 8, 7])])
    }
}

final class AnnexBTests: XCTestCase {
    func testConvertsLengthPrefixedNALsAndPrependsParameterSets() throws {
        let avcc = Data([0, 0, 0, 2, 0xAA, 0xBB, 0, 0, 0, 1, 0xCC])
        let out = try AnnexB.convert(avcc: avcc, parameterSets: [Data([0x40, 1]), Data([0x42, 2])])
        XCTAssertEqual(hex(out), "00000001400100000001420200000001aabb00000001cc")
    }

    func testTwoByteLengths() throws {
        XCTAssertEqual(hex(try AnnexB.convert(avcc: Data([0, 1, 0x26]), lengthSize: 2)), "0000000126")
    }

    func testTruncated() {
        XCTAssertThrowsError(try AnnexB.convert(avcc: Data([0, 0, 0, 5, 1])))
    }
}

final class SecurityTests: XCTestCase {
    func testPairingAndLockout() {
        let g = PairingGate(code: "424242", maxFailures: 3, lockoutSeconds: 30)
        XCTAssertEqual(g.check("000000", now: 0), .rejected)
        XCTAssertEqual(g.check("424242", now: 1), .accepted)
        for _ in 0..<3 { _ = g.check("1", now: 2) }
        XCTAssertEqual(g.check("424242", now: 10), .lockedOut)
        XCTAssertEqual(g.check("424242", now: 40), .accepted)
        XCTAssertEqual(PairingGate.randomCode().count, 6)
    }

    func testLANGuard() {
        for h in ["10.0.0.115", "192.168.1.5", "172.20.1.1", "127.0.0.1", "169.254.3.3", "::1", "fe80::1%en0",
                  "fd00::5", "::ffff:192.168.0.9"] {
            XCTAssertTrue(LANGuard.isLocal(h), h)
        }
        for h in ["8.8.8.8", "172.32.0.1", "100.64.1.1", "2001:db8::1", "example.com", "1.2.3"] {
            XCTAssertFalse(LANGuard.isLocal(h), h)
        }
    }

    func testFitSize() {
        XCTAssertTrue(fitSize(width: 2560, height: 1600, maxWidth: 2960, maxHeight: 1848) == (2560, 1600))
        XCTAssertTrue(fitSize(width: 3840, height: 2160, maxWidth: 2960, maxHeight: 1848) == (2960, 1664))
        XCTAssertTrue(fitSize(width: 1921, height: 1081, maxWidth: 4000, maxHeight: 4000) == (1920, 1080))
    }
}
