import Foundation
import XCTest
@testable import DexMirrorProtocol

final class DexClapEstimateTests: XCTestCase {
    func testPCMReadsSignedLittleEndianWithoutWrappingPeaks() throws {
        let r = try XCTUnwrap(DexMicLevel.read(Data([0, 128, 255, 127, 0, 0, 0, 0]), channels: 2))
        XCTAssertEqual(r.peak, 1)
        XCTAssertEqual(r.rms, 0.707096, accuracy: 0.00001)
        XCTAssertTrue(r.clips)
        XCTAssertNil(DexMicLevel.read(Data([0, 0]), channels: 2))
        XCTAssertNil(DexMicLevel.read(Data(), channels: 1))
    }

    func testSignalsAreLocalAndExactSignedDirectionIsPreserved() {
        var t = DexClapEstimate(startedAt: 10)
        t.addAudio(at: 11.18, peak: 0.9, rms: 0.30)
        t.addVideo(at: 11.0, motion: 0.09)
        XCTAssertNil(t.result(now: 14.999))
        XCTAssertEqual(t.result(now: 15), .estimate(audioAfterVideoMs: 180))
    }

    func testAudioFirstRoundsWithoutClaimingSingleMillisecondPrecision() {
        var t = DexClapEstimate(startedAt: 10)
        t.addAudio(at: 11.0, peak: 0.9, rms: 0.30)
        t.addVideo(at: 11.174, motion: 0.09)
        XCTAssertEqual(t.result(now: 15), .estimate(audioAfterVideoMs: -170))
    }

    func testRefusesMultipleClapsOrCameraMotionAndOutOfWindowSignals() {
        var t = DexClapEstimate(startedAt: 10)
        t.addAudio(at: 11.1, peak: 0.9, rms: 0.30)
        t.addAudio(at: 12.1, peak: 0.9, rms: 0.29)
        t.addVideo(at: 11.0, motion: 0.09)
        XCTAssertEqual(t.result(now: 15), .unclear)
        var missing = DexClapEstimate(startedAt: 10)
        missing.addAudio(at: 10.1, peak: 0.9, rms: 0.30)
        missing.addVideo(at: 11, motion: 0.09)
        XCTAssertEqual(missing.result(now: 15), .unclear)
    }

    func testSeparatelyTimedEventsAreNotForcedIntoAMatch() {
        var t = DexClapEstimate(startedAt: 10)
        t.addAudio(at: 13, peak: 0.9, rms: 0.30)
        t.addVideo(at: 11, motion: 0.09)
        XCTAssertEqual(t.result(now: 15), .unclear)
    }
}
