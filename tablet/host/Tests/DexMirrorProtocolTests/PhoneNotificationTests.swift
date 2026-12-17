import XCTest
@testable import DexMirrorProtocol

/// Phone notifications in the Mac View window (protocol 1.5 B, negotiated with the "notify" feature).
final class PhoneNotificationTests: XCTestCase {
    private func body(_ s: String) -> Data { Data(s.utf8) }

    func testParsesWhatAndroidSends() {
        // Byte-for-byte what Android's PhoneNotification.encode() writes with org.json.
        let json = #"{"type":"notif-post","key":"0|com.whatsapp|1|null|10123","pkg":"com.whatsapp","app":"WhatsApp","title":"Sam","text":"On my way","canReply":true,"when":1765000000000,"icon":"iVBORw0KGgo="}"#
        guard case .post(let n)? = PhoneEvent.parse(body(json)) else { return XCTFail("not a post") }
        XCTAssertEqual(n.key, "0|com.whatsapp|1|null|10123")
        XCTAssertEqual(n.app, "WhatsApp")
        XCTAssertEqual(n.headline, "Sam")
        XCTAssertEqual(n.text, "On my way")
        XCTAssertTrue(n.canReply)
        XCTAssertEqual(n.whenMs, 1_765_000_000_000)
        XCTAssertEqual(n.icon, "iVBORw0KGgo=")
        XCTAssertEqual(PhoneEvent.parse(body(#"{"type":"notif-remove","key":"k1"}"#)), .remove(key: "k1"))
    }

    func testCleansAndRejectsLikeAndroid() {
        let long = String(repeating: "x", count: 1500)
        let json = #"{"type":"notif-post","key":"k","pkg":"com.a","title":"  two\nlines\u0007 ","text":""# + long + #""}"#
        guard case .post(let n)? = PhoneEvent.parse(body(json)) else { return XCTFail("not a post") }
        XCTAssertEqual(n.title, "two lines")
        XCTAssertEqual(n.text.count, PhoneNotify.maxText)
        XCTAssertEqual(n.app, "com.a", "no app name: the package stands in")
        XCTAssertFalse(n.canReply)
        // Nothing to show, a bad package, a control character in the key, a bad icon.
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"notif-post","key":"k","pkg":"com.a","title":" ","text":""}"#)))
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"notif-post","key":"k","pkg":"com a!","title":"t"}"#)))
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"notif-post","key":"a\u0001b","pkg":"com.a","title":"t"}"#)))
        guard case .post(let i)? = PhoneEvent.parse(body(#"{"type":"notif-post","key":"k","pkg":"com.a","title":"t","icon":"<svg>"}"#)) else { return XCTFail() }
        XCTAssertNil(i.icon)
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"notif-remove","key":""}"#)))
    }

    func testOtherMessagesFallThrough() {
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"clipboard","text":"notif-post"}"#)), "plain clipboard follows the sharing setting")
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"ping","t":1}"#)))
        XCTAssertNil(PhoneEvent.parse(body("not json notif-")))
        XCTAssertEqual(PhoneEvent.parse(body(#"{"type":"clipboard","text":"hello","push":true}"#)), .clipboardPush("hello"))
        XCTAssertNil(PhoneEvent.parse(body(#"{"type":"clipboard","text":"","push":true}"#)))
        // The 1.x parser still reads a pushed clipboard (older viewers just apply their setting).
        XCTAssertEqual(try ControlMessage.parse(body(#"{"type":"clipboard","text":"hello","push":true}"#)), .clipboard("hello"))
    }

    func testAnswersAreFramedJSONAndroidReads() throws {
        let r = try XCTUnwrap(PhoneAnswer.reply(key: "k1", text: "  thanks \n"))
        var d = StreamDeframer(width: .u32)
        let msg = try XCTUnwrap(try d.push(r).first)
        XCTAssertEqual(String(decoding: msg, as: UTF8.self), #"{"key":"k1","text":"thanks","type":"notif-reply"}"#)
        let x = try XCTUnwrap(PhoneAnswer.dismiss(key: "k1"))
        XCTAssertEqual(String(decoding: try XCTUnwrap(try d.push(x).first), as: UTF8.self), #"{"key":"k1","type":"notif-dismiss"}"#)
        XCTAssertNil(PhoneAnswer.reply(key: "k1", text: "   "))
        XCTAssertNil(PhoneAnswer.dismiss(key: ""))
        let big = try XCTUnwrap(PhoneAnswer.reply(key: "k", text: String(repeating: "y", count: 5000)))
        let o = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(try d.push(big).first)) as? [String: String])
        XCTAssertEqual(o["text"]?.count, PhoneNotify.maxReply)
    }

    func testInboxKeepsNewestFirstOnePerKey() {
        func n(_ k: String, _ t: String) -> PhoneEvent {
            .post(PhoneNotification.of(key: k, pkg: "com.a", app: "A", title: t, text: "", icon: nil, canReply: false, whenMs: 0)!)
        }
        var box = PhoneInbox(max: 2)
        XCTAssertTrue(box.apply(n("a", "1")))
        box.apply(n("b", "2"))
        box.apply(n("a", "3"))     // update moves it to the top, no duplicate
        XCTAssertEqual(box.items.map(\.key), ["a", "b"])
        XCTAssertEqual(box.item("a")?.title, "3")
        box.apply(n("c", "4"))     // past max: the oldest goes
        XCTAssertEqual(box.items.map(\.key), ["c", "a"])
        XCTAssertTrue(box.apply(.remove(key: "a")))
        XCTAssertFalse(box.apply(.remove(key: "zzz")))
        XCTAssertFalse(box.apply(.clipboardPush("x")))
        XCTAssertEqual(box.count, 1)
        box.clear()
        XCTAssertTrue(box.isEmpty)
    }

    func testFeatureNameMatchesAndroid() {
        XCTAssertEqual(PhoneNotify.feature, "notify")   // Android ProtoB.NOTIFY
    }
}
