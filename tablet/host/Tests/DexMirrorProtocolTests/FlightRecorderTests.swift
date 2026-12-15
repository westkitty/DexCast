import XCTest
@testable import DexMirrorProtocol

final class FlightRecorderTests: XCTestCase {
    func testBoundedOldestFirst() {
        let r = FlightRecorder(capacity: 3)
        for i in 0..<5 { r.record(["event": "e\(i)"], now: Date(timeIntervalSince1970: Double(i))) }
        XCTAssertEqual(r.entries.map(\.event), ["e2", "e3", "e4"])
    }

    func testSecretsNeverStored() {
        let r = FlightRecorder()
        r.record(["event": "pair", "code": "123456", "pairingCode": "9999", "clipboard": "hello", "device": "SM-X910"])
        let f = r.entries[0].fields
        XCTAssertEqual(f["code"], "‹redacted›"); XCTAssertEqual(f["pairingCode"], "‹redacted›"); XCTAssertEqual(f["clipboard"], "‹redacted›")
        XCTAssertEqual(f["device"], "SM-X910")
        XCTAssertFalse(r.text().contains("123456")); XCTAssertFalse(r.text().contains("hello"))
    }

    func testLongValuesTruncated() {
        let r = FlightRecorder()
        r.record(["event": "x", "message": String(repeating: "a", count: 1000)])
        XCTAssertLessThanOrEqual(r.entries[0].fields["message"]!.count, 201)
    }

    func testReportRedactsSectionsToo() {
        let r = FlightRecorder(); r.record(["event": "mixer-truth", "state": "sendingFresh"])
        let t = DiagnosticReport.make(build: "1.0", os: "14", sections: [("Mixer", ["layout": "pip", "token": "abc"])], recorder: r)
        XCTAssertTrue(t.contains("layout: pip")); XCTAssertFalse(t.contains("abc")); XCTAssertTrue(t.contains("mixer-truth"))
    }
}
