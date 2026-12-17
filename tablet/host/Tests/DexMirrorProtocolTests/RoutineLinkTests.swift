import XCTest
@testable import DexMirrorProtocol

/// dexcast://routine/<slug> links for Shortcuts and desktop buttons.
final class RoutineLinkTests: XCTestCase {
    private let all = RoutineLibrary().all(phone: nil)
    private func pick(_ s: String) -> String? { URL(string: s).flatMap { RoutineLink.routine(for: $0, in: all) }?.id }

    func testSlugs() {
        XCTAssertEqual(RoutineLink.slug("Prepare My Call"), "prepare-my-call")
        XCTAssertEqual(RoutineLink.slug("  Sit  With—Dexter! "), "sit-with-dexter")
        XCTAssertEqual(RoutineLink.slug("***"), "")
    }

    func testBuiltInRoutinesByNameOrId() {
        XCTAssertEqual(pick("dexcast://routine/sit-with-dexter"), "sit-with-dexter")
        XCTAssertEqual(pick("dexcast://routine/prepare-my-call"), "prepare-call")
        XCTAssertEqual(pick("dexcast://routine/prepare-call"), "prepare-call")
        XCTAssertEqual(pick("dexcast://routine/tablet-remote-deck"), "tablet-deck")
        XCTAssertEqual(pick("dexcast://routine/tablet-deck"), "tablet-deck")
        XCTAssertEqual(pick("DEXCAST://Routine/Prepare-My-Call/"), "prepare-call", "case and a trailing slash don't matter")
        XCTAssertEqual(pick("dexcast://routine/prepare-my-call?from=shortcuts"), "prepare-call")
    }

    func testMalformedOrUnknownLinksAreIgnored() {
        for s in ["dexcast://routine/", "dexcast://routine", "dexcast://routine/nope", "dexcast://run/prepare-call",
                  "dexcast://routine/prepare-call/extra", "http://routine/prepare-call", "dexcast://routine/%20"] {
            XCTAssertNil(pick(s), s)
        }
        XCTAssertNil(URL(string: "dexcast://routine/phone-demonstration").flatMap { RoutineLink.routine(for: $0, in: all) },
                     "the phone demo exists only when a phone is around")
        XCTAssertEqual(URL(string: "dexcast://routine/phone-demonstration").flatMap {
            RoutineLink.routine(for: $0, in: RoutineLibrary().all(phone: "DexCast Pixel 8")) }?.id, "phone-demo")
    }

    func testSavedRoutinesAndLinks() {
        var lib = RoutineLibrary()
        lib.save(Routine(id: "custom-1", name: "Evening Stream", steps: [.openMixer]))
        let url = URL(string: RoutineLink.link(for: lib.custom[0]))!
        XCTAssertEqual(url.absoluteString, "dexcast://routine/evening-stream")
        XCTAssertEqual(RoutineLink.routine(for: url, in: lib.all(phone: nil))?.id, "custom-1")
        XCTAssertEqual(RoutineLink.link(for: .sitWithDexter), "dexcast://routine/sit-with-dexter")
    }
}
