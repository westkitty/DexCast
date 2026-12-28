# DexCast Direct — acceptance checklist

Base: main at 9c3159531ca960376d682bae18ab11486eac6c18. No ADB/scrcpy code or existing webcam mixer settings are required to use Direct.

## Automated gates

- Existing CI: Linux Swift package tests, Android JVM unit tests/debug APK, macOS app build and its synthetic mixer test, Python protocol and loopback tests.
- New tests cover immediate pairing-code-to-token transition, bounded retry/backoff, S6/S9 isolation and ambiguous model selection, legacy trust record/advertised port persistence, HMAC known-vector verification and malformed/replayed proof rejection.
- CI is not a physical device test.

## Physical acceptance (not inferred from CI)

Run on both Galaxy Tab S9 Ultra (SM-X910) and Tab S6 (SM-T860) with the same signed APK and Mac app build.

1. Pair in DexCast once; verify entire screen, mouse/drop/typing and audio. Disable Android Wireless debugging.
2. With the ready switch enabled, close the Mac viewer and reopen from DexCast. No IP, port, ADB or pairing code should be requested.
3. While viewing, turn Wi-Fi off on the tablet, then back on; change DHCP address if possible. Verify the same viewer recovers and another tablet is never selected.
4. Sleep/wake Mac; interrupt native capture; verify the viewer remains recoverable and the ready notification prompts only on the intended tablet, once per minute at most. Tap it and approve Android's consent dialog.
5. Stop/forget the tablet; verify the ready listener turns off on the explicit switch and forgotten token cannot trigger a request. No silent capture.
6. Verify the second tablet and the Webcam Mixer remain usable. If two same-model devices advertise, verify no arbitrary selection.
7. Put the viewing window on the attached second monitor and test reconnect without losing the window. No forced screen-off behavior; the setup activity stays awake while visible. Android controls physical display sleep in other apps.

Known scope: native per-model trust preserved for migration; distinct same-model tablets require separate future stable per-install identity migration. No scrcpy rescue rewrite in this change. Android boot/service/notification policy can require opening DexCast again.

## 0.9.9 combines Direct with the 0.9.8 permission setup

- Mac Home, Webcam and Tablet Mirror include Camera and sharing setup. Request Screen Recording using the macOS consent dialog; pairing alone does not require that grant. Start sharing is a separate explicit action.
- For a Mac without a physical webcam, open Use as a webcam on Android, allow camera access first, and choose Start front camera (selfie). Open Mixer on Mac and Add Android camera. The Mac's physical-camera permission is not required for an Android feed.
- Android's Open DexCast permissions action opens the system's app permissions page if the camera prompt is unavailable. No permission button starts camera capture.
- Mac, viewer and Android build version: 0.9.9 (24).
