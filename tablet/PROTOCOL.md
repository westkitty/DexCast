# DexCast tablet-mirror protocol v1

**Protocol version: 1 (frozen 2026-12-02). Any wire change must bump this line and the `version` byte.**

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
