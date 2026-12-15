"""Annex B helpers for HEVC: NAL splitting, access-unit splitting, AVCC conversion."""
from __future__ import annotations

from typing import Iterator, List, Tuple

START_CODE = b"\x00\x00\x00\x01"

HEVC_VPS, HEVC_SPS, HEVC_PPS, HEVC_AUD = 32, 33, 34, 35
HEVC_IRAP = range(16, 22)  # BLA/IDR/CRA


def hevc_nal_type(nal: bytes) -> int:
    return (nal[0] >> 1) & 0x3F


def split_nals(stream: bytes) -> List[bytes]:
    """Split Annex B bytes (3- or 4-byte start codes) into NAL units (without start codes)."""
    nals, i, n = [], 0, len(stream)
    starts = []
    while i + 3 <= n:
        if stream[i] == 0 and stream[i + 1] == 0 and stream[i + 2] == 1:
            starts.append(i + 3)
            i += 3
        else:
            i += 1
    for k, s in enumerate(starts):
        e = (starts[k + 1] - 3) if k + 1 < len(starts) else n
        nal = stream[s:e]
        while nal.endswith(b"\x00") and k + 1 < len(starts):  # 4-byte start code's leading zero
            nal = nal[:-1]
        if nal:
            nals.append(nal)
    return nals


def join_nals(nals: List[bytes]) -> bytes:
    return b"".join(START_CODE + n for n in nals)


class AccessUnitSplitter:
    """Incrementally turns an HEVC Annex B byte stream into access units.

    Relies on the encoder emitting access unit delimiters (x265 `aud=1`). An AUD is exactly
    3 bytes after its start code (2-byte NAL header + 1 payload byte); seeing one at the head of the
    buffer means the previous access unit is complete, so a frame is released the moment the *next*
    frame's first bytes arrive (no extra wait for NAL termination). AUDs are not forwarded
    (VideoToolbox emits none, so the host doesn't either).
    """

    def __init__(self):
        self.buf = bytearray()
        self.current: List[bytes] = []

    @staticmethod
    def _find_start(b: bytearray, frm: int) -> int:
        i = b.find(b"\x00\x00\x01", frm)
        return i

    def push(self, chunk: bytes) -> List[bytes]:
        self.buf += chunk
        out: List[bytes] = []
        b = self.buf
        while True:
            head = self._find_start(b, 0)
            if head < 0:
                # keep at most the 2 trailing bytes that could start a start code
                del b[:max(0, len(b) - 2)]
                break
            if head > 0:
                del b[:head]  # leading zero byte(s) of a 4-byte start code / junk
            if len(b) < 5:
                break
            if hevc_nal_type(b[3:5]) == HEVC_AUD:
                if len(b) < 6:
                    break
                if self.current:
                    out.append(join_nals(self.current))
                    self.current = []
                del b[:6]
                continue
            nxt = self._find_start(b, 3)
            if nxt < 0:
                break
            end = nxt - 1 if b[nxt - 1] == 0 else nxt
            nal = bytes(b[3:end])
            del b[:nxt]
            if nal:
                self.current.append(nal)
        return out


def au_info(au: bytes) -> Tuple[bool, bool]:
    """(is_keyframe, starts_with_parameter_sets) for an HEVC Annex B access unit."""
    nals = split_nals(au)
    types = [hevc_nal_type(n) for n in nals]
    return any(t in HEVC_IRAP for t in types), bool(types) and types[0] == HEVC_VPS


def avcc_to_annexb(avcc: bytes, length_size: int = 4, parameter_sets: List[bytes] = ()) -> bytes:
    if length_size not in (1, 2, 4):
        raise ValueError("bad length size")
    out = bytearray()
    for ps in parameter_sets:
        out += START_CODE + ps
    pos = 0
    while pos < len(avcc):
        if pos + length_size > len(avcc):
            raise ValueError("truncated")
        ln = int.from_bytes(avcc[pos:pos + length_size], "big")
        pos += length_size
        if ln == 0 or pos + ln > len(avcc):
            raise ValueError("truncated")
        out += START_CODE + avcc[pos:pos + ln]
        pos += ln
    return bytes(out)
