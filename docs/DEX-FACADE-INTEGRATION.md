# Dex Facade inside DexCast

## What moved

Dex Facade is an optional effect layer in the existing macOS Webcam Mixer, not another camera driver or a separate service. The original portable HTML remains available for OBS from [westkitty/Dex-Facade at 345b44e](https://github.com/westkitty/Dex-Facade/tree/345b44e174c451a4151cfcb4ec3646de8ee9d28d) (MIT). This is a native CoreGraphics/CoreImage adaptation of the visual and stage concepts, not a WebView or an arbitrary HTML loader.

## Use

1. Open DexCast → Webcam → Webcam Mixer.
2. Open **Studio → Dex Facade…**. Select Enable, stage, face-safe mode, automatic or explicit visual cues, pause or a local PNG. Apply.
3. In Studio Mode, the draft preview is separate; Go Live takes the effect to the program output. Outside Studio Mode, Apply changes the output immediately.
4. **Studio → Advance Facade stage** progresses Ready → Induction → Main Loop → Seal & Return → off. **Pause / resume Facade** freezes the animation. **Hide Facade now** (Option–Command–E) disarms both draft and live effect and cancels the old effect fade. BRB and the existing Privacy mode retain priority.
5. Saved scenes keep style settings but never re-arm an active effect. PNG files are read locally using the same bounded PNG loader as the existing watermark; missing/invalid assets fall back to procedural visuals.

The source already mixes all Mac and paired Android camera inputs into one Mac-host virtual camera; applying Facade there requires no Android protocol/installation change. Android-only camera flows are not affected.

## Resource and safety contract

- Default disabled; no camera or audio permission changes.
- Face-safe center has transparent background, no strobe or arbitrary scripts.
- No network access or external content. Native half-resolution layer, cached at 8 Hz or lower; regenerated only when settings or frame bucket changes.
- Existing lower third, watermark, BRB, privacy and live/draft semantics remain in place.
- The OBS file remains independently usable and unchanged.

## Validation

Hosted macOS CI should run `swift test`, full app build and Webcam Mixer `mixer --selftest`. The new unit tests cover legacy decode, stage progression, draft isolation, immediate hide, safe persistence and pause clock. Synthetic mixer checks cover peripheral compositing, exact central camera preservation, BRB precedence and fade-safe instant hide. Existing Python tests also remain required.

Verify the real native app with one synthetic camera, then one real authorized feed and a local virtual-camera receiver. Use an isolated test scene, never a live call. Confirm preview and received output match, report enabled/disabled frame time, and test a missing PNG. Native/physical validation remains pending until those runs actually pass. Do not promote this candidate based only on source checks.

## Provenance and license

The visual/stage design is adapted from the MIT-licensed Dex-Facade repository, exact source revision above. Original copyright notice is included in `docs/licenses/Dex-Facade-MIT.txt`. No new third-party dependencies, generated art, or assets.
