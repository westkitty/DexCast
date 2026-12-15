#!/usr/bin/env python3
"""Reference tablet-side client for the loopback streamer (and, in principle, the real host).

Used by tablet/tests/test_loopback_e2e.py and handy for a quick manual check:
  python3 tablet/tools/loopback_client.py --pair-code 123456 --seconds 5 --switch-every 2
Writes received Annex B to --out-dir/stream<N>.h265 so you can `ffplay` or `ffprobe` it.
"""
from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import threading
import time
from typing import Dict, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dexmirror import protocol as P  # noqa: E402


class Client:
    def __init__(self, host="127.0.0.1", control_port=P.CONTROL_PORT, pair_code="000000",
                 transport="udp", max_width=2960, max_height=1848, max_fps=120, name="loopback-client"):
        self.host, self.control_port, self.pair_code, self.transport = host, control_port, pair_code, transport
        self.max_width, self.max_height, self.max_fps, self.name = max_width, max_height, max_fps, name
        self.frames: List[P.Frame] = []
        self.messages: List[dict] = []
        self.rejected: Optional[str] = None
        self.welcome: Optional[dict] = None
        self.reasm: Dict[int, P.Reassembler] = {0: P.Reassembler(0), 1: P.Reassembler(1)}
        self.keyframe_requests = 0
        self.lock = threading.Condition()
        self.stop_evt = threading.Event()
        self.ctrl: Optional[socket.socket] = None
        self.vsock: Optional[socket.socket] = None
        self.rtts: List[float] = []

    # ---- connect
    def connect(self, timeout=10.0) -> None:
        self.ctrl = socket.create_connection((self.host, self.control_port), timeout=timeout)
        self.ctrl.settimeout(None)
        self.send(P.hello(self.pair_code, self.name, self.max_width, self.max_height, self.max_fps, self.transport))
        threading.Thread(target=self._control_reader, daemon=True).start()
        end = time.monotonic() + timeout
        with self.lock:
            while self.welcome is None and self.rejected is None and time.monotonic() < end:
                self.lock.wait(0.1)
        if self.rejected is not None:
            raise ConnectionRefusedError(self.rejected)
        if self.welcome is None:
            raise TimeoutError("no welcome")
        w = self.welcome["welcome"]
        token = int(w["session"])
        if self.transport == "tcp":
            self.vsock = socket.create_connection((self.host, w["tcpVideoPort"]), timeout=timeout)
            self.vsock.settimeout(None)
            self.vsock.sendall(P.encode_client_hello(token))
            threading.Thread(target=self._tcp_video_reader, daemon=True).start()
        else:
            self.vsock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            self.vsock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 << 20)
            self._udp_addr = (self.host, w["udpPort"])
            self.vsock.sendto(P.encode_client_hello(token), self._udp_addr)
            threading.Thread(target=self._udp_video_reader, daemon=True).start()
            threading.Thread(target=self._udp_keepalive, args=(token,), daemon=True).start()
        threading.Thread(target=self._pinger, daemon=True).start()

    def send(self, msg: dict) -> None:
        self.ctrl.sendall(P.encode_control(msg))

    # ---- readers
    def _control_reader(self) -> None:
        d = P.StreamDeframer(4)
        try:
            while not self.stop_evt.is_set():
                chunk = self.ctrl.recv(65536)
                if not chunk:
                    break
                for body in d.push(chunk):
                    m = P.parse_control(body)
                    with self.lock:
                        self.messages.append(m)
                        if m["type"] == "welcome":
                            self.welcome = m
                        elif m["type"] == "reject":
                            self.rejected = m.get("reason", "")
                        elif m["type"] == "pong":
                            self.rtts.append((time.monotonic_ns() // 1000 - m["t"]) / 1000.0)
                        self.lock.notify_all()
        except (OSError, P.ProtocolError):
            pass
        with self.lock:
            self.lock.notify_all()

    def _deliver(self, packet: bytes) -> None:
        try:
            h = P.PacketHeader.decode(packet)
        except P.ProtocolError:
            return
        r = self.reasm.get(h.stream)
        if r is None:
            return
        for ev in r.push(packet):
            if isinstance(ev, P.Frame):
                with self.lock:
                    self.frames.append(ev)
                    self.lock.notify_all()
            else:
                self.keyframe_requests += 1
                try:
                    self.send(P.keyframe(ev[1]))
                except OSError:
                    pass

    def _udp_video_reader(self) -> None:
        while not self.stop_evt.is_set():
            try:
                data, _ = self.vsock.recvfrom(2048)
            except OSError:
                return
            self._deliver(data)

    def _udp_keepalive(self, token: int) -> None:
        while not self.stop_evt.wait(1.0):
            try:
                self.vsock.sendto(P.encode_client_hello(token), self._udp_addr)
            except OSError:
                return

    def _tcp_video_reader(self) -> None:
        d = P.StreamDeframer(2)
        try:
            while not self.stop_evt.is_set():
                chunk = self.vsock.recv(65536)
                if not chunk:
                    return
                for pkt in d.push(chunk):
                    self._deliver(pkt)
        except OSError:
            return

    def _pinger(self) -> None:
        while not self.stop_evt.wait(0.5):
            try:
                self.send(P.ping(time.monotonic_ns() // 1000))
            except OSError:
                return

    # ---- helpers
    def wait_for(self, pred, timeout=10.0):
        end = time.monotonic() + timeout
        with self.lock:
            while time.monotonic() < end:
                v = pred()
                if v:
                    return v
                self.lock.wait(0.05)
        return None

    def frames_for(self, stream: int, since: int = 0) -> List[P.Frame]:
        return [f for f in self.frames[since:] if f.stream == stream]

    def select(self, mode: str, stream: int) -> None:
        self.send(P.select(mode, stream))

    def close(self) -> None:
        self.stop_evt.set()
        for s in (self.ctrl, self.vsock):
            try:
                if s:
                    s.close()
            except OSError:
                pass


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--pair-code", required=True)
    ap.add_argument("--transport", choices=["udp", "tcp"], default="udp")
    ap.add_argument("--seconds", type=float, default=5)
    ap.add_argument("--switch-every", type=float, default=0, help="alternate streams every N seconds")
    ap.add_argument("--out-dir", help="write stream0.h265 / stream1.h265 here")
    a = ap.parse_args()
    c = Client(a.host, pair_code=a.pair_code, transport=a.transport)
    c.connect()
    print(json.dumps(c.welcome))
    t0, stream, nxt = time.monotonic(), 0, a.switch_every
    while time.monotonic() - t0 < a.seconds:
        time.sleep(0.05)
        if a.switch_every and time.monotonic() - t0 >= nxt:
            stream ^= 1
            nxt += a.switch_every
            c.select("single", stream)
            print(f"switched to stream {stream}")
    c.close()
    per = {s: len(c.frames_for(s)) for s in (0, 1)}
    print(json.dumps({"frames": per, "keyframeRequests": c.keyframe_requests,
                      "medianRttMs": sorted(c.rtts)[len(c.rtts) // 2] if c.rtts else None}))
    if a.out_dir:
        os.makedirs(a.out_dir, exist_ok=True)
        for s in (0, 1):
            with open(os.path.join(a.out_dir, f"stream{s}.h265"), "wb") as f:
                for fr in c.frames_for(s):
                    f.write(fr.data)
    return 0 if sum(per.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
