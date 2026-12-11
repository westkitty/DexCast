# DexCast — product context (Impeccable `init`, 0.8.9)

**What it is:** one Mac app (plus an Android app) that turns Andrew's phone (Galaxy S21, SM-G996U), tablet
(Galaxy Tab S9 Ultra, SM-X910), the Mac's own cameras and the Mac screen into **one webcam** for Zoom, Brave Talk and
Jitsi, and mirrors screens between the Mac and the tablet.

**Who uses it:** Andrew, on a 13" MacBook Air (900 pt tall screen) and the two Android devices. He prefers plain
everyday words, short lines, few words on screen and one clear action per step (dyslexia-friendly).

**Mode:** Operate (a tool used during a live call). Familiar native controls beat novelty; the picture leads.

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
