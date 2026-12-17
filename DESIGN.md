# DexCast — design notes (0.9.0)

Native first: AppKit (mixer) and SwiftUI (main window) use system colors (`labelColor`, `secondaryLabelColor`),
system fonts and standard controls (pop-up buttons, segmented controls, NSMenu). Android uses the shared `BigUi`
helpers: large sp text, 64–96 dp buttons, one big primary button per screen.

## Type
- macOS floor: **12 pt** for any sentence a person must read; 11 pt only for small caps section labels and log lines.
  Labels 12 pt medium; status 12–13 pt semibold; headings 14–22 pt.
- Android floor: 18 sp body, 20–26 sp buttons, 30+ sp status.

## Copy
- Plain words, US spelling ("color"), sentence case, verbs on buttons.
- Help text is at most three short lines, one idea each. No paragraph walls.
- Errors say what is wrong and what to do next (e.g. pairing code: "needs exactly 6 numbers… type it again").

## Mixer layout order (top to bottom)
1. "Zoom receives:" status (always visible) 2. Preview (scales with the window) 3. Layout row (layout, PiP corner,
Cut/Fade) 4. Layout buttons (Flip diagonal, Reset layout) 5. Main / on air 6. Three-line how-to 7. Slot pickers
(only rows in use plus one free row) 8. Camera buttons 9. Output camera + per-source status.

## Tile menu (⋯ / right-click)
Camera list → Add Android camera / Empty → Make main → **Framing** (one list: Auto, Fill, Fit, Stretch) → Zoom →
Color, mixing and transform… (sliders) → Quick color → Transform → Hide / Reset feed → Add an empty tile.

## States
Empty tile shows "Empty tile · Click ⋯ to pick a camera" in the preview only (Zoom still gets black).
Disabled controls: Corner only for PiP; Flip diagonal only for Diagonal; empty slots can't be put on air.

## 0.8.10 additions
- Icons: SF Symbols via `Symbols.line` (video.fill, checkmark.circle.fill, exclamationmark.triangle.fill, circle.fill
  dots), tinted with palette colors; plain text if a symbol is missing. No emoji in status lines.
- Camera status sits on one line right under the preview: green dot = live, yellow = connecting / waiting,
  orange = problem (`CameraStatusKind`). Full text in the tooltip.
- Keyboard (menu bar): ⌘1…⌘9, ⌘0 layouts; ⌥⌘D flip diagonal; ⌥⌘R reset layout; ⌘] / ⌘[ select tile (accent outline in
  the preview only); ⌘K tile ⋯ menu; ⌘E Adjust this feed; ⌥⌘M make main; ⌘= / ⌘- zoom; ⌥⌘0 reset zoom; Edit menu
  (⌘V in the pairing box). No ⌘Q (quitting would stop the Zoom camera).
- ⋯ button 28 pt with a 5 pt click margin.
- Adjust this feed: groups Color and mixing / Framing and rotation / Position and zoom / Crop, each with a reset;
  ↺ per slider; tabular-digit readouts (%, °, gamma as 1.00); framing uses the same 4-choice list as the ⋯ menu.

## 0.9.0 additions

- The preview header shows LIVE or PREVIEW. Studio Mode (⇧⌘S) prepares a draft. Go Live (⇧⌘Return) uses the draft's Cut or Fade setting. Discard Draft restores the live scene. Turning Studio Mode off also discards its draft.
- A stalled camera holds its last picture for up to 20 seconds. The preview labels that tile Reconnecting. The label stays in the preview.
- Camera controls reflect the paired device's capabilities and last reported settings. Hardware settings for a camera on air are locked while Studio Mode is on.
- Be Right Back (⌥⌘B) acts on the live output immediately. Cameras keep running under the card. In Studio Mode the overlay sheet edits the draft.
- The tablet control strip opens from a single pill and uses controls at least 48 dp tall. Four-finger monitor swipes are handled before the strip receives a touch.
- The Android updater shows the connected device and installed version before running an in-place update. If the release APK is unavailable, it can check and install a matching local APK.

## Connection recovery and menu tracking

- The Mac status menu takes a snapshot on click. Choose what to cast opens a separate window selector so status updates can't interrupt selection.
- Android discovery offers Search again and a manual address on the same screen. The viewing toolbar stays open until you close it.
- A rejected pairing opens the code entry for that device. A sender keeps its current code visible while the device is waiting to connect, including after one device has forgotten its pairing.

## Confidence release

- Editing chrome (grip, guides, locks, tally badges, composition guides, selection) is drawn in `MixerEditOverlay` only. The self-test compares output pixels with chrome shown and hidden.
- PiP grip: 56 × 28 pt dark plate with six white dots, top centre below the resize band, left of ⋯; 30 × 20 pt on small windows; none when there is no room. Locked tiles show "Locked" and no grip.
- Tally: word first, colour second (LIVE red, PREVIEW green, Frozen / No fresh frames orange, Hidden / Unavailable grey), bottom-left of the tile.
- Notices are one inline line under the status, click to dismiss. No repeated alerts during a call; sheets only for explicit actions (position, readiness, scene naming, replacements).
- Menus that list live things (sources, scenes) are not rebuilt while they are open; changes are applied when the menu closes.
- The menu bar icon: pawprint = idle, video = mixer running without fresh frames, filled video = sending fresh frames, eye-slash = Privacy on.

## Android studio parity

- The launcher has the same order as the Mac: current activity, then intent-driven actions. It uses one action column on phones and two on tablets with sufficient width and normal font size. Actions use the same verbs without promising Mac-only capabilities.
- Camera ready/off, active sharing, pairing, and reconnecting are represented separately. Stop controls stay next to their own activity. Updating session status must not recreate the action buttons.
- The mixer deck shows the Mac's reported output while collapsed as well as expanded; draft, privacy, pause, and recording are text states. A command acknowledgment is separate from output status. A timeout says the Mac did not confirm, not that output changed. The Mac remains the source of truth.
- Remote setup separates discovery and connection from the touchpad surface. It does not change pairing, permissions, or capture protocols.
- Every Android screen uses the same Studio buttons (BigUi.studioAction): primary actions in the accent outline, Stop/Turn off in the red outline, secondary actions plain. No screen keeps its own button style.
- Notifications use the launcher's words (StudioPresentation): "Viewing", "Connecting to", "Pairing with", "Lost connection to", "Casting screen to", and the Stop actions are "Stop casting", "Stop viewing", "Stop camera". A lost connection (retries exhausted) is never shown as "Reconnecting".
- A live camera keeps its red cue everywhere (Camera screen, launcher card, notification).
