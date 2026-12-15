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
| Q17 | Device health | HARDWARE UNVERIFIED | `DeviceHealth` (feature `device-health`, sanitize, stale after 30 s, explicit unknown) + DeviceHealthTests; Android `DeviceHealthProbe` every 15 s + DeviceHealthTest.kt; viewer tooltip/View menu, one warning | 3c65a79 | only sent to viewers that ask; real battery/thermal readings untested |
| Q18 | Per-device recovery | IMPLEMENTED | tile menu Reconnect This Camera → `MixerController.restart` (last good frame held) | c6fb42a | Android-side service restart not included |
| Q19 | Privacy panic | VERIFIED | Privacy ⇧⌘P, fails closed (card or disconnect); menu bar Privacy via local socket | ad2057d, 2c4138b | also silences a phone/tablet microphone routed by the mixer; user told to mute the call app's own mic |
| Q20 | Pre-call readiness | IMPLEMENTED | `Readiness.evaluate` tested; Check Readiness sheet lists unresolved only | ad2057d |  |
| Q21 | Canvas magnifier | VERIFIED | editor-only zoom/pan (⌃⌘= / ⌃⌘- / ⌃⌘0); MixerBatch2Tests zoom/pan hit-mapping; self-test `editor magnifier never reaches the output` | bd617b7 |  |
| Q22 | PiP stacking order | VERIFIED | `MixScene.order`, `PipEditor.restack`; StudioEditTests; self-test Bring to Front | 1607b58, d463014 |  |
| Q23 | Duplicate a tile | VERIFIED | `TileAssign.duplicate` reuses source by id (one capture); tested | 1607b58, d463014 |  |
| Q24 | Multi-tile align/size | IMPLEMENTED | align/distribute/match tested; ⇧-click multi-select (⇧⌘] select all windows) feeds the same actions | 1607b58, d463014, bd617b7 | multi-select UI not self-tested |
| Q25 | Output-safe guides | VERIFIED | `SafeGuide`; Guides menu; self-test draws on preview and output unchanged | d463014, 2c4138b | labelled simulated |
| Q26 | Local source inspection | IMPLEMENTED | Inspect This Camera / ⌥⌘I local window | c6fb42a | double-click reset gesture untouched |
| Q27 | Before/after look compare | IMPLEMENTED | Compare Look (hold to see the tile without its look) on the preview only | bd617b7 | not self-tested |
| Q28 | Look presets | IMPLEMENTED | `LookPresetLibrary` tested; Look Presets submenu (save/apply/delete) | 1607b58, d463014 | rename only in model, not in UI |
| Q29 | Non-destructive source replacement | IMPLEMENTED | `SourceReplacement` tested; replacement sheet when a scene's cameras are missing | 1607b58, d463014 | no candidate preview thumbnail |
| Q30 | Drag source onto tile | IMPLEMENTED | source tray chips are drag sources; drop on a tile assigns (draft in Studio Mode) | bd617b7 | self-test drives assignment, not a real drag session |
| Q31 | Pinned scene strip | IMPLEMENTED | pinned/recent scenes in Scenes menu + scene strip under the preview; pinned scenes on the Android deck (M06) | d463014, bd617b7, 8c629cc |  |
| Q32 | Draft change summary | IMPLEMENTED | `SceneDiff` tested; Go Live tooltip; Review Draft Changes; quit-from-menu warning | d463014, 29c7c55 |  |
| Q33 | Previous scene recall | VERIFIED | `SceneRecall` tested; Recall Previous Scene ⌥⌘Z with missing-source check | 1607b58, d463014 |  |
| Q34 | Custom keyboard shortcuts | VERIFIED | Window ▸ Keyboard Shortcuts… ⌥⌘K (search, change, none, reset, copy reference); MixerBatch2Tests refuses reserved/typing keys and conflicts | bd617b7 | Flip Diagonal moved to ⌥⌘F |
| Q35 | Local audio rehearsal | HARDWARE UNVERIFIED | Help ▸ Test Microphone… (AudioTest.swift): asks macOS permission, level/peak meter, 5 s in-memory record and playback, nothing saved, listens only while open; NSMicrophoneUsageDescription added | af188bc | says plainly it can't tell whether a call app hears you; no automated test (needs a microphone) |
| Q36 | Hold-to-talk/mute | HARDWARE UNVERIFIED | viewer `Hold to Mute` button and View ▸ Mute Tablet Audio on This Mac ⌥⌘U (local playback only; recordings keep sound) | af188bc | DexCast owns no call-microphone route, so no push-to-talk for calls; untested on hardware |
| Q37 | View-only/input modes | VERIFIED | `ViewerInputGate` (tested: view-only drops input, leaving control releases held pointer); ⌃⌘I; release on resign-key | d713b51 |  |
| Q38 | Viewer size/orientation | VERIFIED | `ViewerSizing` native/fit + pointer mapping at each scale/orientation (ViewerModelTests); Fit ⌘0, Actual Size ⌘1, Follow Device Rotation, keep on screen | d713b51 | VideoFit edge-rounding bug found and fixed |
| Q39 | Clipboard policy | VERIFIED | `ClipboardPolicies` per device, new devices off, one-time legacy migration, `ClipboardEcho` (tested); Share Clipboard submenu, Send Mac Clipboard Now ⌥⌘V | d713b51 | device→Mac on demand not supported by the protocol: shown disabled |
| Q40 | File-transfer queue | IMPLEMENTED | `TransferQueue` (bounded, cancel, retry; tested); Transfers… ⌥⌘T window; cancel ends the stream so the receiver discards the part | d713b51, fd7bb63 | window not self-tested |
| Q41 | Sender screen/power | HARDWARE UNVERIFIED | Android `PowerPlan` (tested): keep-awake and dim-this-window toggles, touch brightens 10 s, restored on pause | 8f41bce | turning the panel fully off is not supported by Android for apps: said in the UI |
| Q42 | Remote navigation controls | IMPLEMENTED | Back/Home/Recents titlebar buttons, disabled in view-only or when disconnected | d713b51 |  |
| Q43 | Recording markers | VERIFIED | `RecordingManifest` markers/timecode/sidecar (RecordingTests); viewer ⌥⌘M/⌥⇧⌘M, mixer ⌃⌘M/⌃⇧⌘M, `marker [name]` host command, Android deck Marker | d184fb3, 8c629cc |  |
| Q44 | Recording browser | VERIFIED | `RecordingEntry` status/search/sort (RecordingTests); RecordingBrowser window (never deletes); self-test `recording browser lists the session as complete with its marker` | d184fb3 |  |
| Q45 | Menu-bar confidence indicator | IMPLEMENTED | src/AppDelegate.swift mixer section + icon state; `mixer --control privacy` | 2c4138b | main app has no automated UI test |
| M01 | Scene library | IMPLEMENTED | `SceneLibrary` (tested: names, pin, recent, safe delete/restore, export/import, examples, schema); Scenes menu | 1607b58, d463014 | no scene preview thumbnails |
| M02 | Director workspace | IMPLEMENTED | Director View ⌃⌘D (program + preview + scenes) and Program Monitor ⌃⌘P | bd617b7 | layout not self-tested |
| M03 | Intelligent framing | HARDWARE UNVERIFIED | opt-in per camera (tile ▸ Auto Framing): Vision `VNDetectHumanRectanglesRequest` on this Mac, `FramingTracker` dead zone/smoothing/2.5 s hold/pause/instant off (FramingTests); self-test: no person in an empty picture | e5645f4 | not simulated; never tested with a real person on camera |
| M04 | Unified device manager | IMPLEMENTED | `DeviceOverview` (DeviceOverviewTests: roles only as shown, explicit needs-pairing); Window ▸ Devices… with rename, favorite, reconnect, confirmed single-device Forget Pairing | 05c00d1, e3fd745 | mixer cameras only; viewer roles (screen, input, files) described, not merged |
| M05 | Audio mixer | HARDWARE UNVERIFIED | Phone/tablet microphone: Android `MicCapture` (voice-call mode, opt-in switch, `MicPlan` tested: opens only when turned on + permitted + viewer connected + Mac asked; mute in notification); Mac `MicRouting` (tested: one device, chosen output, silenced by Privacy/Rehearsal) + `MicRoute` plays into a chosen output device; self-test lists CoreAudio outputs | this commit | no virtual microphone shipped: a call needs a loopback device (e.g. free BlackHole) chosen by the person; no mixing of several mics; mixer recordings stay video only; untested with real devices |
| M06 | Remote Deck | VERIFIED | MixerState scenes (pinned first, max 12)/liveScene/recording/ack; recallScene (Studio-aware) and addMarker validated (MixerDeckTests, Kotlin deckScenesMarkersAndAcks); Android Scenes popup, Marker, Confirmed | 394cc19, 8c629cc | same authenticated bridge; untested on a device |
| M07 | Adaptive multi-camera perf | HARDWARE UNVERIFIED | `FeedDemand`/`FeedPlanner` (FeedPlannerTests: tile-size tiers, draft prewarm, immediate upgrade, 10 s downgrade, no oscillation, pins); Android cameras follow it once a second; tile ▸ Stream Quality pin | 87781fb | Mac camera/screen sources unchanged (local); no measured CPU/network savings |
| M08 | Broadcast continuity | VERIFIED | `ContinuityCard` covers after timeout, recovers with hysteresis (MixerBatch2Tests); truth reports fallback | bd617b7 |  |
| M09 | Multi-source capture studio | VERIFIED | Studio ▸ Record… ⌃⌘R: Program.mov + chosen cameras + session.dexcast.json; disk admission 2 GB / stop at 500 MB; self-test writes a movie with the right duration | d184fb3, 1759d23, 87781fb | video only (the mixer has no sound) |
| M10 | Routines | IMPLEMENTED | `Routine`/`RoutineRun` (RoutineTests); main app RoutineRunner checks each step against real state, with timeouts, retry failed | af9df57 | main-app UI has no automated test |
| C01 | Intent landing surface | IMPLEMENTED | Home tab “What do you want to do?” (Home.swift), default tab | af9df57 | compiled on CI; no UI test |
| C02 | Session command bar | IMPLEMENTED | CommandBar at the top of the dashboard: webcam state, Privacy, Stop Webcam/Casting/Viewing, recording | af9df57 |  |
| C03 | Simple/Director workspaces | IMPLEMENTED | Compact Mode ⌥⌘C and Director View ⌃⌘D | 29c7c55, bd617b7 |  |
| C04 | Live output truth | VERIFIED | `OutputTruth.evaluate` tested; mixer emits `mixer-truth`; DexCast no longer says Ready on connect | ad2057d | consumer (call app) reported as unknown |
| C05 | Source tray clarity | IMPLEMENTED | source tray with live/stale/off state per camera | bd617b7 |  |
| C06 | Stable menus/dialogs | IMPLEMENTED | `MenuTrackingGate` (tested) defers source-menu rebuilds while a menu is open | 1607b58 |  |
| C07 | Native design/accessibility | IN PROGRESS | 12 pt+ text, word+colour states, VoiceOver grip buttons, Android 48 dp/18 sp deck button | 0bdc940–394cc19 | no VoiceOver/TalkBack run (hardware) |
| C08 | Consistent microcopy | IN PROGRESS | new copy uses plain verbs and names the destination |  |  |
| C09 | Session lifecycle model | IMPLEMENTED | `SessionLifecycle` tested; mixer launch guarded, start timeout | ad2057d | only the mixer process uses it |
| C10 | Readiness flow | IMPLEMENTED | mixer Check Readiness (⇧⌘R) + Home “Still to set up”: `SetupReadiness` (tested) shows only failing or never-checked steps, remembers ones seen working, deep-links to Camera/Accessibility settings; no kill-server or permission resets | ad2057d, 2c372fb, e89b5d8 | checks what the mixer reports; Screen Recording permission of the helper can’t be read from the main app |
| C11 | Pairing/reconnect | IMPLEMENTED | trusted identity by Bonjour name (not IP); Devices shows explicit "Needs pairing again"; targeted Pair Again… and single-device Forget Pairing; per-camera Reconnect; stalled cameras restart after wake | c6fb42a, e89b5d8, 05c00d1, this commit | first pairing still needs the code on the device (deliberate); transport alternatives not offered |
| C12 | Sleep/wake/USB/Wi-Fi recovery | HARDWARE UNVERIFIED | mixer restarts only cameras stalled > 3 s, 5 s after wake | e89b5d8 | USB/Wi-Fi changes not handled beyond existing reconnects |
| C13 | Frame-delivery preflight | VERIFIED | fresh-frame age drives truth/tally; stale never shown as live (tests) | ad2057d |  |
| C14 | Privacy/focus accidents | IMPLEMENTED | Privacy fails closed on mixer, menu bar and deck; draft/live separation; asks before the Mac screen goes straight into the live call (once per launch if suppressed); shortcut editor refuses clashes | ad2057d, 2c4138b, 394cc19, bd617b7, e3fd745 | sensitive-content exclusion for screen capture not done |
| C15 | Atomic snapshots | VERIFIED | `SnapshotStore` (atomic, previous copy, corrupt kept, schema) + `RunMarker`; tested | ad2057d |  |
| C16 | Ownership-aware cleanup | IMPLEMENTED | stop-mirrors kills only the saved scrcpy PID (checked by name); `pkill -x sunshine`; no automatic `adb kill-server`; Reset ADB asks first | e89b5d8 | shell script has no automated test here (zsh absent locally) |
| C17 | Help/Doctor + flight recorder | IMPLEMENTED | `FlightRecorder` + `DiagnosticReport` (tested redaction/bounds); Help ▸ Save/Copy Diagnostic Report | c6fb42a | mixer process only; no main-app Doctor window |
| C18 | Upgrade/rollback confidence | IMPLEMENTED | Versions panel on Home; Android update warns while a session is live | af9df57 | no signing or release changes made (not authorized) |
| C19 | Command palette | IMPLEMENTED | Command Palette ⇧⌘K over all mixer menu commands; `CommandSearch` tested | 29c7c55 | mixer only, not the main app |
| C20 | Safe defaults | IMPLEMENTED | remembers window, compact mode, guides, per-camera stream quality; privacy never silently off; Help ▸ Reset Some Settings… resets only ticked groups (never scenes, pairings, recordings) | 87781fb, e3fd745 |  |
| C21 | Recovery center | IMPLEMENTED | `RecoveryAdvice` (tested: fix targets only failed cameras, safe states say so, every problem says what the call sees); Fix button beside the output status; single replaced notice (no alert spam); routine Retry | ad2057d, af9df57, 23d962a | not self-tested in the window |
| C22 | Output/destination chooser | IMPLEMENTED | destination summary shown before Start casting | af9df57 |  |
| C23 | Demonstration-safe + rehearsal | VERIFIED | Rehearsal with simulated cameras, labelled, never reported as live (MixerBatch2Tests `testTruthReportsFallbackAndRehearsal`); recording refused during rehearsal | bd617b7, d184fb3 |  |
| C24 | Performance and polish | IN PROGRESS | no new per-frame allocations beyond buffer reuse; render 8.7–10.2 ms/frame on CI runner | 2c4138b | no Instruments/thermal measurements (hardware) |
