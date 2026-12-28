import XCTest
@testable import DexMirrorProtocol

/// Protocol 1.1: reverse-direction (tablet -> Mac) input messages and viewer helpers.
final class ShareTests: XCTestCase {
    func roundTrip(_ m: ControlMessage) throws -> ControlMessage {
        let framed = try m.framed()
        var d = StreamDeframer(width: .u32)
        return try ControlMessage.parse(try d.push(framed).first!)
    }

    func testDirectReconnectUpgradesPairingInSameProcess() {
        var direct = DirectReconnect(code: "123456", trust: "")
        XCTAssertEqual(direct.code, "123456")
        direct.accepted(token: "invalid")
        XCTAssertEqual(direct.code, "123456")
        let token = String(repeating: "a", count: 64)
        direct.accepted(token: token)
        XCTAssertEqual(direct.trust, token)
        XCTAssertTrue(direct.code.isEmpty)
        direct.accepted(token: nil)
        XCTAssertEqual(direct.trust, token)
        XCTAssertTrue(direct.code.isEmpty)
    }

    func testDirectBackoffBoundedAndResetOnlyByFrame() {
        var direct = DirectReconnect(code: "", trust: String(repeating: "a", count: 64))
        var delays: [Double] = []
        for _ in 0..<8 { delays.append(direct.nextDelay()) }
        XCTAssertEqual(delays, [1, 2, 4, 8, 15, 30, 30, 30])
        direct.accepted(token: nil)
        XCTAssertEqual(direct.nextDelay(), 30)
        direct.receivedFrame()
        XCTAssertEqual(direct.nextDelay(), 1)
    }

    func testDirectDiscoveryDoesNotSelectOtherTabletOrAmbiguousModel() {
        let s9 = "DexCast SM-X910", s6 = "DexCast SM-T860"
        XCTAssertEqual(DirectReconnect.serviceIndex(names: [s6, s9], wanted: s9), 1)
        XCTAssertNil(DirectReconnect.serviceIndex(names: [s6], wanted: s9))
        XCTAssertNil(DirectReconnect.serviceIndex(names: [s9, s9 + " (2)"], wanted: s9))
        XCTAssertEqual(DirectReconnect.serviceIndex(names: [s9 + " (2)"], wanted: s9), 0)
        XCTAssertNil(DirectReconnect.serviceIndex(names: [s6, s9], wanted: ""))
    }

    func testInputMessagesRoundTrip() throws {
        let msgs: [ControlMessage] = [
            .pointer(action: .down, x: 0.25, y: 0.75), .pointer(action: .move, x: 0, y: 1),
            .pointer(action: .up, x: 1, y: 0), .pointer(action: .cancel, x: 0.5, y: 0.5),
            .scroll(x: 0.5, y: 0.5, dx: -0.1, dy: 0.3), .text("héllo 👋"), .key("backspace"),
        ]
        for m in msgs { XCTAssertEqual(try roundTrip(m), m) }
    }

    func testInputWireFormatMatchesProtocolDoc() throws {
        XCTAssertEqual(String(decoding: try ControlMessage.pointer(action: .down, x: 0.5, y: 0.25).json(), as: UTF8.self),
                       #"{"action":"down","type":"pointer","x":0.5,"y":0.25}"#)
        XCTAssertEqual(String(decoding: try ControlMessage.key("enter").json(), as: UTF8.self), #"{"key":"enter","type":"key"}"#)
        XCTAssertEqual(String(decoding: try ControlMessage.text("a").json(), as: UTF8.self), #"{"text":"a","type":"text"}"#)
        // Android builds this with org.json; scroll without dx defaults to 0.
        XCTAssertEqual(try ControlMessage.parse(Data(#"{"type":"scroll","x":0.1,"y":0.2,"dy":0.5}"#.utf8)),
                       .scroll(x: 0.1, y: 0.2, dx: 0, dy: 0.5))
    }

    func testPointerMissingFieldsOrBadActionAreErrors() {
        XCTAssertThrowsError(try ControlMessage.parse(Data(#"{"type":"pointer","action":"down","x":0.1}"#.utf8)))
        XCTAssertThrowsError(try ControlMessage.parse(Data(#"{"type":"pointer","action":"hover","x":0.1,"y":0.1}"#.utf8)))
        XCTAssertThrowsError(try ControlMessage.parse(Data(#"{"type":"text"}"#.utf8)))
    }

    func testV1MessagesUnchanged() throws {
        // Forward-direction messages still encode exactly as in protocol 1.0.
        XCTAssertEqual(String(decoding: try ControlMessage.select(mode: .single, stream: 1).json(), as: UTF8.self),
                       #"{"mode":"single","stream":1,"type":"select"}"#)
        XCTAssertEqual(String(decoding: try ControlMessage.pong(clientUs: 5, hostUs: 9).json(), as: UTF8.self),
                       #"{"host":9,"t":5,"type":"pong"}"#)
    }

    func testVideoFitLetterboxAndClamp() {
        // 16:10 tablet video in a 2000x1000 window: pillarboxed, 1600 wide, x offset 200.
        let r = VideoFit.contentRect(viewWidth: 2000, viewHeight: 1000, videoWidth: 2960, videoHeight: 1850)
        XCTAssertEqual(r.width, 1600, accuracy: 0.001); XCTAssertEqual(r.x, 200, accuracy: 0.001)
        let c = VideoFit.normalize(x: 1000, y: 500, viewWidth: 2000, viewHeight: 1000, videoWidth: 2960, videoHeight: 1850)!
        XCTAssertEqual(c.x, 0.5, accuracy: 1e-9); XCTAssertEqual(c.y, 0.5, accuracy: 1e-9)
        let tl = VideoFit.normalize(x: 200, y: 0, viewWidth: 2000, viewHeight: 1000, videoWidth: 2960, videoHeight: 1850)!
        XCTAssertEqual(tl.x, 0, accuracy: 1e-9); XCTAssertEqual(tl.y, 0, accuracy: 1e-9)
        XCTAssertNil(VideoFit.normalize(x: 100, y: 500, viewWidth: 2000, viewHeight: 1000, videoWidth: 2960, videoHeight: 1850))
        let clamped = VideoFit.normalize(x: 100, y: 1200, viewWidth: 2000, viewHeight: 1000,
                                         videoWidth: 2960, videoHeight: 1850, clamp: true)!
        XCTAssertEqual(clamped.x, 0); XCTAssertEqual(clamped.y, 1)
        XCTAssertNil(VideoFit.normalize(x: 1, y: 1, viewWidth: 0, viewHeight: 0, videoWidth: 10, videoHeight: 10))
    }

    func testScrollAccumulatorSumsClampsAndClears() {
        var s = ScrollAccumulator()
        XCTAssertNil(s.flush())
        s.add(x: 0.2, y: 0.3, dx: 0, dy: 0.4)
        s.add(x: 0.25, y: 0.3, dx: 0.001, dy: 0.9)
        XCTAssertEqual(s.flush(), .scroll(x: 0.25, y: 0.3, dx: 0.001, dy: 1))
        XCTAssertNil(s.flush())
        s.add(x: 0.5, y: 0.5, dx: 0.0001, dy: -0.0001)
        XCTAssertNil(s.flush())
    }

    func testSplitNALsWithMixedStartCodesAndBackToAVCC() {
        let vps: [UInt8] = [0x40, 0x01, 0x0C], sps: [UInt8] = [0x42, 0x01, 0x01], pps: [UInt8] = [0x44, 0x01]
        let idr: [UInt8] = [0x26, 0x01, 0xAF, 0x00, 0x05]
        let four: [UInt8] = [0, 0, 0, 1], three: [UInt8] = [0, 0, 1]
        var annexB: [UInt8] = []
        annexB.append(contentsOf: four); annexB.append(contentsOf: vps)
        annexB.append(contentsOf: three); annexB.append(contentsOf: sps)
        annexB.append(contentsOf: four); annexB.append(contentsOf: pps)
        annexB.append(contentsOf: three); annexB.append(contentsOf: idr)
        let nals = AnnexB.splitNALs(Data(annexB))
        XCTAssertEqual(nals, [Data(vps), Data(sps), Data(pps), Data(idr)])
        XCTAssertEqual(nals.map { AnnexB.nalType($0, codec: .hevc) }, [32, 33, 34, 19])
        XCTAssertEqual(nals.map { AnnexB.isParameterSet($0, codec: .hevc) }, [true, true, true, false])
        XCTAssertTrue(AnnexB.isParameterSet(Data([0x67, 0x42]), codec: .h264))
        XCTAssertFalse(AnnexB.isParameterSet(Data([0x65, 0x88]), codec: .h264))
        let avcc = AnnexB.lengthPrefixed([Data(idr)])
        let expected: [UInt8] = [0, 0, 0, 5] + idr
        XCTAssertEqual([UInt8](avcc), expected)
        // Round trip through the existing AVCC -> Annex B converter.
        XCTAssertEqual(AnnexB.splitNALs(try! AnnexB.convert(avcc: AnnexB.lengthPrefixed(nals))), nals)
        XCTAssertEqual(AnnexB.splitNALs(Data()), [])
    }

    func testShareDefaultsDoNotCollideWithForwardPorts() {
        XCTAssertFalse([47100, 47101, 47102].contains(Int(ShareDefaults.controlPort)))
        XCTAssertFalse([47100, 47101, 47102].contains(Int(ShareDefaults.udpPort)))
        XCTAssertNotEqual(ShareDefaults.serviceType, "_dexmirror._tcp")
    }

    func testViewerDoesNotRetryAfterPairingReject() {
        XCTAssertEqual(ViewerPolicy.afterDisconnect(pairingRejected: true, bonjourEndpoint: true, lastKnownIP: "10.0.0.195"), .stop)
        XCTAssertEqual(ViewerPolicy.afterDisconnect(pairingRejected: true, bonjourEndpoint: false, lastKnownIP: nil), .stop)
    }

    func testViewerFallsBackToLastIPWhenBonjourFails() {
        XCTAssertEqual(ViewerPolicy.afterDisconnect(pairingRejected: false, bonjourEndpoint: true, lastKnownIP: "10.0.0.195"),
                       .fallback(ip: "10.0.0.195"))
        XCTAssertEqual(ViewerPolicy.afterBrowseTimeout(lastKnownIP: "10.0.0.195"), .fallback(ip: "10.0.0.195"))
        XCTAssertEqual(ViewerPolicy.afterBrowseTimeout(lastKnownIP: nil), .stop)
        // A direct IP connection that drops should reconnect, not invent a fallback.
        XCTAssertEqual(ViewerPolicy.afterDisconnect(pairingRejected: false, bonjourEndpoint: false, lastKnownIP: "10.0.0.195"),
                       .reconnect)
    }

    func testHostArgumentPrefersTypedThenRemembered() {
        XCTAssertEqual(ViewerPolicy.hostArgument(typed: " 10.0.0.195 ", lastKnownIP: "10.0.0.8"), "10.0.0.195")
        XCTAssertEqual(ViewerPolicy.hostArgument(typed: "", lastKnownIP: "10.0.0.195"), "10.0.0.195")
        XCTAssertNil(ViewerPolicy.hostArgument(typed: "  ", lastKnownIP: nil))
        XCTAssertNil(ViewerPolicy.hostArgument(typed: "", lastKnownIP: ""))
    }

    func testHelloDeviceTokenAndWelcomeTrustRoundTrip() throws {
        let token = String(repeating: "ab", count: 32) // 64 hex chars
        XCTAssertTrue(DeviceToken.isWellFormed(token))
        let hello = ControlMessage.hello(.init(proto: 2, pairCode: nil, deviceToken: token, name: "Mac",
                                               maxWidth: 2560, maxHeight: 1600, maxFps: 120, transport: .udp))
        XCTAssertEqual(try roundTrip(hello), hello)
        let json = String(decoding: try hello.json(), as: UTF8.self)
        XCTAssertFalse(json.contains("pairCode"))
        XCTAssertTrue(json.contains(#""deviceToken":"\#(token)""#))
        let welcome = ControlMessage.welcome(.init(session: "1", udpPort: 47112, tcpVideoPort: 0, codec: "hevc",
                                                   fps: 60, displays: [.init(stream: 0, name: "Tab", width: 100, height: 100, builtin: true)],
                                                   trust: token))
        XCTAssertEqual(try roundTrip(welcome), welcome)
        XCTAssertEqual(try roundTrip(.revoke), .revoke)
        XCTAssertEqual(String(decoding: try ControlMessage.revoke.json(), as: UTF8.self), #"{"type":"revoke"}"#)
    }

    func testV11WelcomeJSONUnchangedWhenTrustIsAbsent() throws {
        let w = ControlMessage.welcome(.init(session: "1", udpPort: 47112, tcpVideoPort: 0, codec: "hevc", fps: 60,
                                             displays: [.init(stream: 0, name: "Tab", width: 10, height: 10, builtin: true)]))
        let s = String(decoding: try w.json(), as: UTF8.self)
        XCTAssertFalse(s.contains("trust"))
        XCTAssertEqual(try ControlMessage.parse(Data(s.utf8)), w)
    }

    func testDeviceTrustAcceptsTokenThenForgetsAndRejects() {
        let gate = PairingGate(code: "123456")
        let trust = DeviceTrust()
        XCTAssertEqual(trust.accept(deviceToken: nil, pairCode: "000000", gate: gate, now: 0), .rejected)
        guard case .accepted(let t, let issued) = trust.accept(deviceToken: nil, pairCode: "123456", gate: gate, now: 1) else {
            return XCTFail("expected a new token")
        }
        XCTAssertTrue(issued); XCTAssertTrue(DeviceToken.isWellFormed(t))
        // Reconnect with the token, even if a stale pairing code is also present.
        XCTAssertEqual(trust.accept(deviceToken: t, pairCode: "000000", gate: gate, now: 2), .accepted(token: t, issuedNew: false))
        // Wrong token without a code does not count toward the pairing lockout.
        XCTAssertEqual(trust.accept(deviceToken: String(repeating: "00", count: 32), pairCode: nil, gate: gate, now: 3), .unknownDevice)
        XCTAssertEqual(trust.accept(deviceToken: String(repeating: "00", count: 32), pairCode: nil, gate: gate, now: 4), .unknownDevice)
        trust.forget()
        guard case .accepted(let t2, true) = trust.accept(deviceToken: nil, pairCode: "123456", gate: gate, now: 5) else {
            return XCTFail("re-pair after forget")
        }
        XCTAssertNotEqual(t2, t)
        XCTAssertEqual(trust.accept(deviceToken: t, pairCode: nil, gate: gate, now: 6), .unknownDevice)
    }

    func testDeviceTrustRePairWithCodeRotatesWhenTokenUnknown() {
        let gate = PairingGate(code: "654321")
        let trust = DeviceTrust()
        guard case .accepted(let t, true) = trust.accept(deviceToken: nil, pairCode: "654321", gate: gate, now: 0) else {
            return XCTFail("first")
        }
        let other = String(repeating: "cd", count: 32)
        guard case .accepted(let t2, true) = trust.accept(deviceToken: other, pairCode: "654321", gate: gate, now: 1) else {
            return XCTFail("rotate")
        }
        XCTAssertNotEqual(t, t2)
        XCTAssertEqual(trust.accept(deviceToken: t, pairCode: nil, gate: gate, now: 2), .unknownDevice)
        XCTAssertEqual(trust.accept(deviceToken: t2, pairCode: nil, gate: gate, now: 3), .accepted(token: t2, issuedNew: false))
    }

    func testViewerTrustFileRoundTripAndForget() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-trust-\(UUID().uuidString).json")
        let previous = ViewerTrustFile.url
        ViewerTrustFile.url = tmp
        defer { ViewerTrustFile.url = previous; try? FileManager.default.removeItem(at: tmp) }
        ViewerTrustFile.forget()
        XCTAssertNil(ViewerTrustFile.load())
        let token = DeviceToken.generate()
        ViewerTrustFile.remember(token: token, host: "10.0.0.195", bonjour: "DexCast SM-X910", name: "SM-X910")
        XCTAssertEqual(ViewerTrustFile.load(), TrustedTablet(token: token, host: "10.0.0.195", bonjour: "DexCast SM-X910", name: "SM-X910"))
        ViewerTrustFile.remember(host: "10.0.0.200")  // keep token, update IP
        XCTAssertEqual(ViewerTrustFile.load()?.host, "10.0.0.200")
        XCTAssertEqual(ViewerTrustFile.load()?.token, token)
        ViewerTrustFile.forget()
        XCTAssertNil(ViewerTrustFile.load())
        XCTAssertFalse(DeviceToken.isWellFormed("123456"))
        XCTAssertFalse(DeviceToken.isWellFormed(String(repeating: "GG", count: 32)))
    }


    // v7.3: what the Mac's "Tablet IP" box accepts.
    func testViewerHostInput() {
        let own: Set<String> = ["10.0.0.219", "127.0.0.1", "fe80::1"]
        XCTAssertEqual(ViewerHostInput.parse("", ownAddresses: own), .automatic)
        XCTAssertEqual(ViewerHostInput.parse("  ", ownAddresses: own), .automatic)
        XCTAssertEqual(ViewerHostInput.parse("10.0.0.195", ownAddresses: own), .host("10.0.0.195", port: nil))
        XCTAssertEqual(ViewerHostInput.parse("10.0.0.195:47110", ownAddresses: own), .host("10.0.0.195", port: 47110))
        // The Mac's own ports are never the tablet's: ignore them (this exact string left the viewer on "Connecting").
        XCTAssertEqual(ViewerHostInput.parse("10.0.0.195:47100", ownAddresses: own), .host("10.0.0.195", port: nil))
        XCTAssertEqual(ViewerHostInput.parse("10.0.0.219:47100", ownAddresses: own), .ownAddress("10.0.0.219"))
        XCTAssertEqual(ViewerHostInput.parse("[fe80::1]:47110", ownAddresses: own), .ownAddress("fe80::1"))
        XCTAssertEqual(ViewerHostInput.parse("[fe80::2]:47110", ownAddresses: own), .host("fe80::2", port: 47110))
        XCTAssertEqual(ViewerHostInput.parse("fe80::2", ownAddresses: own), .host("fe80::2", port: nil))
        XCTAssertEqual(ViewerHostInput.parse("10.0.0.5:abc", ownAddresses: own), .invalid)
        XCTAssertEqual(ViewerHostInput.parse("[fe80::2", ownAddresses: own), .invalid)
        XCTAssertEqual(ViewerHostInput.parse(":47110", ownAddresses: own), .invalid)
    }
}
