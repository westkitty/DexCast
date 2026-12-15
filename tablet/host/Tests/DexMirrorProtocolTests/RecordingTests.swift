import XCTest
@testable import DexMirrorProtocol

final class RecordingTests: XCTestCase {
    private func manifest() -> RecordingManifest {
        RecordingManifest(session: "Demo", source: "Tablet", files: [.init(name: "a.mov", role: "tablet", label: "Tablet")],
                          startedAt: Date(timeIntervalSince1970: 1_800_000_000), audio: true)
    }

    func testMarkersNumberAndSortOnTheTimeline() {
        var m = manifest()
        XCTAssertEqual(m.addMarker(at: 12.5).number, 1)
        XCTAssertEqual(m.addMarker(at: 3, name: "  Intro  ").label, "2. Intro")
        XCTAssertEqual(m.addMarker(at: -1, name: "").seconds, 0, "clamped; empty name is numbered only")
        XCTAssertEqual(m.markers.map(\.number), [3, 2, 1])
        XCTAssertNil(m.markers[0].name)
        XCTAssertEqual(m.markerText().split(separator: "\n").first, "00:00:00.0  Marker 3")
        XCTAssertEqual(RecordingManifest.timecode(3723.25), "01:02:03.2")
    }

    func testManifestRoundTripAndSchemaGuard() throws {
        var m = manifest(); m.addMarker(at: 1, name: "x"); m.finish(at: Date(timeIntervalSince1970: 1_800_000_060), duration: 59.9)
        let back = try XCTUnwrap(RecordingManifest.decode(XCTUnwrap(m.encoded())))
        XCTAssertEqual(back, m)
        var future = m; future.schema = RecordingManifest.currentSchema + 1
        XCTAssertNil(RecordingManifest.decode(future.encoded()!), "a newer format is not misread")
        XCTAssertEqual(RecordingManifest.sidecarName(for: "DexCast Tablet 2026.mov"), "DexCast Tablet 2026.dexcast.json")
    }

    func testDiskAdmission() {
        XCTAssertNil(DiskAdmission.check(freeBytes: 50_000_000_000))
        XCTAssertNotNil(DiskAdmission.check(freeBytes: 1_000_000_000))
        XCTAssertNotNil(DiskAdmission.check(freeBytes: nil), "unknown free space is not admitted")
        XCTAssertTrue(DiskAdmission.shouldStop(freeBytes: 100_000_000))
        XCTAssertFalse(DiskAdmission.shouldStop(freeBytes: nil), "an unreadable value never stops a recording by itself")
    }

    func testEntryStatusIsHonest() {
        var m = manifest()
        let d = Date()
        XCTAssertEqual(RecordingEntry(title: "t", location: "/x", manifest: m, bytes: 1, modified: d, present: ["a.mov"], active: false).status, .incomplete)
        XCTAssertEqual(RecordingEntry(title: "t", location: "/x", manifest: m, bytes: 1, modified: d, present: ["a.mov"], active: true).status, .recording)
        m.finish(at: d, duration: 1)
        XCTAssertEqual(RecordingEntry(title: "t", location: "/x", manifest: m, bytes: 1, modified: d, present: ["a.mov"], active: false).status, .complete)
        XCTAssertEqual(RecordingEntry(title: "t", location: "/x", manifest: m, bytes: 1, modified: d, present: [], active: false).status, .missingFiles(["a.mov"]))
        XCTAssertEqual(RecordingEntry(title: "t", location: "/x", manifest: nil, bytes: 1, modified: d, present: [], active: false).status, .noDetails)
    }

    func testSearchCoversMarkersAndLabels() {
        var m = manifest(); m.addMarker(at: 2, name: "Dexter waves")
        let e = RecordingEntry(title: "DexCast Tablet 2026-12-01", location: "/x", manifest: m, bytes: 1, modified: Date(), present: [], active: false)
        XCTAssertTrue(e.matches("dexter"))
        XCTAssertTrue(e.matches("tablet waves"))
        XCTAssertFalse(e.matches("zoom"))
        XCTAssertTrue(e.matches("  "))
        let older = RecordingEntry(title: "old", location: "/y", manifest: nil, bytes: 1, modified: Date(timeIntervalSince1970: 0), present: [], active: false)
        XCTAssertEqual(RecordingEntry.sorted([older, e]).map(\.title).first, e.title)
    }
}
