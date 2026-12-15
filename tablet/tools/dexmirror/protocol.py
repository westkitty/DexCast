"""DexCast tablet-mirror protocol v1: framing, packet header, FEC, control messages.

Mirrors tablet/host/Sources/DexMirrorProtocol (Swift) and the Kotlin Protocol.kt.
All integers are big-endian. If PROTOCOL.md's version line changes, bump PROTOCOL_VERSION.
"""
from __future__ import annotations

import hmac
import json
import struct
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

PROTOCOL_VERSION = 1
MAGIC = 0x444D
HEADER_SIZE = 32
HEADER_STRUCT = struct.Struct(">HBBBBHHHIIQI")
assert HEADER_STRUCT.size == HEADER_SIZE

FLAG_KEYFRAME = 0x01
FLAG_PARITY = 0x02
FLAG_PARAMSETS = 0x04

CONTROL_PORT = 47100
TCP_VIDEO_PORT = 47101
UDP_VIDEO_PORT = 47102

CLIENT_HELLO_PREFIX = b"DMC1"
CLIENT_HELLO_SIZE = 12
DEFAULT_FRAG_SIZE = 1200
DEFAULT_FEC_GROUP = 8


class ProtocolError(Exception):
    pass


# --------------------------------------------------------------------------- header
@dataclass(frozen=True)
class PacketHeader:
    flags: int
    stream: int
    fec_group: int
    frag_size: int
    index: int
    data_count: int
    frame_seq: int
    frame_len: int
    capture_us: int
    encode_us: int

    @property
    def keyframe(self) -> bool:
        return bool(self.flags & FLAG_KEYFRAME)

    @property
    def parity(self) -> bool:
        return bool(self.flags & FLAG_PARITY)

    @property
    def has_parameter_sets(self) -> bool:
        return bool(self.flags & FLAG_PARAMSETS)

    def encode(self) -> bytes:
        return HEADER_STRUCT.pack(MAGIC, PROTOCOL_VERSION, self.flags, self.stream, self.fec_group,
                                  self.frag_size, self.index, self.data_count, self.frame_seq,
                                  self.frame_len, self.capture_us, self.encode_us)

    @staticmethod
    def decode(packet: bytes) -> "PacketHeader":
        if len(packet) < HEADER_SIZE:
            raise ProtocolError("packet shorter than header")
        (magic, version, flags, stream, fec, frag, idx, count, seq, flen, cap, enc) = \
            HEADER_STRUCT.unpack_from(packet)
        if magic != MAGIC:
            raise ProtocolError("bad magic")
        if version != PROTOCOL_VERSION:
            raise ProtocolError(f"unsupported version {version}")
        return PacketHeader(flags, stream, fec, frag, idx, count, seq, flen, cap, enc)


def encode_client_hello(token: int) -> bytes:
    return CLIENT_HELLO_PREFIX + struct.pack(">Q", token)


def decode_client_hello(data: bytes) -> Optional[int]:
    if len(data) != CLIENT_HELLO_SIZE or data[:4] != CLIENT_HELLO_PREFIX:
        return None
    return struct.unpack(">Q", data[4:])[0]


# --------------------------------------------------------------------------- fragmenting
def fragment_frame(frame: bytes, *, stream: int, frame_seq: int, keyframe: bool,
                   has_parameter_sets: bool, capture_us: int, encode_us: int,
                   frag_size: int = DEFAULT_FRAG_SIZE, fec_group: int = DEFAULT_FEC_GROUP) -> List[bytes]:
    """Split one Annex B frame into datagrams; each group's parity packet follows the group."""
    if not (0 < frag_size <= 0xFFFF) or not (0 <= fec_group <= 0xFF):
        raise ValueError("bad frag_size/fec_group")
    data_count = max(1, -(-len(frame) // frag_size))
    if data_count > 0xFFFF:
        raise ValueError("frame too large")
    flags = (FLAG_KEYFRAME if keyframe else 0) | (FLAG_PARAMSETS if has_parameter_sets else 0)

    def hdr(f: int, index: int) -> bytes:
        return PacketHeader(f, stream, fec_group, frag_size, index, data_count, frame_seq & 0xFFFFFFFF,
                            len(frame), capture_us, encode_us).encode()

    out: List[bytes] = []
    parity = bytearray(frag_size)
    for i in range(data_count):
        chunk = frame[i * frag_size:(i + 1) * frag_size]
        out.append(hdr(flags, i) + chunk)
        if fec_group:
            for j, b in enumerate(chunk):
                parity[j] ^= b
            if i % fec_group == fec_group - 1 or i == data_count - 1:
                out.append(hdr(flags | FLAG_PARITY, i // fec_group) + bytes(parity))
                parity = bytearray(frag_size)
    return out


def serial_newer(a: int, b: int) -> bool:
    """32-bit serial-number arithmetic: is a newer than b?"""
    return a != b and ((a - b) & 0xFFFFFFFF) < 0x80000000


@dataclass
class Frame:
    stream: int
    frame_seq: int
    keyframe: bool
    has_parameter_sets: bool
    capture_us: int
    encode_us: int
    data: bytes
    recovered_fragments: int = 0


NEED_KEYFRAME = "need_keyframe"


class Reassembler:
    """Reference receiver, same policy as the Swift/Kotlin ones (PROTOCOL.md 'Receiver policy')."""
    MAX_PENDING = 8

    class _Pending:
        def __init__(self, h: PacketHeader):
            self.h = h
            self.fragments: List[Optional[bytes]] = [None] * h.data_count
            self.parity: Dict[int, bytes] = {}
            self.received = 0
            self.recovered = 0

    def __init__(self, stream: int):
        self.stream = stream
        self.pending: Dict[int, Reassembler._Pending] = {}
        self.last_delivered: Optional[int] = None
        self.waiting_for_keyframe = True
        self.frames_lost = 0
        self.fragments_recovered = 0

    def reset(self) -> None:
        self.pending.clear()
        self.last_delivered = None
        self.waiting_for_keyframe = True

    def push(self, packet: bytes) -> list:
        try:
            h = PacketHeader.decode(packet)
        except ProtocolError:
            return []
        if h.stream != self.stream or h.data_count == 0:
            return []
        if self.last_delivered is not None and not serial_newer(h.frame_seq, self.last_delivered):
            return []
        p = self.pending.get(h.frame_seq)
        if p is None:
            p = self._Pending(h)
            self.pending[h.frame_seq] = p
            if len(self.pending) > self.MAX_PENDING:
                oldest = self.pending.keys().__iter__().__next__()
                for k in self.pending:
                    if serial_newer(oldest, k):
                        oldest = k
                del self.pending[oldest]
        payload = packet[HEADER_SIZE:]
        if h.parity:
            p.parity[h.index] = payload
        else:
            if h.index >= len(p.fragments) or p.fragments[h.index] is not None:
                return []
            p.fragments[h.index] = payload
            p.received += 1
        self._repair(p)
        if p.received != len(p.fragments):
            return []
        return self._complete(p)

    @staticmethod
    def _expected_len(h: PacketHeader, i: int) -> int:
        return h.frag_size if i < h.data_count - 1 else h.frame_len - (h.data_count - 1) * h.frag_size

    def _repair(self, p: "_Pending") -> None:
        k = p.h.fec_group
        if k <= 0:
            return
        for g, par in list(p.parity.items()):
            lo, hi = g * k, min(g * k + k, len(p.fragments))
            if lo >= hi:
                continue
            missing = [i for i in range(lo, hi) if p.fragments[i] is None]
            if len(missing) != 1:
                continue
            m = missing[0]
            acc = bytearray(par)
            for j in range(lo, hi):
                if j != m:
                    for n, b in enumerate(p.fragments[j]):
                        acc[n] ^= b
            ln = self._expected_len(p.h, m)
            if 0 <= ln <= len(acc):
                p.fragments[m] = bytes(acc[:ln])
                p.received += 1
                p.recovered += 1

    def _complete(self, p: "_Pending") -> list:
        h = p.h
        older = [s for s in self.pending if s != h.frame_seq and not serial_newer(s, h.frame_seq)]
        lost = len(older)
        if self.last_delivered is not None:
            gap = (h.frame_seq - self.last_delivered) & 0xFFFFFFFF
            if gap > 1:
                lost = max(lost, gap - 1)
        for s in older:
            del self.pending[s]
        del self.pending[h.frame_seq]
        self.last_delivered = h.frame_seq
        self.fragments_recovered += p.recovered
        if lost > 0:
            self.frames_lost += lost
            if not h.keyframe:
                self.waiting_for_keyframe = True
        if self.waiting_for_keyframe and not h.keyframe:
            return [(NEED_KEYFRAME, self.stream)]
        self.waiting_for_keyframe = False
        return [Frame(h.stream, h.frame_seq, h.keyframe, h.has_parameter_sets, h.capture_us,
                      h.encode_us, b"".join(p.fragments), p.recovered)]


# --------------------------------------------------------------------------- stream framing
class StreamDeframer:
    """Incremental de-framer: width 4 for control (u32 length), 2 for TCP video (u16)."""

    def __init__(self, width: int, max_message: int = 1 << 20):
        if width not in (2, 4):
            raise ValueError("width must be 2 or 4")
        self.width = width
        self.max_message = max_message
        self.buf = bytearray()

    def push(self, chunk: bytes) -> List[bytes]:
        self.buf += chunk
        out, pos = [], 0
        while len(self.buf) - pos >= self.width:
            ln = int.from_bytes(self.buf[pos:pos + self.width], "big")
            if ln > self.max_message:
                raise ProtocolError(f"message too large: {ln}")
            if len(self.buf) - pos - self.width < ln:
                break
            out.append(bytes(self.buf[pos + self.width:pos + self.width + ln]))
            pos += self.width + ln
        del self.buf[:pos]
        return out


def frame16(packet: bytes) -> bytes:
    if len(packet) > 0xFFFF:
        raise ValueError("packet too large for 16-bit length")
    return struct.pack(">H", len(packet)) + packet


# --------------------------------------------------------------------------- control
def encode_control(msg: dict) -> bytes:
    body = json.dumps(msg, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return struct.pack(">I", len(body)) + body


def parse_control(body: bytes) -> dict:
    """Validates required fields per PROTOCOL.md; returns the decoded dict."""
    try:
        m = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as e:
        raise ProtocolError(f"invalid JSON: {e}")
    if not isinstance(m, dict) or not isinstance(m.get("type"), str):
        raise ProtocolError("missing type")
    t = m["type"]

    def need(key, typ, obj=m):
        v = obj.get(key) if isinstance(obj, dict) else None
        ok = isinstance(v, typ) and (typ is bool or not isinstance(v, bool))
        if not ok:
            raise ProtocolError(f"{t}: missing/invalid {key}")

    if t == "hello":
        need("hello", dict)
        h = m["hello"]
        for k in ("proto", "maxWidth", "maxHeight", "maxFps"):
            need(k, int, h)
        for k in ("pairCode", "name"):
            need(k, str, h)
        if h.get("transport") not in ("udp", "tcp"):
            raise ProtocolError("hello: bad transport")
    elif t == "welcome":
        need("welcome", dict)
        w = m["welcome"]
        for k in ("session", "codec"):
            need(k, str, w)
        for k in ("udpPort", "tcpVideoPort", "fps"):
            need(k, int, w)
        need("displays", list, w)
        if not w["session"].isdigit() or int(w["session"]) >= 1 << 64:
            raise ProtocolError("welcome: session must be a uint64 decimal string")
        for d in w["displays"]:
            for k in ("stream", "width", "height"):
                need(k, int, d)
            need("name", str, d)
            need("builtin", bool, d)
    elif t == "reject":
        pass  # reason optional on parse (host tolerates absence)
    elif t in ("select", "state"):
        if m.get("mode") not in ("single", "both"):
            raise ProtocolError(f"{t}: bad mode")
        if "stream" in m:
            need("stream", int)
    elif t == "keyframe":
        need("stream", int)
    elif t == "ping":
        need("t", int)
    elif t == "pong":
        need("t", int)
        need("host", int)
    else:
        raise ProtocolError(f"unknown type {t}")
    return m


def hello(pair_code: str, name: str = "test", max_width: int = 2960, max_height: int = 1848,
          max_fps: int = 120, transport: str = "udp", proto: int = PROTOCOL_VERSION) -> dict:
    return {"type": "hello", "hello": {"proto": proto, "pairCode": pair_code, "name": name,
            "maxWidth": max_width, "maxHeight": max_height, "maxFps": max_fps, "transport": transport}}


def select(mode: str, stream: int) -> dict:
    return {"type": "select", "mode": mode, "stream": stream}


def keyframe(stream: int) -> dict:
    return {"type": "keyframe", "stream": stream}


def ping(t: int) -> dict:
    return {"type": "ping", "t": t}


def pong(t: int, host: int) -> dict:
    return {"type": "pong", "t": t, "host": host}


def state(mode: str, stream: int) -> dict:
    return {"type": "state", "mode": mode, "stream": stream}


def reject(reason: str) -> dict:
    return {"type": "reject", "reason": reason}


def welcome(session: int, displays: list, *, udp_port: int = UDP_VIDEO_PORT,
            tcp_port: int = TCP_VIDEO_PORT, codec: str = "hevc", fps: int = 60) -> dict:
    return {"type": "welcome", "welcome": {"session": str(session), "udpPort": udp_port,
            "tcpVideoPort": tcp_port, "codec": codec, "fps": fps, "displays": displays}}


# --------------------------------------------------------------------------- security helpers
def fit_size(width: int, height: int, max_width: int, max_height: int) -> Tuple[int, int]:
    """Fit into the client's maximum, keep aspect, even dimensions (same as Swift fitSize)."""
    if min(width, height, max_width, max_height) <= 0:
        return (0, 0)
    scale = min(1.0, max_width / width, max_height / height)
    w, h = int(width * scale), int(height * scale)
    w -= w % 2
    h -= h % 2
    return (max(w, 2), max(h, 2))


def is_lan_address(host: str) -> bool:
    h = host.lower().split("%")[0]
    if h.startswith("::ffff:"):
        h = h[7:]
    parts = h.split(".")
    if len(parts) == 4:
        try:
            o = [int(p) for p in parts]
        except ValueError:
            return False
        if any(not 0 <= x <= 255 for x in o):
            return False
        return (o[0] in (10, 127) or o[:2] == [192, 168] or o[:2] == [169, 254]
                or (o[0] == 172 and 16 <= o[1] <= 31))
    if h == "::1":
        return True
    return h[:3] in ("fe8", "fe9", "fea", "feb") or h[:2] in ("fc", "fd")


class PairingGate:
    """Six-digit pairing code with lockout after repeated failures (matches Swift PairingGate)."""

    def __init__(self, code: str, max_failures: int = 5, lockout_seconds: float = 30.0):
        self.code, self.max_failures, self.lockout_seconds = code, max_failures, lockout_seconds
        self.failures = 0
        self.locked_until = 0.0

    def check(self, attempt: str, now: float) -> str:
        if now < self.locked_until:
            return "locked"
        if hmac.compare_digest(attempt.encode(), self.code.encode()):
            self.failures = 0
            return "accepted"
        self.failures += 1
        if self.failures >= self.max_failures:
            self.failures = 0
            self.locked_until = now + self.lockout_seconds
        return "rejected"
