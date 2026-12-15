# Confidence Release — operational state

Resume by reading this file, `LEDGER.md`, `git log --oneline origin/main..HEAD` and the last CI run.

## Baseline (Phase 0, 2026-12-15)

- Repository `westkitty/DexCast`. `origin/main` = `1fdd25692c02ba6074fdca9551edb39c44df57e2`.
- `feature/dexcast-camera` = `532c104e1f72595eecf0a354785ce42c55faaf5c`, 67 ahead / 0 behind `main`.
- Verified with `git merge-base --is-ancestor`: `feature/dexcast-v4`, `-v5`, `-v5-android`, `-v6-android-peer`,
  `-v7`, `-v7-a`, `-v7-b`, `feature/tablet-mirror`, `feature/tablet-to-mac` are all ancestors of the camera branch.
- Integration baseline: camera branch, fast-forwarded into the session branch `claude/optimistic-brahmagupta-ct657z`.
- Rollback reference: `532c104` (pre-release integrated state); `1fdd256` (old `main`).
- Baseline CI on `532c104`: all four `Tablet mirror` jobs green (run 48874113970).
- Local baseline (Linux, Swift 6.0.3): `swift test` in `tablet/host` → 155 XCTest tests, 0 failures.

## Environment limits (this session)

- Linux container. No Xcode, AppKit, ScreenCaptureKit, VideoToolbox, Android device or Mac hardware.
- macOS code is validated only by the `macos-host` CI job (build, sign, `--help` smoke, `mixer --selftest`, `scripts/test.zsh`).
- Every runtime/hardware/performance gate (10× start/stop, 30/60-minute sessions, Instruments, VoiceOver/TalkBack,
  real device frames) is HARDWARE UNVERIFIED unless the ledger says otherwise.

## Integration policy

- All work is committed and pushed to `claude/optimistic-brahmagupta-ct657z`; a draft PR into `main` runs CI.
- Merging into `main` waits for explicit owner confirmation (hard to reverse; the session's push permission covers only
  the session branch).

## Checkpoints

| # | Scope | Local SHA | Remote verified | Tests |
|---|---|---|---|---|
| 0 | Ledger and state | bfabb60 | yes | baseline: Swift 155/155, Android 176, CI 48874113970 green |
| 1 | PiP grip, snapping, locks, nudge, presets (P0, Q01–Q08 core) | 0bdc940 | yes | CI run cancelled by the next push (superseded) |
| 2 | Output truth, privacy, readiness, lifecycle, snapshots, undo | ad2057d | yes | CI 49460576602 green; self-test 193/193 |
| 3 | Studio models (swap, stacking, align, library, tally…), menu gate | 1607b58 | yes | Swift 211/211; CI 49461371938 green |
| 4 | Scenes/arrange/look/tally/guides UI | d463014 | yes | CI 49461898891: build ok, 1 self-test failed (guide probe in a dash gap) |
| 5 | Palette, compact, window reset, nicknames | 29c7c55 | yes (with 6) | compiled in CI 49462360672 |
| 6 | Menu bar summary + Privacy; guide probe fix | 2c4138b | yes | CI 49462360672 green; self-test 197/197 |
| 7 | Program monitor, inspect, reconnect, diagnostics | c6fb42a | yes (with 8) | Swift 218/218 |
| 8 | Android deck Privacy | 394cc19 | yes | Android 177 tests, 0 failures, APK built locally |

Performance note: the self-test's 2×2 render measured 10.2 ms/frame (ad2057d) and 8.7 ms/frame (2c4138b) on the
GitHub macOS runner. That is a shared VM, not the MacBook Air M1; it shows no regression, nothing more.
