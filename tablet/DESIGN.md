# DexCast Tablet Mirror — design (v0.1)

Goal: show either of the MacBook Air's two screens (built-in display or the one external monitor)
on a Galaxy Tab S9 Ultra over Wi-Fi with as little delay as possible, switch between them instantly,
and keep the Mac's own two-screen layout exactly as it is. Nothing is added to or changed in the
Mac's display arrangement: the tablet *mirrors* existing screens.

> Status: built and unit-tested; **latency and real-device behaviour are UNTESTED** (nothing has
> run on the real Mac or tablet yet).

## What this does that Parsec doesn't (here)

| | Parsec (free, Android client) | DexCast Tablet |
|---|---|---|
| Switch screens | Restarts the stream on the other display | Both encoders stay warm; a switch is one control message + one forced keyframe. Target < 100 ms, measured and shown in the overlay ("switch … ms") |
| Both screens at once | Paid Warp only, and not on Android | Free: side-by-side, two hardware decoders |
| Switching gesture | Overlay menu / Ctrl+Shift+D | Buttons, swipe left/right, double-tap for both |
| Latency readout | Encode / decode / network | Per frame: capture+encode, one-way network (clock-synced), decode, sum, RTT, loss, FEC repairs, switch time |
| Wi-Fi tuning | Generic | `WIFI_MODE_FULL_LOW_LATENCY` lock on the tablet, WMM video class (DSCP CS5) on both sides, XOR FEC so one lost packet doesn't cost a keyframe |
| Cable option | None for Android→Mac | USB via `adb reverse` (TCP), lower jitter, no Wi-Fi needed |
| Account/cloud | Parsec account, cloud matchmaking | None: LAN only, 6-digit pairing code |

## Pipeline

```
Mac (dexcast-tablet-host, launched by DexCast.app)
  ScreenCaptureKit stream per display (NV12, queueDepth 3, cursor on, ≤ 60 fps on this Mac)
    -> VideoToolbox HEVC (or H.264): RealTime, no frame reordering (no B-frames),
       low-latency rate control when the OS grants it, 2 s max GOP + on-demand IDR,
       PrioritizeEncodingSpeedOverQuality, average + hard 1.5x data-rate cap
    -> Annex B -> 1200-byte fragments + XOR parity every 8 fragments
    -> UDP (Wi-Fi)  |  length-prefixed TCP (USB, adb reverse)
Tablet (DexCast Tablet app)
  receive thread (URGENT_DISPLAY priority) -> reassembler (repairs 1 loss/group,
  drops stale frames, waits for keyframe after unrecoverable loss)
    -> MediaCodec hardware decoder, KEY_LOW_LATENCY=1, realtime priority,
       Qualcomm low-latency vendor key -> SurfaceView, released the instant it decodes
```

Control channel: TCP 47100 (length-prefixed JSON). Video: UDP 47102 or TCP 47101. Bonjour
`_dexmirror._tcp` for discovery, manual IP fallback. See [PROTOCOL.md](PROTOCOL.md).

### Instant switching
- While a tablet is connected, **both** displays are captured and encoded all the time.
  Frames for the screen that isn't shown are dropped before the network, so Wi-Fi only carries
  what's on the tablet.
- Switching sends `select`; the host forces an IDR on the newly shown encoder. If that screen is
  idle (ScreenCaptureKit sends no new frames), the host re-encodes the last captured image so the
  picture appears at once.
- The tablet keeps one decoder for single-screen mode and feeds it the new stream's in-band
  VPS/SPS/PPS + IDR. The decoder is configured with `KEY_MAX_WIDTH/HEIGHT` (adaptive playback) so a
  size change doesn't need a new decoder.
- Expected switch time ≈ one capture interval (≤ 16.7 ms at 60 Hz, 0 when re-encoding the cached
  frame) + one IDR encode (~5–15 ms, bigger than a P-frame) + transfer of a larger frame
  (~3–10 ms on good 5 GHz Wi-Fi) + decode. **Estimate 25–60 ms; unmeasured.**
- `--no-warm` turns warm standby off to save power; switching then starts a capture (slower).

### Both-screens mode
Two SurfaceViews side by side, each with its own decoder and aspect-correct letterboxing. The
host lowers each stream to `--both-bitrate-mbps` (default 20) so the total stays ~40 Mbps.

### Latency budget (estimate, not measured)

| Stage | Estimate | Notes |
|---|---|---|
| Wait for capture | 0–16.7 ms | The M1 Air's screens refresh at 60 Hz; capture can't beat the source |
| Capture → encoder output | 4–10 ms | Hardware HEVC at ~2560×1600; reported per frame |
| Network (5 GHz Wi-Fi 6) | 2–6 ms, spikes higher | Lowered by the tablet's low-latency Wi-Fi lock; USB avoids spikes |
| Decode (Snapdragon 8 Gen 2) | 3–8 ms | Low-latency mode; reported per frame |
| Tablet display (120 Hz) | 0–8.3 ms | 120 Hz halves the scan-out wait compared to 60 Hz |
| **Glass to glass** | **~15–45 ms** | Comparable to the best existing tools, with instant switching and both-screen view on top |

"Negligible" is not literally zero: a 60 Hz source puts a floor of a few ms on any mirror.

### 120 Hz tablet
The tablet asks for up to its refresh rate (`maxFps`); the host caps at `--fps` (default 60,
because both of this Mac's screens are 60 Hz; set 120 only for a 120 Hz external monitor).
Decoded frames are released immediately rather than paced to vsync, so the 120 Hz panel shows
each frame at most ~8 ms after it decodes.

### Security and privacy
- LAN only: peers outside loopback / RFC 1918 / link-local / IPv6 ULA are refused. No cloud,
  no account, no relay.
- 6-digit pairing code (random each start, shown in DexCast), 5 wrong tries → 30 s lockout.
- Video goes only to the UDP/TCP endpoint that presents the per-session 64-bit token from the
  control handshake.
- **Not encrypted in v0.1.** Anyone on the same Wi-Fi who can sniff traffic could reconstruct the
  picture. Use trusted Wi-Fi or USB. Encryption (e.g. AES-GCM per packet with a key derived from
  the pairing code) is on the roadmap.
- The host only *reads* the screen (Screen Recording permission). There is no input injection.

## Phases
1. **v0.1 (this PR)**: read-only mirroring, switching, both mode, overlay, Wi-Fi + USB transports.
2. Measure on the real devices (photo-of-both-screens stopwatch test + overlay numbers); tune
   bitrate/FEC/GOP; maybe intra-refresh instead of IDRs to avoid keyframe spikes.
3. Encryption of the video and control channels.
4. Touch input (tap/drag/scroll → CGEvent on the Mac; needs Accessibility permission).

## Known limits
- Only one tablet at a time. Two screens max (built-in + first external).
- Plugging/unplugging a monitor mid-session isn't handled yet: reconnect the tablet.
- Screens are encoded at their pixel size fitted into the tablet's 2960×1848 (e.g. a 4K monitor
  becomes 2960×1664). Retina text on the MacBook screen (2560×1600) is sent at full resolution.
- HEVC low-latency rate control may not be available on every macOS version; the host falls back
  to the regular real-time encoder and logs which one it got. `--codec h264` is the alternative.
- The DexCast app's existing Fire Stick features are unchanged but no longer the default.


## Tablet → Mac (v0.2, protocol 1.1)

The same engine, run backwards, so the Mac can show and control the Galaxy Tab.

```
Tablet: MediaProjection ─► VirtualDisplay ─► MediaCodec HEVC (surface input, KEY_LATENCY=1,
        CBR, no B-frames, parameter sets on every IDR) ─► Fragmenter + XOR FEC ─► UDP 47112
Mac:    UDP ─► Reassembler ─► Annex B → HVCC ─► CMSampleBuffer (DisplayImmediately)
        ─► AVSampleBufferDisplayLayer (VideoToolbox hardware decode) in an AppKit window
Mac input: NSEvent ─► aspect-fit mapping to 0…1 ─► JSON on TCP 47110
Tablet input: AccessibilityService ─► dispatchGesture (tap/drag/scroll), ACTION_SET_TEXT (typing),
              performGlobalAction (Back/Home/Recents). No root, no adb.
```

Choices:
- **Tablet is the server.** The pairing code is shown where the screen is being shared, so whoever
  is at the tablet approves the Mac, the same rule as the forward direction.
- **The viewer is a plain AppKit window inside `dexcast-tablet-host` (`view` subcommand).** It needs
  no SwiftUI macros, so it builds with the Command Line Tools and in CI. The DexCast app launches it
  from the new "Tablet → Mac" side of the direction toggle.
- **AVSampleBufferDisplayLayer** decodes in hardware and shows each frame the moment it's enqueued.
  That saves writing a VTDecompressionSession and a Metal renderer.
- **Strokes play on mouse-up.** Android can't stream a touch from an accessibility service
  without `continueStroke` chaining, which is timing-sensitive. v1 plays the recorded path
  with its real duration, so taps, long-presses and drags work but a drag shows on the tablet only
  after you let go. Live strokes are the first planned follow-up.
- The encoder runs while sharing even with no viewer, so a Mac connecting gets a picture straight away
  (the first frame is an IDR because the tablet asks its encoder for one).

Known limits (v0.2): UNTESTED on real devices; latency unmeasured (estimated 30–60 ms glass to
glass, as the tablet encoder is slower than the M1's); not encrypted; video size fixed at the
orientation sharing started in (rotate, then stop and start sharing again); no audio; no
keyboard shortcuts beyond Backspace/Enter/Esc/⌘⇧H/⌘⇧R; text typing needs a focused editable
field that supports ACTION_SET_TEXT (most do; some games and terminals won't); Samsung may stop
the capture when the screen locks; the USB path isn't offered in this direction.


## Lasting pairing (v0.3, protocol 1.2)

After one pairing-code exchange, both sides store a 256-bit device token and reconnect with a
single button (View Tablet / Start sharing). The Mac writes
`~/Library/Application Support/DexCast/viewer-trust.json` (mode 0600) so the DexCast app and
the DexCastViewer helper (different bundle ids, ad-hoc signed) can both see it. A Keychain
access group is not used, because ad-hoc signing cannot share one. The tablet wraps the token
with an AES-GCM key in the Android Keystore and stores the ciphertext in private prefs.

The tablet's share service stays in the foreground after the Mac disconnects, so a later
View Tablet does not need a new screen-capture prompt. Honest limit: Android 14+ requires a
new MediaProjection consent whenever capture is torn down (app kill, "Stop sharing", or the
system ending the projection, which Samsung may do after a long sleep). DexCast cannot skip
that dialog.

## DexCast v4 (protocol 1.3)

What changed, and the limits that come from Android/macOS rather than from DexCast:

- **Live drag** — chained accessibility strokes so drags and scrolls move while the mouse moves. A
  switch on the tablet's share screen turns it off for apps that misbehave with chained strokes.
- **Auto-connect** — the Mac app browses `_dexshare._tcp`; when the trusted tablet appears (it only
  advertises while sharing) the viewer opens by itself. Toggle in the View Tablet panel. Closing the
  viewer suppresses auto-connect until the tablet stops sharing and starts again.
- **Quality + status light** — Sharper/Balanced/Faster slider in the viewer title bar and the Tablet
  menu; a green/yellow/red light with fps · latency · loss. Latency is half the control round-trip
  (the two clocks are not synchronised), so it does not include encode/decode time.
- **Rotation** — the tablet watches the default display; on an orientation change it rebuilds the
  encoder, resizes the same VirtualDisplay (Android 14 allows only one per capture grant), sends `size`
  and a keyframe. The viewer window reshapes to the new orientation.
- **Keyboard** — arrows, ⇧-arrows (selection), forward delete, Tab, Home/End, ⌘A/⌘C/⌘X/⌘V, ⌘[ (Back),
  ⌘⇧H Home, ⌘⇧R Recents, ⌘⇧N notifications, ⌘⇧Q quick settings, ⌘⇧S screenshot. Limits: text goes in
  through ACTION_SET_TEXT on the focused field, so games/terminals/canvas apps that don't expose an
  editable accessibility node won't receive typing; up/down outside a text field and Tab fallbacks need
  Android 13+; ⌥/⌃ combos are not forwarded.
- **Clipboard** — Mac → tablet works any time (apps may write the clipboard from the background).
  Tablet → Mac: Android 10+ only lets the *focused* app read the clipboard, so DexCast sends it when (a)
  you press ⌘C/⌘X in the viewer (the selected text is read through accessibility), (b) the DexCast share
  screen comes to the front, or (c) you share text to "Send to Mac". Copying inside another tablet app
  with a finger does not reach the Mac by itself.
- **Files** — drop files on the viewer (or Tablet → Send File to Tablet…, ⌘O) → tablet
  Downloads/DexCast via MediaStore. Tablet Share sheet → "Send to Mac" → Mac ~/Downloads/DexCast.
  32 KiB chunks on the control connection, SHA-256 checked, ≤ 2 GB, partial files deleted on failure.
  Large files share the control socket with input, so input may lag while a big file is moving.
- **Audio** — tablet → Mac: AudioPlaybackCapture (needs the RECORD_AUDIO permission; captures what
  apps play, never the microphone). Apps that opt out of capture (many DRM video apps, calls) stay
  silent. Mac → tablet: ScreenCaptureKit system audio (same Screen & System Audio Recording permission
  as the picture), DexCast's own sounds excluded. Uncompressed PCM16 ≈ 1.5 Mb/s; Wi-Fi/UDP only.
- **Extend (experimental)** — `dexcast-tablet-host --extend` (Mode: Extend in the app) creates a
  2960×1848 HiDPI virtual display with the private CGVirtualDisplay API and streams it as screen 0, so
  the tablet becomes a second Mac display. Private API: it can break with a macOS update; if the classes
  are missing the host logs an error and mirrors instead. Arrange it in System Settings → Displays.
- Video is still not encrypted (excluded on purpose for v4).

## DexCast v5 (protocol 1.4)

- **S Pen and touch control of the Mac.** In the tablet app "Touch: Control" mode turns the picture into a
  touch surface for the Mac: one finger is the mouse (tap = click, drag, hold = right-click), two fingers
  scroll or pinch, a two-finger tap is a right-click, three-finger swipes do Mission Control, App Exposé and
  Spaces. The S Pen sends pressure, tilt and hover; the Mac posts tablet-point `CGEvent`s so apps that read
  pressure get it. Limits: macOS has no public API to synthesize trackpad magnify/rotate/swipe gestures, so
  pinch becomes ⌘=/⌘− and swipes become the default Mission Control shortcuts. Needs Accessibility.
- **Wake-and-connect.** The tablet saves the Mac's trust token and MAC address. Opening the app sends a
  Wake-on-LAN packet (best effort: the Mac must have "Wake for network access" and be reachable), then
  connects with the token and `wake:true`; the host declares user activity so the display turns on. This
  only works when the host is running: DexCast can start Cast to Tablet at launch, and Launch at Login keeps
  it running after a restart. A Mac in deep sleep that ignores Wake-on-LAN can't be woken from the tablet.
- **Quick toolbar.** A draggable pill over the picture opens screens, Mirror/Extend, Sound, Quality
  (Auto/Sharper/Balanced/Faster), Touch Control/View, Record, Stats and Disconnect. In the viewer it is part
  of the app window. While *sharing* the tablet to the Mac, an optional floating toolbar (mute, quality,
  record, stop) can sit over other apps if "Display over other apps" is allowed; without it the same actions
  are in the notification.
- **Window casting.** The Mac app lists windows (CGWindowList); the host casts one with
  `SCContentFilter(desktopIndependentWindow:)`. Input maps to that window's frame. Changing the window (or
  Mirror/Extend) restarts the session: the host sends `restart`, the tablet reconnects and gets a new
  welcome with the new size. If the window closes, the host falls back to the whole display.
- **Recording.** Both ends record the stream they already have, without re-encoding the picture: the Mac host
  writes the HEVC/H.264 it encodes to `~/Movies/DexCast` (AVAssetWriter passthrough, AAC sound); the Mac
  viewer records the tablet's stream the same way; the tablet writes what it receives (or, when sharing,
  what it encodes) to Movies/DexCast with MediaMuxer. Recording runs only while a session is streaming.
- **Auto quality.** Default on. The viewer sends `stats` every second; the sender steps its bitrate down
  after 2 s of loss > 2 % or latency > 60 ms (two steps when loss > 8 % or latency > 120 ms) and back up
  after 6 good seconds. Mac ladder: 40/30/20/14/10 Mb/s at 60 fps, then 7 and 4 Mb/s at 30 fps. Tablet
  ladder: 30/24/16/12/8 Mb/s, then 5 Mb/s at 0.67 scale.
- **Menu bar mode.** The status-bar paw has Cast, View Tablet, Mirror/Extend, Cast Window, Record,
  Launch at Login (`SMAppService.mainApp`), Show Dock Icon and auto-start. With the Dock icon hidden,
  DexCast keeps running from the menu bar.
- **Permissions added in v5.** Mac: Accessibility (posting input), Login Items (if Launch at Login is on).
  Tablet: optional "Display over other apps" for the share-mode floating toolbar; the audio-capture prompt
  only when sharing tablet sound (as in v4). Extend still uses the private
  CGVirtualDisplay API and falls back to mirroring when it is missing.

## DexCast v6: Phone and tablet (protocol 1.5)

One APK (0.6.0) for the Galaxy S21 and the Tab S9 Ultra. Either device can cast its screen to the other.

- **Reuse, no rewrite.** Sender = `ShareService`/`ShareServer` (MediaProjection + MediaCodec, 1200-byte UDP pieces
  with XOR FEC). Receiver = `HostConnection` + `Reassembler` + `VideoDecoder`, as for the Mac. A JVM test
  (`PeerShareEndToEndTest`) runs the real receiver connection against the real share server on loopback.
- **New pieces.** `Peer.kt` (invite messages, invite server/client, receiver token book, touch mapper),
  `PeerNsd.kt` (`_dexpeer._tcp` advertise + discover), `PeerActivity.kt` (the screen). Second launcher icon
  "DexCast Phone ↔ Tablet" opens it directly; the main screen has a "Phone and tablet" button.
- **One button.** The sender presses "Cast this screen to <device>": Android's capture prompt, then an invite;
  the receiver shows the picture by itself (first time: type the code shown on the sender). "Reconnect" on
  the receiver and "Send … again" on the sender are one tap.
- **Pairing.** The receiver stores the token the sender's share server issued, per sender id. The share server
  keeps peer and Mac tokens in separate slots (`TrustStore.PEER_PREFS`).
- **Touch control is optional.** Off until the sender's owner turns on "Let <device> control this phone/tablet"
  (explained in a dialog), and the DexCast input accessibility service must be on. The receiver shows
  "Watching only" until the sender reports `peer-control` on.
- **Limits.** The receiver must have the Phone-and-tablet screen open (no background listener). Going to the
  background pauses watching; Reconnect resumes. One finger only (no pinch); no text typing from the receiver.
  Not tested on real devices from the build box.

## DexCast v7 (worker A): always ready, full touch, typing

- `PeerReceiverService` + `PeerReceiver`: the receiving session moved out of the screen into a foreground service
  (type connectedDevice, small "Ready to receive" notification with Turn off / Stop). Switch: "Always ready to
  receive" on the Phone-and-tablet screen; `PeerBootReceiver` starts it after boot or an app update.
- Pop-up: with "Display over other apps" allowed the service opens the screen directly (Android's background
  activity start exemption); otherwise a high-priority notification with a full-screen intent (full screen when
  locked or off, a banner when in use; on Android 14+ only if full-screen notifications are allowed for DexCast).
  The screen shows over the lock screen and wakes the display when opened this way.
- Leaving the viewer (Back, Hide, Home) keeps the session; Stop (toolbar or notification) ends it.
- `PeerGestureMapper` (receiver) / `MultiTouchPlanner` + `InputService.touch` (sender): live multi-stroke gestures.
- `KeyCaptureView` + `TypingTranslator`: on-screen keyboard on the receiver, text into the sender's focused field.
- Limits: battery savers (Samsung "Sleeping apps") can still stop the service, so the screen offers the
  Unrestricted-battery setting; no raw key events through accessibility; not tested on real devices from the box.

## DexCast v7 B: notifications, clipboard/files, phone remote (protocol 1.5 B)

- **Phone notifications on the tablet.** `NotifForwarder` (NotificationListenerService) sends each new notification
  over the casting connection. The tablet shows it in its own "Phone notifications" channel with Reply (Android
  RemoteInput) and swipe-to-dismiss; both sync back. Off by default: "Phone notifications" screen → one big button →
  plain-words explanation → Android's Notification access page. Per-app mute list on the same screen.
- **Clipboard and files.** Clipboard is sent when DexCast is in front or when "Send clipboard" is tapped (toolbar,
  home screen, or the casting notification). Files go through the share sheet, "Send file", or drag-and-drop on the
  picture, reusing the v4 file messages, into Downloads/DexCast.
- **Phone as a remote.** `RemoteActivity` ("DexCast Remote" launcher icon): pick the tablet or Mac, type the code
  once, then a full-screen touchpad. One finger moves, tap clicks, hold-and-lift right-clicks, two-finger tap
  right-clicks, two fingers scroll, hold-then-move drags. Keyboard button opens a typing field. Tablet side:
  `RemoteHost` inside the input Accessibility service shows a pointer dot and turns events into gestures.
  Mac side: `RemoteInput` in the host posts mouse/scroll/keys with the existing Accessibility permission.

**Permissions (plain words).** No new Android permissions in the manifest. New opt-ins the person grants in
Settings: *Notification access* (to read phone notifications; only if they turn the feature on). Reused:
the DexCast input Accessibility service on the tablet, and the Mac's existing Accessibility permission.

**Limits.** Android 10+ blocks background clipboard reads, so the clipboard only syncs on focus or a tap. Right
click on Android is a long press. Typing on the tablet goes through the focused field (set-text), so some apps
(games, terminals) won't take it. One extras link at a time: if both devices cast to each other, the newest wins.
The Mac remote needs the Cast to Tablet host running. Not yet tried on the real phone and tablet.

