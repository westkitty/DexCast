import XCTest
@testable import DexMirrorProtocol

final class MicRoutingTests: XCTestCase {
    func testPlaysOnlyTheChosenDeviceToAChosenOutputAndFailsClosed() {
        var r = MicRouting(source: "android:Phone", outputUID: "BlackHole2ch_UID", outputName: "BlackHole 2ch")
        XCTAssertTrue(r.shouldPlay(from: "android:Phone"))
        XCTAssertFalse(r.shouldPlay(from: "android:Tab"), "one microphone at a time")
        r.privacy = true
        XCTAssertFalse(r.shouldPlay(from: "android:Phone"), "Privacy silences the microphone too")
        r.privacy = false; r.rehearsal = true
        XCTAssertFalse(r.shouldPlay(from: "android:Phone"))
        XCTAssertFalse(MicRouting(source: "android:Phone").shouldPlay(from: "android:Phone"), "nothing plays until an output is chosen")
    }

    func testStatusNamesEachMissingPiece() {
        XCTAssertNil(MicRouting().status(sourceName: nil, packetAge: nil))
        XCTAssertTrue(MicRouting(source: "a").status(sourceName: "Phone", packetAge: 0.1)!.contains("choose where"))
        let r = MicRouting(source: "a", outputUID: "u", outputName: "BlackHole 2ch")
        XCTAssertTrue(r.status(sourceName: "Phone", packetAge: nil)!.contains("no sound arriving"))
        XCTAssertTrue(r.status(sourceName: "Phone", packetAge: 0.2)!.contains("pick “BlackHole 2ch”"))
        let spk = MicRouting(source: "a", outputUID: "s", outputName: "MacBook Air Speakers")
        XCTAssertTrue(spk.status(sourceName: "Phone", packetAge: 0.2)!.contains("not a call microphone"))
        var p = r; p.privacy = true
        XCTAssertTrue(p.status(sourceName: "Phone", packetAge: 0.2)!.contains("silenced by Privacy"))
    }
}
