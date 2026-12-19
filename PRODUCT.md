# DexCast — product context (0.9.0)

**What it is:** one Mac app (plus an Android app) that turns Andrew's phone (Galaxy S21, SM-G996U), tablet
(Galaxy Tab S9 Ultra, SM-X910), the Mac's own cameras and the Mac screen into **one webcam** for Zoom, Brave Talk and
Jitsi, and mirrors screens between the Mac and the tablet.

**Who uses it:** Andrew, on a 13" MacBook Air (900 pt tall screen) and the two Android devices. He prefers plain
everyday words, short lines, few words on screen and one clear action per step (dyslexia-friendly).

**Mode:** Operate (a tool used during a live call). Familiar native controls beat novelty; the picture leads.

## Android device inventory

| Device | Model | Status | Roles from the existing app |
|---|---|---|---|
| Samsung Galaxy S21 | SM-G996U | Existing target; current physical verification is not implied here | Camera source, screen share/receive, and remote control where permitted |
| Samsung Galaxy Tab S9 Ultra | SM-X910 | Existing target; current physical verification is not implied here | Camera source, screen share/receive, and remote control where permitted |
| Samsung Galaxy Tab S6 Wi-Fi | SM-T860 | Source-compatible by platform/device-class requirements; physical verification pending | Screen share/receive and remote control; camera source where permission and hardware allow |

## Surfaces
| Surface | Code | Mode | Job |
|---|---|---|---|
| Main window (sidebar, Quick Cast, Setup Wizard, Logs) | `src/Views.swift` | Operate | Start casting, check health |
| Webcam page ("What Zoom gets") | `src/Webcam.swift` | Operate | Pick Off / The mix / Only one device |
| Tablet Mirror / View Tablet pages | `src/TabletMirror.swift` | Operate | Mirror screens, pair devices |
| **Webcam Mixer window** | `tablet/host/Sources/dexcast-tablet-host/MixerApp.swift` | Operate | Arrange cameras (10 layouts, drag, zoom, ⋯ tile menu) |
| Adjust this feed panel | `…/LookPanel.swift` | Operate | Per-feed color, mixing, transform sliders |
| Android Home / Camera / Phone↔Tablet | `android/…/HomeActivity.kt`, `CameraActivity.kt`, `PeerActivity.kt` | Operate | Start the camera, show pairing code |

## Must never break
Mixer is the only owner of "OBS Virtual Camera"; 10 layouts; direct drag of pictures, split lines, diagonal and
⌥-drag PiP windows; scroll / pinch zoom; ⋯ / right-click tile menu; per-feed color and transform; saved scenes load
unchanged; one DexCast copy in /Applications.

## 0.9.0 controls

- In the Webcam Mixer, turn on Studio Mode to edit a preview. Use Go Live to send it to the call, or Discard Draft to start from the live scene.
- Open an Android camera tile's menu for lens, exposure and focus, torch, and video size. Available controls depend on the camera. Match color to main is also in the Adjust panel.
- Tap the draggable blue "DexCast controls" pill while mirroring and use the Webcam mixer section inside that same panel to pick a layout, make a tile main, show or hide a feed, or pause or resume Zoom output. Four-finger monitor swipes still select the mirror display.
- Choose Overlays & BRB in the Studio menu to edit the lower third, watermark, and break card.
- Choose Update Android device in the DexCast menu to check the version on a device connected to ADB. An in-place update requires an APK signed with the same key as the installed Android app.

Tag releases require the existing Mac signing secrets and a stable Android distribution key.
Set the repository secrets `ANDROID_SIGNING_KEYSTORE_BASE64`, `ANDROID_SIGNING_STORE_PASSWORD`,
`ANDROID_SIGNING_KEY_ALIAS`, and `ANDROID_SIGNING_KEY_PASSWORD` before tagging.
Use the same Android key for each release to support in-place updates.

## Confidence release controls (Webcam Mixer)

- Drag the six-dot grip at the top of a picture-in-picture window to move it. Drag the picture to frame it. ⌥-drag still moves the window. Hold ⌘ while dragging to turn snapping off.
- Click a tile to select it. Arrow keys nudge it (Shift for bigger steps). The tile toolbar has Small / Medium / Large, Lock, Hide and Position….
- Privacy (⇧⌘P) hides all cameras from the call at once, in or out of Studio Mode. It is also in the DexCast menu bar menu and on the tablet's Mixer controls. The mixer sends no audio, so mute the call app's microphone too.
- Studio ▸ Check Readiness (⇧⌘R) lists only what isn't ready yet. The status line under the title says what the call is actually getting (fresh frames, stale, paused, privacy); it never says "Ready" just because the virtual camera connected.
- Scenes menu: save, pin (⌃⌘1–9), apply, update, rename, duplicate, delete with restore, export and import. In Studio Mode a scene goes into the draft. If a scene's camera is missing you pick a replacement or leave the tile empty; the saved scene is not changed.
- Tile menu: Swap Camera With, Arrange (layer order), Align Other Windows, Duplicate Tile, Copy / Paste Look, Look Presets, Inspect, Reconnect This Camera, Rename This Camera, Favorite Camera.
- Guides menu: action-safe, title-safe and 4:3 / square / 9:16 crop guides. They are simulations drawn on the preview only.
- Window menu: Command Palette (⇧⌘K), Compact Mode (⌥⌘C), Reset Window Position, Program Monitor (⌃⌘P), Inspect Selected Camera (⌥⌘I).
- Help ▸ Save / Copy Diagnostic Report makes a local, redacted report. It is never uploaded.
- Undo / Redo (⌘Z / ⇧⌘Z) cover layout, position, framing, looks and assignments. Studio Mode keeps a separate draft history.
- Editor magnifier (⌃⌘= / ⌃⌘- / ⌃⌘0) zooms the preview only. The source tray lists each camera's state; drag a chip onto a tile.
- Director workspace (⌃⌘D) shows draft and program side by side. Rehearsal uses labelled practice pictures and is never reported as live.
- Studio ▸ Record… (⌃⌘R) saves the program and chosen cameras (video only) with markers (⌃⌘M). Recordings… lists them and never deletes.
- Keyboard Shortcuts… (⌥⌘K) changes menu shortcuts and refuses clashes. Flip Diagonal moved to ⌥⌘F because ⌥⌘D is DexCast's global hotkey.
- Tile menu: Auto Framing (opt-in, on this Mac only), Stream Quality (Automatic or a fixed choice per Android camera).
- Window ▸ Devices… shows each device's roles and pairing. Help ▸ Test Microphone… and Help ▸ Reset Some Settings… are local.

## Confidence release controls (DexCast app, viewer, Android)

- DexCast opens on Home ("What do you want to do?"). The command bar at the top always shows the webcam state with Privacy and Stop buttons.
- Routines (e.g. Prepare my call) run steps one at a time, check each against what is really happening, and offer Retry for a failed step.
- Viewer: View Only (⌃⌘I), Fit / Actual Size (⌘0 / ⌘1), Back/Home/Recents buttons, per-device clipboard directions (off for new devices), Transfers (⌥⌘T), markers (⌥⌘M), Hold to Mute.
- Phone/tablet microphone: turn on "Send microphone to the Mac" on the device's camera screen, then in the mixer tile menu pick Use This Device's Microphone and Send Microphone To (a loopback device such as BlackHole 2ch, which the call app then uses as its microphone). Privacy and Rehearsal silence it.
- Android: the deck can recall pinned scenes and add markers; the camera screen can stay awake and dim only DexCast's own window; device health (battery, temperature, Wi-Fi) goes only to a Mac that asks.

Requirement status and evidence: `docs/confidence-release/LEDGER.md`. Nothing in this release has been tested on real hardware yet.
