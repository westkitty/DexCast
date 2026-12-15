import XCTest
@testable import DexMirrorProtocol

/// Confidence release, everyday studio models: swap (Q09), look clipboard (Q10), stacking (Q22), duplicate (Q23),
/// align/distribute/match (Q24), safe guides (Q25), look presets (Q28), source replacement (Q29), scene library
/// (M01/Q31), draft summary (Q32), previous-scene recall (Q33), tally (Q16), device registry (M04/Q11/Q12).
final class StudioEditTests: XCTestCase {
    func pip(_ n: Int) -> MixScene {
        var s = MixScene(); s.layout = .pip; s.transition = .cut
        for i in 0..<n { s.slots[i] = "cam\(i)" }
        return s
    }

    // MARK: Q09

    func testSwapMovesCamerasButLooksStayWithTiles() {
        var s = pip(2)
        var l = TileLook(); l.brightness = 0.3
        s.setLook(0, l)
        XCTAssertTrue(TileAssign.swap(&s, 0, 1))
        XCTAssertEqual(s.slots[0], "cam1"); XCTAssertEqual(s.slots[1], "cam0")
        XCTAssertEqual(s.look(0).brightness, 0.3)
        XCTAssertFalse(TileAssign.swap(&s, 0, 0))
        XCTAssertFalse(TileAssign.swap(&s, 5, 6))   // both empty
    }

    func testSwapWithEmptyTileKeepsGeometry() {
        var s = MixScene(); s.layout = .sideBySide; s.slots[0] = "a"
        XCTAssertTrue(TileAssign.swap(&s, 0, 1))
        XCTAssertEqual(s.slots[1], "a"); XCTAssertNil(s.slots[0])
        XCTAssertEqual(s.visibleSlots().count, 2)    // the empty tile is kept as a placeholder
    }

    // MARK: Q10

    func testPasteOnlyChosenPartsAndNeverHidden() {
        var src = TileLook(); src.brightness = 0.2; src.cropLeft = 0.1; src.rotation = 90; src.zoom = 2; src.hidden = true
        var dst = TileLook(); dst.hidden = false
        let clip = LookClipboard(look: src, parts: [.color])
        let out = clip.paste(onto: dst)
        XCTAssertEqual(out.brightness, 0.2)
        XCTAssertEqual(out.cropLeft, 0); XCTAssertEqual(out.rotation, 0); XCTAssertEqual(out.zoom, 1)
        XCTAssertFalse(out.hidden)
        dst.hidden = true
        let all = LookClipboard(look: src).paste(onto: dst)
        XCTAssertEqual(all.cropLeft, 0.1); XCTAssertEqual(all.rotation, 90); XCTAssertEqual(all.zoom, 2)
        XCTAssertTrue(all.hidden)
    }

    // MARK: Q22

    func testRestackKeepsEachWindowsGeometry() {
        var s = pip(3)
        let before = MixEdit.pipRects(s)          // insets cam1, cam2
        XCTAssertEqual(PipEditor.stackPosition(s, slot: 1)?.index, 1)
        XCTAssertTrue(PipEditor.restack(&s, slot: 1, .front))
        XCTAssertEqual(Array(s.visibleSlots().dropFirst()), [2, 1])
        let after = MixEdit.pipRects(s)
        XCTAssertEqual(after[1], before[0], "cam1's window keeps its place")
        XCTAssertEqual(after[0], before[1])
        XCTAssertEqual(PipEditor.stackPosition(s, slot: 1)?.index, 2)
        XCTAssertFalse(PipEditor.restack(&s, slot: 1, .forward), "already on top")
        XCTAssertTrue(PipEditor.restack(&s, slot: 1, .back))
        XCTAssertEqual(MixEdit.pipRects(s), before)
    }

    func testRestackRefusesLockedMainAndNonPip() {
        var s = pip(3)
        s.setLocked(1, true)
        XCTAssertFalse(PipEditor.restack(&s, slot: 1, .front))
        XCTAssertFalse(PipEditor.restack(&s, slot: 0, .front))   // main picture is not an inset
        var g = s; g.layout = .grid
        XCTAssertFalse(PipEditor.restack(&g, slot: 2, .back))
        XCTAssertNil(PipEditor.stackPosition(g, slot: 2))
    }

    func testOrderDecodesFromOldScenesAndRoundTrips() throws {
        var s = pip(3); s.order = [2, 1]
        let d = try JSONEncoder().encode(s)
        XCTAssertEqual(try JSONDecoder().decode(MixScene.self, from: d).order, [2, 1])
        let old = try JSONDecoder().decode(MixScene.self, from: Data(#"{"layout":"pip","slots":["a","b",null,null,null,null,null,null,null]}"#.utf8))
        XCTAssertNil(old.order)
    }

    // MARK: Q23

    func testDuplicateUsesSameSourceAndLookInFreeSlot() {
        var s = pip(2)
        var l = TileLook(); l.saturation = 0.5; s.setLook(1, l)
        guard let n = TileAssign.duplicate(&s, slot: 1) else { return XCTFail("no slot") }
        XCTAssertEqual(s.slots[n], "cam1")
        XCTAssertEqual(s.look(n).saturation, 0.5)
        XCTAssertEqual(s.visibleSlots().last, n, "copy goes on top")
        let rects = MixEdit.pipRects(s)
        XCTAssertEqual(rects.count, 2)
        XCTAssertNotEqual(rects[0], rects[1], "copy is offset so both are visible")
        for r in rects { XCTAssertTrue(r.x >= 0 && r.y >= 0 && r.x + r.w <= 1 && r.y + r.h <= 1) }
    }

    func testDuplicateRefusesWhenFullOrSingle() {
        var single = MixScene(); single.slots[0] = "a"
        XCTAssertNil(TileAssign.duplicate(&single, slot: 0))
        var sbs = MixScene(); sbs.layout = .sideBySide; sbs.slots[0] = "a"; sbs.slots[1] = "b"
        XCTAssertNil(TileAssign.duplicate(&sbs, slot: 0))
        var empty = pip(1)
        XCTAssertNil(TileAssign.duplicate(&empty, slot: 4))
    }

    // MARK: Q24

    func threeInsets() -> MixScene {
        var s = pip(4)
        var p = s.currentParams
        p.pip = [MixRect(x: 0.05, y: 0.1, w: 0.2, h: 0.2), MixRect(x: 0.3, y: 0.5, w: 0.25, h: 0.25), MixRect(x: 0.7, y: 0.3, w: 0.2, h: 0.2)]
        s.currentParams = p
        return s
    }

    func testAlignToReference() {
        var s = threeInsets()
        XCTAssertTrue(PipEditor.align(&s, slots: [1, 2, 3], .top))
        let r = MixEdit.pipRects(s)
        XCTAssertEqual(r[1].y, 0.1, accuracy: 1e-9); XCTAssertEqual(r[2].y, 0.1, accuracy: 1e-9)
        XCTAssertEqual(r[0].x, 0.05, "reference doesn't move")
        XCTAssertFalse(PipEditor.align(&s, slots: [1, 2, 3], .top), "already aligned")
        XCTAssertFalse(PipEditor.align(&s, slots: [1], .left), "needs two")
    }

    func testAlignSkipsLockedAndClamps() {
        var s = threeInsets(); s.setLocked(2, true)
        let before = MixEdit.pipRects(s)
        XCTAssertTrue(PipEditor.align(&s, slots: [3, 2, 1], .right))
        let r = MixEdit.pipRects(s)
        XCTAssertEqual(r[1], before[1], "locked inset stays")
        XCTAssertEqual(r[0].x + r[0].w, 0.9, accuracy: 1e-9)
        for x in r { XCTAssertLessThanOrEqual(x.x + x.w, 1 + 1e-9); XCTAssertGreaterThanOrEqual(x.x, 0) }
    }

    func testDistributeEqualGaps() {
        var s = threeInsets()
        XCTAssertTrue(PipEditor.distribute(&s, slots: [1, 2, 3], horizontal: true))
        let r = MixEdit.pipRects(s)
        let g1 = r[1].x - (r[0].x + r[0].w), g2 = r[2].x - (r[1].x + r[1].w)
        XCTAssertEqual(g1, g2, accuracy: 1e-9)
        XCTAssertEqual(r[0].x, 0.05, accuracy: 1e-9); XCTAssertEqual(r[2].x, 0.7, accuracy: 1e-9)
        XCTAssertFalse(PipEditor.distribute(&s, slots: [1, 2], horizontal: true))
    }

    func testMatchSize() {
        var s = threeInsets()
        XCTAssertTrue(PipEditor.matchSize(&s, slots: [2, 1, 3]))
        let r = MixEdit.pipRects(s)
        for x in r { XCTAssertEqual(x.w, 0.25, accuracy: 1e-9); XCTAssertEqual(x.h, 0.25, accuracy: 1e-9) }
        XCTAssertLessThanOrEqual(r[2].x + r[2].w, 1 + 1e-9)
    }

    // MARK: Q25

    func testSafeGuidesAreCentredInsideOutput() {
        for g in SafeGuide.allCases {
            let k = g.keep
            XCTAssertEqual(k.midX, 0.5, accuracy: 1e-9, g.rawValue)
            XCTAssertTrue(k.x >= 0 && k.x + k.w <= 1 && k.y >= 0 && k.y + k.h <= 1)
        }
        XCTAssertEqual(SafeGuide.square.keep.w * 1920, 1080, accuracy: 1e-6)
        XCTAssertEqual(SafeGuide.aspect4x3.keep.w * 1920, 1440, accuracy: 1e-6)
        XCTAssertTrue(SafeGuide.portrait9x16.isMask); XCTAssertFalse(SafeGuide.titleSafe.isMask)
    }

    // MARK: Q28

    func testLookPresetsSaveRenameApplyKeepHidden() {
        var lib = LookPresetLibrary()
        var l = TileLook(); l.warmth = 0.4; l.hidden = true
        XCTAssertFalse(lib.save("  ", l))
        XCTAssertTrue(lib.save("Warm", l))
        XCTAssertFalse(lib.presets[0].look.hidden, "hidden is never stored in a preset")
        XCTAssertTrue(lib.save("warm", l)); XCTAssertEqual(lib.presets.count, 1, "same name replaces")
        lib.save("Cool", TileLook())
        XCTAssertFalse(lib.rename("Cool", to: "WARM"), "names stay unique")
        XCTAssertTrue(lib.rename("Cool", to: "Cold"))
        var target = TileLook(); target.hidden = true
        XCTAssertEqual(lib.apply("warm", to: target)?.warmth, 0.4)
        XCTAssertEqual(lib.apply("warm", to: target)?.hidden, true)
        XCTAssertNil(lib.apply("nope", to: target))
        lib.remove("Cold"); XCTAssertEqual(lib.presets.count, 1)
    }

    // MARK: Q32 / Q33

    func testDraftSummary() {
        let live = pip(2)
        XCTAssertEqual(SceneDiff.summary(live: live, draft: live), [])
        var d = live; d.slots[1] = "other"; d.layout = .sideBySide
        var l = TileLook(); l.hidden = true; d.setLook(0, l)
        let lines = SceneDiff.summary(live: live, draft: d, label: { $0.uppercased() })
        XCTAssertTrue(lines.contains { $0.hasPrefix("Layout:") })
        XCTAssertTrue(lines.contains("Tile B: CAM1 → OTHER"))
        XCTAssertTrue(lines.contains { $0.contains("Look or framing: tile A") })
    }

    func testRecallTracksPreviousAndMissingSources() {
        var r = SceneRecall()
        let a = pip(2); var b = a; b.layout = .sideBySide
        r.applied(old: MixScene(), new: a)
        XCTAssertNil(r.previous, "an empty scene is not worth recalling")
        r.applied(old: a, new: a); XCTAssertNil(r.previous)
        r.applied(old: a, new: b)
        XCTAssertEqual(r.previous, a)
        XCTAssertEqual(r.missing(available: ["cam0"]), ["cam1"])
        XCTAssertEqual(r.missing(available: ["cam0", "cam1"]), [])
    }

    // MARK: Q16

    func testTally() {
        let live = pip(2)
        var draft = live; draft.slots[1] = "new"
        XCTAssertEqual(Tally.of(slot: 0, live: live, draft: draft, studio: true, age: 0.1, available: true), .live)
        XCTAssertEqual(Tally.of(slot: 1, live: live, draft: draft, studio: true, age: 0.1, available: true), .preview)
        XCTAssertEqual(Tally.of(slot: 1, live: live, draft: draft, studio: true, age: 1.5, available: true), .frozen)
        XCTAssertEqual(Tally.of(slot: 1, live: live, draft: draft, studio: true, age: 5, available: true), .reconnecting)
        XCTAssertEqual(Tally.of(slot: 1, live: live, draft: draft, studio: true, age: nil, available: true), .reconnecting)
        XCTAssertEqual(Tally.of(slot: 1, live: live, draft: draft, studio: true, age: 0.1, available: false), .unavailable)
        XCTAssertEqual(Tally.of(slot: 5, live: live, draft: draft, studio: true, age: 0.1, available: true), .idle)
        var hid = draft; var l = TileLook(); l.hidden = true; hid.setLook(0, l)
        XCTAssertEqual(Tally.of(slot: 0, live: live, draft: hid, studio: true, age: 0.1, available: true), .hidden)
    }

    // MARK: M04 / Q11 / Q12

    func testRegistryNicknamesFollowIdNotAddress() {
        var r = DeviceRegistry()
        r.seen("Pixel-7", address: "10.0.0.5", roles: ["camera"])
        r.setNickname("Pixel-7", "  Desk phone ")
        r.seen("Pixel-7", address: "10.0.0.9", roles: ["input"])
        XCTAssertEqual(r.label("Pixel-7", fallback: "x"), "Desk phone")
        XCTAssertEqual(r.record("Pixel-7")?.roles, ["camera", "input"])
        XCTAssertEqual(r.record("Pixel-7")?.lastAddress, "10.0.0.9")
        r.setNickname("Pixel-7", "")
        XCTAssertEqual(r.label("Pixel-7", fallback: "Pixel 7"), "Pixel 7")
        r.setNickname("T", String(repeating: "x", count: 100))
        XCTAssertEqual(r.record("T")?.nickname?.count, 40)
    }

    func testFavoritesFirstNothingHidden() {
        var r = DeviceRegistry()
        r.toggleFavorite("b"); r.toggleFavorite("c"); r.used("c")
        XCTAssertEqual(r.sorted(["a", "b", "c", "d"]), ["c", "b", "a", "d"])
        r.toggleFavorite("b")
        XCTAssertEqual(r.sorted(["a", "b", "c", "d"]), ["c", "a", "b", "d"])
        let d = try! JSONEncoder().encode(r)
        XCTAssertEqual(try! JSONDecoder().decode(DeviceRegistry.self, from: d), r)
    }

    // MARK: M01 / Q31

    func testLibraryNamesPinRecentDeleteRestore() {
        var lib = SceneLibrary()
        var brb = pip(2); brb.overlays = MixOverlays(); brb.overlays?.brbCard = MixOverlays.BRBCard(enabled: true)
        let a = lib.add("Desk", brb)
        XCTAssertNil(lib.scenes[0].scene.overlays?.brbCard?.enabled, "break card never saved as on")
        let b = lib.add("desk", pip(1))
        XCTAssertEqual(b.name, "desk 2")
        XCTAssertFalse(lib.rename(b.id, "DESK"))
        XCTAssertTrue(lib.rename(b.id, "Talk"))
        lib.togglePin(b.id)
        XCTAssertEqual(lib.pinned.map(\.id), [b.id])
        lib.markApplied(a.id); lib.markApplied(b.id); lib.markApplied(a.id)
        XCTAssertEqual(lib.recentScenes.map(\.id), [a.id, b.id])
        lib.delete(a.id)
        XCTAssertEqual(lib.scenes.count, 1); XCTAssertEqual(lib.trash.count, 1)
        XCTAssertEqual(lib.recentScenes.map(\.id), [b.id])
        lib.add("Desk", pip(1))
        XCTAssertTrue(lib.restore(a.id))
        XCTAssertEqual(lib.scenes.last?.name, "Desk 2", "restore never overwrites")
        let c = lib.duplicate(b.id)
        XCTAssertEqual(c?.name, "Talk copy")
        lib.move(c!.id, by: -10); XCTAssertEqual(lib.scenes.first?.id, c!.id)
    }

    func testExportImportNeverOverwritesAndOldFilesLoad() throws {
        var lib = SceneLibrary()
        let a = lib.add("Desk", pip(2)); lib.togglePin(a.id)
        let data = try lib.export()
        XCTAssertEqual(try lib.importScenes(data), 1)
        XCTAssertEqual(lib.scenes.map(\.name), ["Desk", "Desk 2"])
        XCTAssertNotEqual(lib.scenes[0].id, lib.scenes[1].id)
        XCTAssertNil(lib.scenes[1].pinned)
        XCTAssertThrowsError(try lib.importScenes(Data("not json".utf8)))
        XCTAssertEqual(lib.scenes.count, 2, "a bad file changes nothing")
        let old = try JSONDecoder().decode(SceneLibrary.self, from: Data(#"{"scenes":[]}"#.utf8))
        XCTAssertEqual(old.schemaVersion, SceneLibrary.schema)
    }

    func testExamplesOnlyForAvailableSourcesAndNeverOverwrite() {
        var lib = SceneLibrary()
        lib.add("Desk", pip(1))
        lib.addExamples(phone: "android:p", tablet: nil, macCam: "mac-cam:x", screen: nil)
        let names = lib.scenes.map(\.name)
        XCTAssertEqual(names.filter { $0 == "Desk" }.count, 1)
        XCTAssertTrue(names.contains("Dexter Cam"))
        XCTAssertFalse(names.contains("Conversation"), "needs a tablet")
        XCTAssertEqual(lib.scenes.first { $0.name == "Dexter Cam" }?.example, true)
    }

    // MARK: Q29

    func testReplaceSourceKeepsLookAndGeometry() {
        var s = pip(2); var l = TileLook(); l.zoom = 1.5; s.setLook(1, l)
        let avail = ["android:x", "cam0", "mac-cam:y", "android:z"]
        XCTAssertEqual(SourceReplacement.missing(s, available: Set(avail)), ["cam1"])
        XCTAssertEqual(SourceReplacement.candidates(for: "android:q", in: s, available: avail), ["android:x", "android:z", "mac-cam:y"])
        let r = SourceReplacement.replace(s, "cam1", with: "android:x")
        XCTAssertEqual(r.slots[1], "android:x"); XCTAssertEqual(r.look(1).zoom, 1.5)
        XCTAssertEqual(MixEdit.pipRects(r), MixEdit.pipRects(s))
        XCTAssertEqual(s.slots[1], "cam1", "original untouched")
    }
}

final class CommandSearchTests: XCTestCase {
    let cmds = [PaletteCommand(path: "Studio ▸ Go Live", shortcut: "⇧⌘↩"), PaletteCommand(path: "Studio ▸ Privacy (hide all cameras)"),
                PaletteCommand(path: "Tile ▸ Lock or Unlock Tile", enabled: false), PaletteCommand(path: "Layout ▸ Picture in picture"),
                PaletteCommand(path: "Scenes ▸ Save Current Scene As…")]

    func testEmptyQueryKeepsMenuOrder() { XCTAssertEqual(CommandSearch.rank(cmds, query: " "), cmds) }

    func testPrefixBeatsSubstringAndFuzzy() {
        XCTAssertEqual(CommandSearch.rank(cmds, query: "go").first?.title, "Go Live")
        XCTAssertEqual(CommandSearch.rank(cmds, query: "priv").first?.title, "Privacy (hide all cameras)")
        XCTAssertEqual(CommandSearch.rank(cmds, query: "scene").first?.title, "Save Current Scene As…")
        XCTAssertTrue(CommandSearch.rank(cmds, query: "pip").contains { $0.title == "Picture in picture" }, "in-order letters")
        XCTAssertTrue(CommandSearch.rank(cmds, query: "zzz").isEmpty)
    }

    func testDisabledSortAfterEnabled() {
        let r = CommandSearch.rank(cmds, query: "l")
        let firstDisabled = r.firstIndex { !$0.enabled }!
        XCTAssertTrue(r[firstDisabled...].allSatisfy { !$0.enabled })
    }
}
