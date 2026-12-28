import XCTest
@testable import DexMirrorProtocol

final class MixerResumeTests: XCTestCase {
    func testPickingReconnectsADeadCameraButNotALiveOne() {
        XCTAssertTrue(MixerResume.onPick(gaveUp: true, frameAge: 0.1))
        XCTAssertTrue(MixerResume.onPick(gaveUp: false, frameAge: 10))
        XCTAssertTrue(MixerResume.onPick(gaveUp: false, frameAge: nil))
        XCTAssertFalse(MixerResume.onPick(gaveUp: false, frameAge: 0.1))
    }

    func testOnlyANewShareResumesByItself() {
        XCTAssertTrue(MixerResume.onAppear(gaveUp: true, refused: false, goneFor: 5))
        XCTAssertFalse(MixerResume.onAppear(gaveUp: true, refused: false, goneFor: 0.8))
        XCTAssertFalse(MixerResume.onAppear(gaveUp: true, refused: false, goneFor: nil))
        XCTAssertFalse(MixerResume.onAppear(gaveUp: true, refused: true, goneFor: 5))
        XCTAssertFalse(MixerResume.onAppear(gaveUp: false, refused: false, goneFor: 5))
    }
}
