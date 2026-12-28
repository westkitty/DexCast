# DexCast tablet-mirror protocol v1.5

**Protocol version: 1.2 (2026-12-02). 1.2 adds a long-lived device token so Tablet → Mac can reconnect with one button after a single pairing. 1.1 added the reverse direction and input messages. The video packet layout is unchanged, so the packet `version` byte stays `1`; older peers ignore new fields and message types. Any change to the packet layout must bump the `version` byte.**

Implemented twice and tested against the same golden vectors:
Swift `tablet/host/Sources/DexMirrorProtocol` and Kotlin `android/app/src/main/java/.../Protocol.kt`.

## Ports
| Port | Transport | Use |
|---|---|---|
| 47100 | TCP | Control (length-prefixed JSON). Bonjour `_dexmirror._tcp` |
| 47101 | TCP | Video over USB (`adb reverse`), each packet prefixed by a 2-byte length |
| 47102 | UDP | Video over Wi-Fi, one packet per datagram |

## Control messages
4-byte big-endian length + UTF-8 JSON object with `"type"`.

Tablet → Mac
- `{"type":"hello","hello":{"proto":1,"pairCode":"123456","name":"SM-X910","maxWidth":2960,"maxHeight":1848,"maxFps":120,"transport":"udp"|"tcp"}}`
- `{"type":"select","mode":"single"|"both","stream":0|1}`
- `{"type":"keyframe","stream":0}`
- `{"type":"ping","t":<tablet µs>}`

Mac → Tablet
- `{"type":"welcome","welcome":{"session":"<uint64 decimal>","udpPort":47102,"tcpVideoPort":47101,"codec":"hevc","fps":60,"displays":[{"stream":0,"name":"…","width":2560,"height":1600,"builtin":true}]}}`
  - v8.11: each display may also carry `frameX`, `frameY`, `frameW`, `frameH` (its place in the Mac arrangement, global points, top-left origin). Optional; the tablet uses them so a four-finger swipe goes toward the monitor on that side, and toggles between the two screens when they are missing.
- `{"type":"reject","reason":"…"}` then close
- `{"type":"pong","t":<echoed>,"host":<host µs>}`
- `{"type":"state","mode":"single","stream":0}`

## Video channel hello
Tablet sends `"DMC1"` + 8-byte big-endian session token: as a UDP datagram to 47102 (repeated
every second as a keepalive), or as the first 12 bytes on TCP 47101. The host sends video only
to an endpoint that presented the token.

## Video packet (32-byte header, big-endian)
| Off | Size | Field |
|---|---|---|
| 0 | 2 | magic `0x444D` ("DM") |
| 2 | 1 | version `1` |
| 3 | 1 | flags: bit0 keyframe, bit1 parity packet, bit2 frame begins with parameter sets |
| 4 | 1 | stream (0 built-in, 1 external) |
| 5 | 1 | FEC group size K (0 = no FEC) |
| 6 | 2 | fragSize: payload size of every data fragment except the last |
| 8 | 2 | index: data fragment index, or parity group index for parity packets |
| 10 | 2 | dataCount |
| 12 | 4 | frameSeq (per stream, wraps; compared with serial arithmetic) |
| 16 | 4 | frameLen (bytes of Annex B in the frame) |
| 20 | 8 | captureUs (host clock) |
| 28 | 4 | encodeUs (capture → encoder output) |

Payload: data fragments are consecutive slices of the Annex B frame. A parity packet for group g
is the XOR of data fragments `g*K … min((g+1)*K, dataCount)-1`, each zero-padded to `fragSize`;
one missing fragment per group can be rebuilt, the last fragment's length being
`frameLen - (dataCount-1)*fragSize`.

Golden header vector: flags 0x05, stream 1, K 8, fragSize 1200, index 3, dataCount 10,
frameSeq 0x01020304, frameLen 11000, captureUs 0x0011223344556677, encodeUs 4321 →
`444d0105010804b00003000a0102030400002af80011223344556677000010e1`.

## Receiver policy
Deliver a frame as soon as it's complete; abandon older incomplete frames; after any unrecoverable
loss, withhold P-frames and send `keyframe` (rate-limited) until an IDR arrives.

## Clock sync
Tablet pings every 500 ms; offset = host − (send + receive)/2 from the lowest-RTT sample of the
last 16. One-way network time = arrival + offset − (captureUs + encodeUs). Accuracy is about
±RTT/2 if Wi-Fi delay is asymmetric.

## 1.1: Tablet → Mac (reverse direction)

Same control framing, video packets, FEC, `DMC1` video hello and receiver policy as above, with
the roles swapped: **the tablet is the server and sends video; the Mac is the viewer.**

| Port | Transport | Use |
|---|---|---|
| 47110 | TCP | Control on the tablet. Bonjour `_dexshare._tcp` |
| 47112 | UDP | Tablet's video socket. The Mac sends `DMC1`+token here every second; the tablet sends video back to the address that sent it |

Flow: the Mac connects to 47110 and sends `hello` (same fields as v1; `pairCode` is the code shown
on the tablet). The tablet answers `welcome` (`displays` holds one entry, stream 0, the tablet
screen's encoded size; `tcpVideoPort` is 0) or `reject` then close. The Mac pings every 500 ms;
the tablet drops a viewer after 6 s of silence. `keyframe` asks for an IDR. A new accepted `hello`
replaces the previous viewer. Peers outside loopback/RFC 1918/link-local/ULA are refused.

Mac → Tablet input (only accepted after a successful `hello`; coordinates are 0…1 of the tablet
screen, origin top-left, clamped):
- `{"type":"pointer","action":"down"|"move"|"up"|"cancel","x":0.5,"y":0.25}`: one finger. v1 of the
  tablet app plays the whole stroke when `up` arrives, keeping the real press duration.
- `{"type":"scroll","x":0.5,"y":0.5,"dx":0,"dy":0.1}`: finger movement in screen fractions (−1…1),
  played as a 120 ms swipe from (x, y). The Mac sums wheel events and sends at most one per 50 ms.
- `{"type":"text","text":"hello"}`: inserted at the cursor of the focused text field (max 2000 chars).
- `{"type":"key","key":"backspace"|"enter"|"back"|"home"|"recents"}`: anything else is ignored.


## 1.2: lasting pairing (one-button reconnect)

After a successful first `hello` that used `pairCode`, the tablet issues a 32-byte random token
(64 lowercase hex characters) and returns it as `welcome.trust`. Both sides store it and use it
from then on: the Mac's `hello` carries `deviceToken` instead of (or as well as) `pairCode`.
A matching token is accepted without consulting the pairing-code lockout. A well-formed but
unknown token with no code is rejected as `{"type":"reject","reason":"unknown device"}` and
does not count as a failed code attempt.

- First `hello`: `{"type":"hello","hello":{"proto":2,"pairCode":"123456","name":"MacBook",...}}`
- Later `hello`: `{"type":"hello","hello":{"proto":2,"deviceToken":"<64 hex>","name":"MacBook",...}}`
- `welcome` (always includes the current token once one exists): `"trust":"<64 hex>"` inside `welcome`
- `{"type":"revoke"}` — the Mac asks the tablet to forget this token; the tablet then closes.
  Either side can also forget locally (Forget this tablet / Forget this Mac). A new pairing
  code issues a new token and replaces the old one.

The Mac remembers the tablet's last IPv4 address and Bonjour name (`_dexshare._tcp`) next to
the token and falls back to the IP if the name does not resolve. v1.1 peers ignore the new
fields and can still pair with a code.

## 1.3: DexCast v4 extras

`hello.proto` is 3. New optional hello fields: `audio` (bool, "send me your audio"), `quality`
(`sharp` | `balanced` | `fast`), `features` (string list). `welcome.features` lists what the sender
supports: `audio clipboard files quality rotation keys2 livedrag stats`. Old peers ignore unknown keys;
the Mac host accepts proto 1–3.

| type | fields | direction | meaning |
|---|---|---|---|
| `quality` | `preset` | viewer → sender | Sharper/Balanced/Faster. Tablet sender rebuilds its encoder (scale 1.0/1.0/0.67, 30/16/8 Mb/s HEVC); Mac host only changes bitrate (40/20/10 Mb/s). |
| `stats` | `fps`, `latencyMs`?, `lossPct` | viewer → sender | once a second; drives the status light on both sides |
| `size` | `width`, `height` | sender → viewer | encoder size changed (rotation or quality); a keyframe with new parameter sets follows |
| `clipboard` | `text` (≤ 16 000 chars) | both | plain-text clipboard |
| `audio` | `on` | viewer → sender | start/stop audio |
| `file-begin` | `id`, `name`, `size`, `sha256` | both | start a file (≤ 2 GB). `id` is `[A-Za-z0-9-]{1,64}`, `name` is sanitized to a bare file name |
| `file-chunk` | `id`, `offset`, `data` (base64, 32 KiB) | both | strictly in order |
| `file-end` | `id` | both | receiver checks size + SHA-256, then answers |
| `file-result` | `id`, `ok`, `reason`? | both | outcome |

Keys added to `key`: `delete tab left right up down lineStart lineEnd shiftLeft shiftRight selectAll copy cut paste notifications quickSettings lock screenshot`.

### Audio datagrams

Audio shares the UDP video socket. A datagram starting with `0x44 0x41` ("DA") is audio, never video
(the video header starts with its own magic). 20-byte big-endian header:

| off | size | field |
|---|---|---|
| 0 | 2 | magic `0x4441` |
| 2 | 1 | version (1) |
| 3 | 1 | format (1 = PCM16 little-endian interleaved) |
| 4 | 1 | channels |
| 5 | 1 | reserved |
| 6 | 2 | sample rate (48000) |
| 8 | 4 | sequence |
| 12 | 8 | capture time, µs, sender clock |

Payload: 5 ms of audio (960 bytes stereo). Receivers drop old/duplicate sequence numbers, keep a ~40 ms
cushion and shed audio when more than 120 ms is queued. Audio is not sent on the USB/TCP path.

### Live drag

Pointer `down`/`move`/`up` are unchanged on the wire. The tablet turns them into chained accessibility
strokes (`StrokeDescription.continueStroke`, `willContinue = true`), one ~16 ms segment in flight at a
time; moves that arrive meanwhile merge into the next segment. If Android cancels a chain the drag is
replayed on release as in 1.1.

## 1.4: DexCast v5 extras

Hello `proto` is 4. A v5 tablet that gets `reject` "Unsupported protocol 4" from a v4 Mac reconnects with
proto 3 and uses none of the messages below. **A v4 Mac closes the connection on any unknown message type**,
so every 1.4 message is sent only when the peer's `welcome.features` lists its feature:

| Feature    | Messages (tablet → Mac host unless noted) |
|------------|--------------------------------------------|
| `input`    | `mouse`, `wheel` |
| `pen`      | `pen` |
| `gestures` | `gesture` |
| `wake`     | `wake`, hello `wake` |
| `extend`   | `display-mode`, and Mac → tablet `restart` |
| `window`   | Mac → tablet `restart` when the cast window changes |
| `autotune` | `quality` with `auto:true`, `stats` drive the sender's bitrate |
| `record`   | (informational: the sender can record its own stream) |

New hello fields: `deviceToken` (from the last welcome's `trust`; the Mac host now keeps one trusted tablet
in `~/Library/Application Support/DexCast/host-trust.json`, so the tablet reconnects with no code), `wake`
(turn the Mac display on), `quality:"auto"`. An unknown token without a pairing code gets
`reject` "unknown device"; the tablet then forgets its token and asks for the code.

New welcome fields: `trust` (token), `mac` (the host's Wi-Fi MAC, `aa:bb:cc:dd:ee:ff`, for Wake-on-LAN),
`mode` (`mirror` | `extend` | `window`), `features`.

Coordinates are 0…1 of the stream's picture (`stream` = display index from the welcome).

```json
{"type":"mouse","phase":"down","x":0.5,"y":0.5,"stream":0,"button":"left"}      // phase: move|down|up|cancel|hover; button: left|right
{"type":"wheel","x":0.5,"y":0.5,"stream":0,"dx":0,"dy":0.02}                    // finger travel, fraction of the picture
{"type":"pen","phase":"down","x":0.5,"y":0.25,"stream":0,"pressure":0.75,"tiltX":0.1,"tiltY":-0.2,"rotation":45,"barrel":false}
                                                                                // phase: enter|hover|down|move|up|leave; tilt -1…1; rotation degrees
{"type":"gesture","kind":"zoom","phase":"change","scale":1.4}                    // phase: begin|change|end; cumulative scale
{"type":"gesture","kind":"swipe","dir":"up"}                                     // three-finger swipe: up|down|left|right
{"type":"wake"}
{"type":"display-mode","extend":true}
{"type":"restart","reason":"Switching to Extend"}                                // Mac → tablet; reconnect for a fresh welcome
{"type":"quality","preset":"balanced","auto":true}                               // 1.3 peers read only preset
```

What the Mac host does with them (macOS has no public API for some trackpad gestures, so some are
mapped to keyboard shortcuts):

| Message | Mac result |
|---------|------------|
| `mouse` | `CGEvent` mouse down/drag/up at the point on that display (or cast window); right button for `button:"right"`; double-clicks counted |
| `pen`   | mouse events with subtype `tabletPoint` (pressure, tilt, rotation) plus `tabletProximity` enter/leave events, so pressure-aware apps see a tablet; barrel button = right click |
| `wheel` | continuous pixel scroll (`scrollWheelEvent2Source`), clamped to ±4000 px per message |
| `gesture zoom` | ⌘= / ⌘− key presses, one per 25 % of pinch (no public magnify-event API) |
| `gesture swipe` | up: opens Mission Control; down: ⌃↓ (App Exposé); left: ⌃→, right: ⌃← (switch Spaces; the System Settings default shortcuts must be on) |
| `wake`  | `IOPMAssertionDeclareUserActivity` + `caffeinate -u` to light the display; a `PreventUserIdleDisplaySleep` assertion is held while a tablet is connected |
| `display-mode` | creates/removes the virtual display, then sends `restart` and closes |

Mouse, pen, wheel and gestures need **Accessibility** permission for DexCast on the Mac; without it the host
reports `needs-permission accessibility` and ignores input.

## 1.5: DexCast v6 Phone and tablet (Android ↔ Android)

Nothing changes on the Mac side or in 1.4. An Android device can now be the viewer of another Android
device's 1.1 share server (`_dexshare._tcp`, 47110/47112): the receiver uses the same viewer connection it uses
for the Mac, the sender uses the same share server the Mac connects to.

**Invite (new, Android only).** A device with the Phone-and-tablet screen open listens on TCP **47120** and
advertises `_dexpeer._tcp` with TXT `id` (random per-install id, 8–64 of `[0-9a-z-]`) and `name`. Messages use
the normal 4-byte length + JSON framing; one exchange per connection, 4 s timeout, LAN addresses only.

```
sender → receiver  {"type":"cast-invite","v":1,"id":"<sender id>","name":"SM-G991U","port":47110}
receiver → sender  {"type":"invite-reply","accepted":true,"paired":false,"name":"SM-X910"}
                   {"type":"invite-reply","accepted":false,"reason":"already showing ..."}
```

The sender starts its share server first, then invites. The receiver connects back to the **address the invite
came from** (never an address named in the message) on `port`, as an ordinary 1.1 viewer. `paired` tells the
sender whether to show its pairing code.

**Hello additions (receiver → sender share server).** `"peer": true` and `"peerId"`. The share server keeps a
**separate trusted token for peer viewers**, so pairing a phone never unpairs the Mac and a Mac token does not
unlock the peer slot. `revoke` from a peer viewer forgets only the peer token. Old share servers ignore both keys.

**Sender → peer viewer** `{"type":"peer-control","on":bool}` after the welcome and whenever it changes: whether
this device's owner allowed the other device to control it **and** the DexCast input accessibility service is on.
Input (`pointer`, `key`, ...) from a peer viewer is dropped unless allowed. Only sent to peer viewers (never to a Mac).
Rotation still uses 1.3 `size`; the viewer rebuilds its decoder at the new size.

The receiver sends one-finger `pointer` messages (down/move/up/cancel, 0..1 of the sender's screen, moves thinned
to one per 8 ms; a second finger cancels) and `key` back/home/recents. Audio is the 1.3 hello `audio` flag
(Android playback capture: apps that opt out of capture stay silent).

### 1.5 additions in DexCast v7 (worker A: always ready, full touch, typing)

Still Android ↔ Android only; Mac protocol 1.4 is unchanged. The Android share server's `welcome.features` now
also lists `multitouch` and `typing` (a Mac viewer stores the list and ignores names it doesn't know).

**Multi-touch (feature `multitouch`, receiver → sender, peer viewers only).** One finger still uses 1.1 `pointer`.
When a second finger lands the receiver sends `pointer` `cancel`, then the whole gesture as:

```
{"type":"touch","phase":"down"|"move"|"up"|"cancel","pointers":[{"id":0,"x":0.31,"y":0.52},{"id":1,"x":0.70,"y":0.49}]}
```

0..1 coordinates, at most 10 pointers, ids 0..31 unique. A pointer missing from a later frame has lifted; `up`
lifts every remaining finger; `cancel` (empty list allowed) drops the gesture. Moves are thinned to one per 8 ms.
The sender replays it live with `dispatchGesture`: one stroke per finger per segment, `continueStroke` for fingers
already down, a fresh stroke for a new finger, `willContinue=false` for a lifted one, one segment in flight at a
time. If the system cancels the chain, the whole gesture is replayed once at release (all strokes, original timing,
under the 60 s / 10-stroke limits). Pinch, two-finger scroll and two-finger drag work this way. Malformed frames are
dropped, and the 1.5 peer-control rule applies (dropped unless the sender's owner allowed control).

**Typing (feature `typing`).** No new message: the receiver's keyboard sends 1.1 `text` and `key`
(`backspace`, `enter`, `delete`, `tab`). Keyboards that compose a word send only the difference (backspaces back to
the common prefix, then the new text). The sender writes text with `ACTION_SET_TEXT` on the focused field at the
cursor; Enter is `ACTION_IME_ENTER`. Accessibility services can't inject raw key events, so apps that ignore both
(some games, terminals) won't get typing.

**Always ready (no wire change).** A small foreground service (`connectedDevice`) answers invites on 47120 and
advertises `_dexpeer._tcp` whenever "Always ready" is on (also after boot), the Phone-and-tablet screen is open, or
a receiving session is active. The session lives in the service, so leaving the viewer only detaches the picture
(sound and the connection continue); a keyframe is requested when the picture comes back.

### B: DexCast v7 extras (notifications, clipboard/files, remote)

All on the existing authenticated 1.5 control channel unless noted. Nothing here changes 1.4 (Mac) traffic.

**Feature flags.** The peer `hello` may carry `peerFeatures: ["notify","clip-sync","peer-files","remote"]`; the
peer `welcome` adds the same names to `features`. A side only sends a message family the other side listed.

**Notifications (phone → tablet; tablet → phone for replies and dismissals).**

| type | fields | direction |
|---|---|---|
| `notif-post` | `key` (≤256, no control chars), `pkg`, `app` (≤80), `title` (≤200), `text` (≤1000), `canReply`, `when` (ms), optional `icon` (PNG base64 ≤24 000 chars) | phone → tablet |
| `notif-remove` | `key` | phone → tablet (cleared on the phone) |
| `notif-dismiss` | `key` | tablet → phone (swiped away on the tablet) |
| `notif-reply` | `key`, `text` (≤2000) | tablet → phone; sent with the notification's RemoteInput |

Only sent when the phone owner turned on "Phone notifications" in DexCast *and* granted Android Notification access.
Muted apps, DexCast's own, ongoing and group-summary notifications are never sent. On connect the phone sends
its newest 20.

**Clipboard.** 1.3 `clipboard {text}` both ways. Android 10+ only lets the focused app read the clipboard, so
the sender reads it when a DexCast window gains focus or when "Send clipboard" is tapped (toolbar or notification
action). The receiver writes it to its own clipboard. Echo of the text just received is suppressed.

**Files.** 1.3 `file-begin` / `file-chunk` / `file-end` / `file-result`, unchanged (32 KiB chunks, SHA-256),
now in both peer directions. Sources: share sheet ("Send to my phone/tablet"), the "Send file" button, or a drop
onto the viewer. Saved to Downloads/DexCast.

**Remote (phone as touchpad and keyboard).** A *separate* TCP connection, not the casting channel.

- Tablet: listens on TCP **47121**, advertised as **`_dexremote._tcp`**, only while "Let a phone control this
  tablet" is on and the DexCast input Accessibility service is running.
- Mac: the existing host port (`_dexmirror._tcp`); the Mac keeps the remote in its own trust slot
  (`remote-trust.json`) and never replaces the tablet's session or `host-trust.json`.
- Hello: `{"type":"hello","hello":{"proto":5,"remote":true,"name","peerId","pairCode"|"deviceToken",...}}`.
  Pairing is the same 6-digit code then a lasting token. A host without this update answers
  `Unsupported protocol 5`; the phone then says the device needs the DexCast update.
- Welcome: the normal welcome with `session 0`, `codec "none"`, the screen size and `features: ["remote"]`.
- Messages after welcome (phone → host): `pad {dx,dy}` (pixels, each clamped to ±2000), `pad-click {button:
  "left"|"right", phase: "click"|"down"|"up"}`, 1.0 `wheel {x,y,dx,dy,stream:0}`, 1.3 `text {text}`,
  1.3 `key {key}` (adds `escape`, `space`, `undo`), `ping`, `revoke`. Anything else is ignored.
- One remote at a time; a new one replaces the old.

### 0.9.0 phone notifications and clipboard push to the Mac viewer

The Mac viewer lists `notify` in `hello.features`. A sharing Android device that supports it echoes `notify` in that
viewer's `welcome.features` and then sends the same `notif-post` / `notif-remove` messages as on the peer link
(only when the phone owner turned on Phone notifications). The Mac may answer with `notif-reply` and `notif-dismiss`;
the phone ignores those from a Mac that did not negotiate `notify`, and never accepts `notif-post` from a Mac.
Older Macs never list `notify`, so they never receive these messages.

A deliberate "Send clipboard" from Android adds `"push": true` to the 1.3 `clipboard` message. The Mac viewer applies
a pushed clipboard even when its automatic clipboard sharing for that device is off; phones and tablets ignore the
flag, and older viewers treat it as a normal `clipboard` message. Automatic clipboard sync (`clip-sync`) stays
phone ↔ tablet only.

### Host stdin commands (DexCast.app → dexcast-tablet-host)

One per line: `window <CGWindowID>`, `display`, `extend on|off`, `record on|off`, `forget`.
`--window <id>` and `--list-windows` (JSON) are the matching command-line options.

### 0.9.0 camera controls

A Mac Webcam Mixer that supports remote camera controls lists `camera-control` in
`hello.features`. A camera sender echoes it in `welcome.features` for that paired
connection. Both sides wait for negotiation before sending new message types.

- Mixer → camera: `{"type":"cameraControl","cameraControl":{"lens":"front","aeAfLock":true,"torch":false,"preset":"720p30"}}`
- Camera → mixer: `{"type":"cameraCapabilities","cameraCapabilities":{"lenses":["front","back"],"aeAfLock":true,"torch":true,"presets":["720p30","1080p30"]}}`
- Camera → mixer: `{"type":"cameraState","cameraState":{"lens":"back","aeAfLock":false,"torch":false,"preset":"1080p30"}}`

All payload fields are optional. A missing command field leaves that setting alone.
Lenses are `front` and `back`. Presets are `720p30`, `1080p30` and `1080p60`.
Lock, torch and preset capabilities describe the current lens. Unsupported requests
keep the current setting. The camera sends its current capabilities and settings
on connect and after changes. The existing `camera` flip command remains supported.

### 0.9.0 tablet mixer controls

The tablet lists `mixer-controls` in `hello.features`. The screen host echoes the
feature in the paired viewer's welcome. A phone remote's separate control link
does not accept these messages. The screen host relays commands through a
same-user local socket. Only the mixer controls its video output.

- Host → tablet: `{"type":"mixerState","mixerState":{"available":true,"layout":"pip","program":0,"slots":[{"index":0,"name":"Phone","hidden":false}],"zoomOutput":true,"preview":false}}`
- Tablet → host: `{"type":"mixerCommand","mixerCommand":{"action":"setLayout","layout":"pip"}}`

Other actions are `makeMain` and `toggleHide` with `slot` (0–8), and
`setZoomOutput` with `enabled` (boolean). All payload fields are optional.
Incomplete or invalid commands have no effect. A state with `available:false`
means there is no running mixer. `preview:true` means scene edits are routed to
the draft. Zoom output pause/resume takes effect immediately. Monitor selection
continues to use the independent `select` message.

The mixer holds stale source frames for up to 20 seconds. Its Android camera
connections retry after 1, 2, 4, 8 and then 10 seconds. A fresh frame resets the
delay. Studio drafts, color matching, and overlays are local mixer state and
require no protocol changes. The video packet version remains 1.

The Mac screen host can retain pairing tokens for several Android devices while
serving one screen-viewing session at a time. Pairing a new device keeps the
existing devices' tokens. The existing Forget action clears the Mac screen
host's saved pairings. Phone remotes use their separate trust file.



## DexCast Direct ready request (optional, separate from the video protocol)

An opt-in Android connected-device foreground service advertises `_dexready._tcp` as
`DexCast <MODEL>` on a dynamically bound TCP port. The receiver sends one line containing
a fresh 32-byte random nonce encoded as 64 lowercase hex characters. The already-paired
Mac responds with one line containing HMAC-SHA256 (lowercase hex), using the ASCII
64-hex-character native share token as its key and ASCII `DexCast.DirectReady.v1:`
followed by the nonce as its message. The tablet checks its currently trusted Mac tokens;
invalid, truncated, overlong and untrusted responses are rejected. Successful proof returns
`OK\n` and may post a rate-limited notification to request screen sharing. The token itself
is not sent on this endpoint. There is no screen data, input control, capture permission
or remote-start command on this endpoint. The user must tap the notification and approve
Android's screen capture prompt. Disabling the ready switch stops the listener.

The viewer still uses `_dexshare._tcp` and the normal share handshake for actual video.
It prefers live discovery, falls back to the last authenticated address and port, and
backs off between retry cycles. Multiple matching legacy model advertisements are
treated as ambiguous rather than selecting randomly. Existing installations have per-model
trust files: same-model devices still require disambiguation (only one sharing at a time).
