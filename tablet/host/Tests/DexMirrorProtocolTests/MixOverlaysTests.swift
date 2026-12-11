import XCTest
@testable import DexMirrorProtocol

final class MixOverlaysTests: XCTestCase {
    func testPreOverlaySceneLoadsWithoutAnyOverlay() throws {
        let scene811 = #"{"layout":"pip","slots":["android:DexCast SM-X910","screen",null,null,null,null,null,null,null],"program":0,"corner":"bottom-right","transition":"cut","framing":{},"params":{},"looks":{"0":{"zoom":1.6}}}"#
        let scene = try JSONDecoder().decode(MixScene.self, from: Data(scene811.utf8))
        XCTAssertNil(scene.overlays)
        XCTAssertEqual(scene.layout, .pip)
        XCTAssertEqual(scene.slots.count, 9)
        XCTAssertEqual(scene.look(0).zoom, 1.6)
    }

    func testOptionalOverlayFieldsAndBRBStayIndependentOfDraft() throws {
        var scene = MixScene()
        scene.overlays = MixOverlays(brbCard: .init(headline: "Back shortly"))
        let data = try JSONEncoder().encode(scene)
        XCTAssertEqual(try JSONDecoder().decode(MixScene.self, from: data), scene)
        var studio = StudioModeState(scene: scene)
        studio.setEnabled(true)
        scene.overlays?.brbCard?.headline = "Draft copy"
        studio.edit(scene)
        studio.setBRB(true)
        XCTAssertEqual(studio.liveScene.overlays?.brbCard, .init(headline: "Back shortly", enabled: true))
        XCTAssertEqual(studio.draftScene.overlays?.brbCard, .init(headline: "Draft copy", enabled: true))
        studio.setBRB(false)
        XCTAssertNil(studio.liveScene.overlays?.brbCard?.enabled)
        XCTAssertTrue(studio.hasPendingChanges)
    }
}
