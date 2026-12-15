# Confidence Release — requirement ledger

Statuses: NOT STARTED · IN PROGRESS · IMPLEMENTED (code in tree, compiles) · VERIFIED (automated test proves the
stated invariant) · HARDWARE UNVERIFIED (code + automated tests only; needs real Mac/Android run) · BLOCKED.

No item here has been run on real hardware. This session ran on Linux: protocol logic is tested locally with
`swift test`; macOS AppKit code is only compiled and self-tested by the `macos-host` CI job.

| ID | Requirement | Status | Evidence (source / test) | Commit | Notes / blockers |
|---|---|---|---|---|---|
| PIP | PiP grab handle (P0) | VERIFIED | PipEdit.swift `PipGrip`/`PipEditor.resolve`; PipEditTests; macOS self-test `grip WxH:` (4 sizes, 13 checks each) + output-pixel check | 0bdc940, ad2057d | CI self-test drives the overlay with synthetic events; real trackpad untested |
| Q01 | Smart snapping | VERIFIED | `MixSnap` targets/move/resize; PipEditTests snapping tests; ⌘ bypasses | 0bdc940 | tolerance via `mixerSnapPoints` default (no UI slider) |
| Q02 | Alignment guides | IMPLEMENTED | `MixerEditOverlay.drawGuides` (dashed, cleared on release) | 0bdc940 | guide positions unit-tested; drawing not pixel-tested |
| Q03 | Undo/redo | VERIFIED | native UndoManager per live/draft; self-test `Edit ▸ Undo reaches the mixer's undo manager`; one commit per drag | ad2057d |  |
| Q04 | Per-tile lock | VERIFIED | `MixScene.locks`; PipEditTests lock tests; self-test `locked tile can't be moved or reframed` | 0bdc940, ad2057d |  |
| Q05 | Keyboard nudging | IMPLEMENTED | overlay `keyDown` arrows/Shift; `PipEditor.nudge` tested; bursts coalesce to one undo | ad2057d | only when the overlay is first responder (no capture of text fields) |
| Q06 | Precise positioning | IMPLEMENTED | Position and Size sheet; `PipEditor.validate/setFrame` tested | ad2057d |  |
| Q07 | PiP size presets | VERIFIED | `SizePreset` + `applyPreset`; PipEditTests presets | 0bdc940 |  |
| Q08 | Contextual PiP toolbar | IMPLEMENTED | tile toolbar (size, lock, hide, position, more); hidden while dragging | ad2057d | placement not self-tested |
| Q09 | Source swap | VERIFIED | `TileAssign.swap`; StudioEditTests; tile menu Swap Camera With | 1607b58, d463014 |  |
| Q10 | Copy/paste adjustments | VERIFIED | `LookClipboard` by part; StudioEditTests; Copy/Paste Look; locked tiles keep geometry | 1607b58, d463014 | no separate preview step: paste is one undoable edit (draft-only in Studio Mode) |
| Q11 | Device nicknames | IMPLEMENTED | `DeviceRegistry` (tested) + Rename This Camera; keyed by Bonjour/source id | 1607b58, 29c7c55 | Android-side naming unchanged |
| Q12 | Camera favorites | IMPLEMENTED | favorites first in tile source list; tested ordering | 29c7c55 |  |
| Q13 | Compact mixer mode | IMPLEMENTED | Window ▸ Compact Mode ⌥⌘C | 29c7c55 | small-window behaviour not measured |
| Q14 | Pop-out program monitor | IMPLEMENTED | Window ▸ Program Monitor ⌃⌘P (`FrameWindow`, reuses sent buffers, Keep on top) | c6fb42a | not self-tested |
| Q15 | Restore window arrangements | IMPLEMENTED | existing `MixWindowFit` clamp on display change + Window ▸ Reset Window Position | 29c7c55 | per-display memory = last frame only |
| Q16 | Visual camera tally | VERIFIED | `Tally.of` tested; overlay `drawTallies` (word + colour); self-test output unchanged | 1607b58, d463014 |  |
| Q17 | Device health | NOT STARTED |  |  | needs Android battery/thermal reporting over the protocol and real devices |
| Q18 | Per-device recovery | IMPLEMENTED | tile menu Reconnect This Camera → `MixerController.restart` (last good frame held) | c6fb42a | Android-side service restart not included |
| Q19 | Privacy panic | VERIFIED | Privacy ⇧⌘P, fails closed (card or disconnect); menu bar Privacy via local socket | ad2057d, 2c4138b | audio: mixer sends none; user told to mute call mic (no audio control exists) |
| Q20 | Pre-call readiness | IMPLEMENTED | `Readiness.evaluate` tested; Check Readiness sheet lists unresolved only | ad2057d |  |
| Q21 | Canvas magnifier | NOT STARTED |  |  | editor-only zoom needs MixViewMap zoom/pan support |
| Q22 | PiP stacking order | VERIFIED | `MixScene.order`, `PipEditor.restack`; StudioEditTests; self-test Bring to Front | 1607b58, d463014 |  |
| Q23 | Duplicate a tile | VERIFIED | `TileAssign.duplicate` reuses source by id (one capture); tested | 1607b58, d463014 |  |
| Q24 | Multi-tile align/size | IMPLEMENTED | align/distribute/match tested; UI = Align Other Windows (relative to the clicked window) | 1607b58, d463014 | no multi-selection UI: acts on all unlocked windows |
| Q25 | Output-safe guides | VERIFIED | `SafeGuide`; Guides menu; self-test draws on preview and output unchanged | d463014, 2c4138b | labelled simulated |
| Q26 | Local source inspection | IMPLEMENTED | Inspect This Camera / ⌥⌘I local window | c6fb42a | double-click reset gesture untouched |
| Q27 | Before/after look compare | NOT STARTED |  |  |  |
| Q28 | Look presets | IMPLEMENTED | `LookPresetLibrary` tested; Look Presets submenu (save/apply/delete) | 1607b58, d463014 | rename only in model, not in UI |
| Q29 | Non-destructive source replacement | IMPLEMENTED | `SourceReplacement` tested; replacement sheet when a scene's cameras are missing | 1607b58, d463014 | no candidate preview thumbnail |
| Q30 | Drag source onto tile | NOT STARTED |  |  | no source tray exists yet (see C05) |
| Q31 | Pinned scene strip | IMPLEMENTED | pinned (⌃⌘1–9) and recent scenes in Scenes menu | d463014 | no compact strip or remote-deck access yet |
| Q32 | Draft change summary | IMPLEMENTED | `SceneDiff` tested; Go Live tooltip; Review Draft Changes; quit-from-menu warning | d463014, 29c7c55 |  |
| Q33 | Previous scene recall | VERIFIED | `SceneRecall` tested; Recall Previous Scene ⌥⌘Z with missing-source check | 1607b58, d463014 |  |
| Q34 | Custom keyboard shortcuts | NOT STARTED |  |  |  |
| Q35 | Local audio rehearsal | NOT STARTED |  |  | DexCast has no audio path in the mixer; needs hardware |
| Q36 | Hold-to-talk/mute | NOT STARTED |  |  | no DexCast-owned audio route to control |
| Q37 | View-only/input modes | NOT STARTED |  |  |  |
| Q38 | Viewer size/orientation | NOT STARTED |  |  |  |
| Q39 | Clipboard policy | NOT STARTED |  |  |  |
| Q40 | File-transfer queue | NOT STARTED |  |  |  |
| Q41 | Sender screen/power | NOT STARTED |  |  | needs Android device policy testing |
| Q42 | Remote navigation controls | NOT STARTED |  |  |  |
| Q43 | Recording markers | NOT STARTED |  |  |  |
| Q44 | Recording browser | NOT STARTED |  |  |  |
| Q45 | Menu-bar confidence indicator | IMPLEMENTED | src/AppDelegate.swift mixer section + icon state; `mixer --control privacy` | 2c4138b | main app has no automated UI test |
| M01 | Scene library | IMPLEMENTED | `SceneLibrary` (tested: names, pin, recent, safe delete/restore, export/import, examples, schema); Scenes menu | 1607b58, d463014 | no scene preview thumbnails |
| M02 | Director workspace | NOT STARTED |  |  | Program Monitor (Q14) is a first piece |
| M03 | Intelligent framing | NOT STARTED |  |  | must not be simulated; needs on-device validation |
| M04 | Unified device manager | IN PROGRESS | `DeviceRegistry` model (roles, nickname, favorite); nicknames/favorites in the mixer | 1607b58, 29c7c55 | no device-manager window yet |
| M05 | Audio mixer | NOT STARTED |  |  | no audio path; virtual microphone needs separate qualification |
| M06 | Remote Deck | IN PROGRESS | Android deck gained Privacy (authenticated bridge unchanged) | 394cc19 | scenes/recording on the deck not done |
| M07 | Adaptive multi-camera perf | NOT STARTED |  |  | needs measured hardware workloads |
| M08 | Broadcast continuity | IN PROGRESS | existing 20 s hold + truth/tally report stale honestly; per-camera reconnect | ad2057d, c6fb42a | no configurable fallback card yet |
| M09 | Multi-source capture studio | NOT STARTED |  |  |  |
| M10 | Routines | NOT STARTED |  |  |  |
| C01 | Intent landing surface | NOT STARTED |  |  |  |
| C02 | Session command bar | IN PROGRESS | mixer status line + menu bar summary with Privacy/Stop | ad2057d, 2c4138b | no persistent bar in the main dashboard |
| C03 | Simple/Director workspaces | IN PROGRESS | Compact Mode | 29c7c55 | no Director workspace |
| C04 | Live output truth | VERIFIED | `OutputTruth.evaluate` tested; mixer emits `mixer-truth`; DexCast no longer says Ready on connect | ad2057d | consumer (call app) reported as unknown |
| C05 | Source tray clarity | NOT STARTED |  |  |  |
| C06 | Stable menus/dialogs | IMPLEMENTED | `MenuTrackingGate` (tested) defers source-menu rebuilds while a menu is open | 1607b58 |  |
| C07 | Native design/accessibility | IN PROGRESS | 12 pt+ text, word+colour states, VoiceOver grip buttons, Android 48 dp/18 sp deck button | 0bdc940–394cc19 | no VoiceOver/TalkBack run (hardware) |
| C08 | Consistent microcopy | IN PROGRESS | new copy uses plain verbs and names the destination |  |  |
| C09 | Session lifecycle model | IMPLEMENTED | `SessionLifecycle` tested; mixer launch guarded, start timeout | ad2057d | only the mixer process uses it |
| C10 | Readiness flow | IN PROGRESS | Readiness flow inside the mixer | ad2057d | not app-wide |
| C11 | Pairing/reconnect | NOT STARTED |  |  |  |
| C12 | Sleep/wake/USB/Wi-Fi recovery | NOT STARTED |  |  | needs sleep/wake, USB and Wi-Fi testing on hardware |
| C13 | Frame-delivery preflight | VERIFIED | fresh-frame age drives truth/tally; stale never shown as live (tests) | ad2057d |  |
| C14 | Privacy/focus accidents | IN PROGRESS | Privacy fails closed; on mixer, menu bar and Android deck; draft/live separation | ad2057d, 2c4138b, 394cc19 | no screen-exposure confirmation work |
| C15 | Atomic snapshots | VERIFIED | `SnapshotStore` (atomic, previous copy, corrupt kept, schema) + `RunMarker`; tested | ad2057d |  |
| C16 | Ownership-aware cleanup | NOT STARTED |  |  |  |
| C17 | Help/Doctor + flight recorder | IMPLEMENTED | `FlightRecorder` + `DiagnosticReport` (tested redaction/bounds); Help ▸ Save/Copy Diagnostic Report | c6fb42a | mixer process only; no main-app Doctor window |
| C18 | Upgrade/rollback confidence | NOT STARTED |  |  | no signing or release changes made (not authorized) |
| C19 | Command palette | IMPLEMENTED | Command Palette ⇧⌘K over all mixer menu commands; `CommandSearch` tested | 29c7c55 | mixer only, not the main app |
| C20 | Safe defaults | IN PROGRESS | remembers window, compact mode, guides, privacy (privacy restores as on, never silently off) |  |  |
| C21 | Recovery center | IN PROGRESS | inline notices; readiness sheet with next steps | ad2057d |  |
| C22 | Output/destination chooser | NOT STARTED |  |  |  |
| C23 | Demonstration-safe + rehearsal | NOT STARTED |  |  |  |
| C24 | Performance and polish | IN PROGRESS | no new per-frame allocations beyond buffer reuse; render 8.7–10.2 ms/frame on CI runner | 2c4138b | no Instruments/thermal measurements (hardware) |
