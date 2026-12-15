import XCTest
@testable import DexMirrorProtocol

/// DexCast v7, protocol 1.5 B: the phone as a remote for the Mac.
final class RemoteTests: XCTestCase {
    private func hello(proto: Int, remote: Bool?) -> ControlMessage.Hello {
        ControlMessage.Hello(proto: proto, pairCode: "123456", name: "SM-G996U", maxWidth: 0, maxHeight: 0, maxFps: 0,
                             transport: .udp, remote: remote)
    }

    func testRemoteHelloNeedsProto5AndTabletKeeps1to4() {
        XCTAssertEqual(Proto15B.classify(hello(proto: 5, remote: true)), .remote)
        XCTAssertEqual(Proto15B.classify(hello(proto: 4, remote: true)), .unsupported)
        XCTAssertEqual(Proto15B.classify(hello(proto: 4, remote: nil)), .viewer)
        XCTAssertEqual(Proto15B.classify(hello(proto: 1, remote: false)), .viewer)
        XCTAssertEqual(Proto15B.classify(hello(proto: 5, remote: nil)), .unsupported)
    }

    func testRemoteHelloParsesFromPhoneJSON() throws {
        let json = #"{"type":"hello","hello":{"proto":5,"remote":true,"pairCode":"123456","name":"SM-G996U","maxWidth":0,"maxHeight":0,"maxFps":0,"transport":"udp","peerId":"abcdef0123"}}"#
        guard case .hello(let h) = try ControlMessage.parse(Data(json.utf8)) else { return XCTFail("not hello") }
        XCTAssertEqual(h.remote, true)
        XCTAssertEqual(Proto15B.classify(h), .remote)
    }

    func testPadMessagesRoundTrip() throws {
        for m: ControlMessage in [.pad(dx: 12.5, dy: -3), .padClick(button: "right", phase: "click"), .padClick(button: "left", phase: "down")] {
            XCTAssertEqual(try ControlMessage.parse(m.json()), m)
        }
        let raw = #"{"type":"pad","dx":4,"dy":-2}"#
        XCTAssertEqual(try ControlMessage.parse(Data(raw.utf8)), .pad(dx: 4, dy: -2))
        let click = #"{"type":"pad-click"}"#
        XCTAssertEqual(try ControlMessage.parse(Data(click.utf8)), .padClick(button: "left", phase: "click"))
    }

    func testOnlyInputIsAllowedFromARemote() {
        XCTAssertTrue(Proto15B.allowedFromRemote(.pad(dx: 1, dy: 1)))
        XCTAssertTrue(Proto15B.allowedFromRemote(.key("enter")))
        XCTAssertTrue(Proto15B.allowedFromRemote(.text("hi")))
        XCTAssertTrue(Proto15B.allowedFromRemote(.wheel(x: 0.5, y: 0.5, stream: 0, dx: 0, dy: 0.1)))
        XCTAssertFalse(Proto15B.allowedFromRemote(.displayMode(extend: true)))
        XCTAssertFalse(Proto15B.allowedFromRemote(.select(mode: .both, stream: 0)))
        XCTAssertFalse(Proto15B.allowedFromRemote(.wake))
    }

    func testPadMoveClampsToDisplaysAndStep() {
        let b = InputMath.Rect(x: 0, y: 0, width: 1440, height: 900)
        let a = RemotePad.move(x: 100, y: 100, dx: 10, dy: -20, bounds: b)
        XCTAssertEqual(a.x, 110); XCTAssertEqual(a.y, 80)
        let edge = RemotePad.move(x: 1430, y: 5, dx: 500, dy: -500, bounds: b)
        XCTAssertEqual(edge.x, 1439); XCTAssertEqual(edge.y, 0)
        let huge = RemotePad.move(x: 0, y: 0, dx: 1e9, dy: .nan, bounds: InputMath.Rect(x: 0, y: 0, width: 10000, height: 10000))
        XCTAssertEqual(huge.x, RemotePad.maxStep); XCTAssertEqual(huge.y, 0)
    }

    func testUnionOfDisplays() {
        let u = RemotePad.union([InputMath.Rect(x: 0, y: 0, width: 1440, height: 900),
                                 InputMath.Rect(x: -1920, y: -180, width: 1920, height: 1080)])
        XCTAssertEqual(u, InputMath.Rect(x: -1920, y: -180, width: 3360, height: 1080))
        XCTAssertNil(RemotePad.union([]))
    }

    func testTextChunksAre20Utf16Units() {
        let c = RemotePad.textChunks(String(repeating: "a", count: 45))
        XCTAssertEqual(c.map(\.count), [20, 20, 5])
        XCTAssertEqual(RemotePad.textChunks("😀").first?.count, 2)
        XCTAssertEqual(RemotePad.textChunks(String(repeating: "b", count: 5000)).reduce(0) { $0 + $1.count }, RemotePad.maxText)
    }

    func testMacKeys() {
        XCTAssertEqual(MacKeys.press(for: "enter"), .init(36))
        XCTAssertEqual(MacKeys.press(for: "paste"), .init(9, command: true))
        XCTAssertEqual(MacKeys.press(for: "shiftLeft"), .init(123, shift: true))
        XCTAssertNil(MacKeys.press(for: "rm -rf"))
    }

    func testRemoteTrustFileIsSeparateFromTablet() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-remote-\(UUID().uuidString)")
        let oldHost = HostTrustFile.url, oldRemote = RemoteTrustFile.url
        defer { HostTrustFile.url = oldHost; RemoteTrustFile.url = oldRemote; try? FileManager.default.removeItem(at: dir) }
        HostTrustFile.url = dir.appendingPathComponent("host-trust.json")
        RemoteTrustFile.url = dir.appendingPathComponent("remote-trust.json")
        let tablet = String(repeating: "a", count: 64), phone = String(repeating: "b", count: 64)
        HostTrustFile.save(.init(token: tablet, name: "Tab"))
        RemoteTrustFile.save(.init(token: phone, name: "Phone"))
        XCTAssertEqual(HostTrustFile.load()?.token, tablet)
        XCTAssertEqual(RemoteTrustFile.load()?.token, phone)
        RemoteTrustFile.forget()
        XCTAssertNil(RemoteTrustFile.load())
        XCTAssertEqual(HostTrustFile.load()?.token, tablet)
    }
}
