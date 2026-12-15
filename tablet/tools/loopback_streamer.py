#!/usr/bin/env python3
"""DexCast tablet-mirror LOOPBACK TEST STREAMER (Linux/macOS, no Mac capture needed).

Speaks protocol v1 (tablet/PROTOCOL.md) and streams a test-pattern HEVC feed for two fake displays
(stream 0 "built-in" 1280x800, stream 1 "external" 1920x1080) with `select` single/both switching,
`keyframe` requests, ping/pong, pairing code, UDP (+XOR FEC) and TCP video. It exists so the Android
client can be exercised without the Mac host. It is NOT the real host: no screen capture, no
Bonjour, no low-latency tuning, and software x265 encoding via ffmpeg.

Usage examples
  # Android emulator (reaches the host at 10.0.2.2) or `adb reverse tcp:47100 tcp:47100` etc. over USB:
  python3 tablet/tools/loopback_streamer.py --pair-code 123456
  # Real tablet on the same LAN (still LAN-only: non-private peers are refused):
  python3 tablet/tools/loopback_streamer.py --bind 0.0.0.0 --pair-code 123456
  # Exercise FEC / keyframe recovery with 5% random UDP loss:
  python3 tablet/tools/loopback_streamer.py --loss 0.05

Requires: python3.9+, ffmpeg with libx265 (apt install ffmpeg). Standard library only.
Known behaviour: an access unit is released when the next frame's first bytes arrive, so the test feed
adds up to one frame interval. A switch replays the cached GOP in one burst (--switch-mode replay) so
it is near-instant but looks like a burst; a `keyframe` request restarts that stream's encoder (~0.3 s).
"""
from __future__ import annotations

import argparse
import json
import os
import random
import secrets
import select as selectmod
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
from typing import Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from dexmirror import protocol as P  # noqa: E402
from dexmirror.annexb import AccessUnitSplitter, au_info  # noqa: E402

T0 = time.monotonic()


def now_us() -> int:
    """Host clock in microseconds (monotonic, arbitrary epoch) used for captureUs and pong.host."""
    return int((time.monotonic() - T0) * 1_000_000) + 1_000_000


def emit(event: str, **kv) -> None:
    print(json.dumps({"event": event, **kv}, sort_keys=True), flush=True)


# --------------------------------------------------------------------------- fake displays
class FakeDisplay:
    def __init__(self, stream: int, name: str, width: int, height: int, builtin: bool, pattern: str):
        self.stream, self.name, self.width, self.height = stream, name, width, height
        self.builtin, self.pattern = builtin, pattern

    def info(self, w: int, h: int) -> dict:
        return {"stream": self.stream, "name": self.name, "width": w, "height": h, "builtin": self.builtin}


def have_drawtext() -> bool:
    try:
        out = subprocess.run(["ffmpeg", "-hide_banner", "-filters"], capture_output=True, text=True, timeout=10).stdout
    except Exception:
        return False
    return " drawtext " in out


class Encoder:
    """One ffmpeg/x265 process producing access units for a fake display. restart() = new IDR."""

    def __init__(self, disp: FakeDisplay, w: int, h: int, fps: int, mbps: float, keyint_s: float,
                 text: bool, on_au):
        self.disp, self.w, self.h, self.fps, self.mbps, self.keyint_s = disp, w, h, fps, mbps, keyint_s
        self.text, self.on_au = text, on_au
        self.proc: Optional[subprocess.Popen] = None
        self.gen = 0
        self.lock = threading.Lock()
        self.last_restart = 0.0

    def _cmd(self) -> List[str]:
        d = self.disp
        src = (f"testsrc2=s={self.w}x{self.h}:r={self.fps}" if d.pattern == "testsrc2"
               else f"testsrc=s={self.w}x{self.h}:r={self.fps}")
        vf = ["format=yuv420p"] if d.pattern == "testsrc2" else ["hue=h=140", "format=yuv420p"]
        if self.text:
            size = max(24, self.h // 12)
            label = f"DISPLAY {d.stream} {'BUILT-IN' if d.builtin else 'EXTERNAL'} {self.w}x{self.h}"
            vf.append(f"drawtext=text='{label}':x=(w-tw)/2:y=h*0.12:fontsize={size}:fontcolor=white:"
                      f"box=1:boxcolor=black@0.7:boxborderw=12")
            vf.append(f"drawtext=text='frame %{{n}}':x=(w-tw)/2:y=h*0.80:fontsize={size}:fontcolor=yellow:"
                      f"box=1:boxcolor=black@0.7:boxborderw=12")
        keyint = max(1, int(self.fps * self.keyint_s))
        x265 = (f"keyint={keyint}:min-keyint={keyint}:scenecut=0:bframes=0:repeat-headers=1:aud=1:"
                f"slices=1:log-level=none")
        kbps = int(self.mbps * 1000)
        return ["ffmpeg", "-loglevel", "error", "-nostdin", "-re", "-f", "lavfi", "-i", src,
                "-vf", ",".join(vf), "-c:v", "libx265", "-preset", "ultrafast", "-tune", "zerolatency",
                "-b:v", f"{kbps}k", "-maxrate", f"{int(kbps * 1.5)}k", "-bufsize", f"{kbps}k",
                "-x265-params", x265, "-f", "hevc", "pipe:1"]

    def start(self) -> None:
        with self.lock:
            self._start_locked()

    def _start_locked(self) -> None:
        self._stop_locked()
        self.gen += 1
        gen = self.gen
        self.proc = subprocess.Popen(self._cmd(), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
        self.last_restart = time.monotonic()
        threading.Thread(target=self._reader, args=(self.proc, gen), daemon=True).start()

    def _stop_locked(self) -> None:
        p, self.proc = self.proc, None
        if p and p.poll() is None:
            p.kill()
            try:
                p.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass

    def stop(self) -> None:
        with self.lock:
            self.gen += 1
            self._stop_locked()

    def restart(self, min_interval: float = 0.3) -> bool:
        """Force a new IDR by restarting the encoder (ffmpeg can't be told to force one live)."""
        with self.lock:
            if time.monotonic() - self.last_restart < min_interval:
                return False
            self._start_locked()
            return True

    def _reader(self, proc: subprocess.Popen, gen: int) -> None:
        sp = AccessUnitSplitter()
        fd = proc.stdout.fileno()
        while True:
            try:
                chunk = os.read(fd, 1 << 16)
            except OSError:
                return
            if not chunk:
                return
            if gen != self.gen:
                return
            for au in sp.push(chunk):
                if gen != self.gen:
                    return
                self.on_au(self.disp.stream, au)


# --------------------------------------------------------------------------- session
class Session:
    def __init__(self, ctrl: socket.socket, peer: Tuple[str, int], hello: dict, sizes: Dict[int, Tuple[int, int]]):
        self.ctrl, self.peer, self.hello = ctrl, peer, hello
        self.token = secrets.randbits(64)
        self.mode = "single"
        self.primary = 0
        self.active = {0}
        self.need_idr = {0, 1}
        self.frame_seq = {0: 0, 1: 0}
        self.sizes = sizes
        self.udp_addr: Optional[Tuple[str, int]] = None
        self.tcp_sock: Optional[socket.socket] = None
        self.lock = threading.Lock()
        self.sent_frames = {0: 0, 1: 0}
        self.sent_bytes = 0
        self.dropped_udp = 0
        self.switch_marks: Dict[int, float] = {}
        self.send_lock = threading.Lock()

    @property
    def transport(self) -> str:
        return self.hello["hello"]["transport"]


class Streamer:
    def __init__(self, a: argparse.Namespace):
        self.a = a
        self.gate = P.PairingGate(a.pair_code or "%06d" % secrets.randbelow(1_000_000))
        self.rng = random.Random(a.seed)
        self.session: Optional[Session] = None
        self.slock = threading.Lock()
        self.stop_evt = threading.Event()
        self.displays = [FakeDisplay(0, "Loopback built-in", 1280, 800, True, "testsrc2"),
                         FakeDisplay(1, "Loopback external", 1920, 1080, False, "testsrc")]
        self.encoders: Dict[int, Encoder] = {}
        self.text = (not a.no_text) and have_drawtext()
        self.udp: Optional[socket.socket] = None
        self.vlock = threading.RLock()
        self.gop: Dict[int, list] = {0: [], 1: []}

    # ---- video out
    def on_au(self, stream: int, au: bytes) -> None:
        key, params = au_info(au)
        with self.vlock:
            # Keep the current GOP of every stream (shown or not) so a switch can replay it at once.
            if key:
                self.gop[stream] = [(au, key, params)]
            elif self.gop[stream]:
                self.gop[stream].append((au, key, params))
            s = self.session
            if s is None:
                return
            with s.lock:
                if stream not in s.active or self._sink(s) is None:
                    return
                if stream in s.need_idr:
                    if not key:
                        return
                    s.need_idr.discard(stream)
                    self._mark_switch(s, stream)
            self._send_au(s, stream, au, key, params)

    @staticmethod
    def _sink(s: Session):
        return s.tcp_sock if s.transport == "tcp" else s.udp_addr

    @staticmethod
    def _mark_switch(s: Session, stream: int) -> None:
        t = s.switch_marks.pop(stream, None)
        if t is not None:
            emit("switch-first-frame", stream=stream, ms=round((time.monotonic() - t) * 1000, 1))

    def _send_au(self, s: Session, stream: int, au: bytes, key: bool, params: bool) -> None:
        with s.lock:
            seq = s.frame_seq[stream]
            s.frame_seq[stream] = (seq + 1) & 0xFFFFFFFF
            tcp, addr = s.tcp_sock, s.udp_addr
        if s.transport == "tcp":
            if tcp is None:
                return
            pkts = P.fragment_frame(au, stream=stream, frame_seq=seq, keyframe=key, has_parameter_sets=params,
                                    capture_us=now_us(), encode_us=0, fec_group=0)
            data = b"".join(P.frame16(p) for p in pkts)
            try:
                with s.send_lock:
                    tcp.sendall(data)
            except OSError:
                return
            s.sent_bytes += len(data)
        else:
            if addr is None or self.udp is None:
                return
            pkts = P.fragment_frame(au, stream=stream, frame_seq=seq, keyframe=key, has_parameter_sets=params,
                                    capture_us=now_us(), encode_us=0, fec_group=self.a.fec_group)
            for p in pkts:
                if self.a.loss > 0 and self.rng.random() < self.a.loss:
                    s.dropped_udp += 1
                    continue
                try:
                    self.udp.sendto(p, addr)
                except OSError:
                    pass
                s.sent_bytes += len(p)
        s.sent_frames[stream] += 1

    def bring_up_stream(self, s: Session, stream: int) -> None:
        """Get `stream` onto the wire fast: replay its cached GOP (IDR + following P frames, all
        sent back-to-back so the decoder catches up), else restart the encoder for a fresh IDR."""
        with self.vlock:
            cached = list(self.gop.get(stream, [])) if self.a.switch_mode == "replay" else []
            with s.lock:
                ok = bool(cached) and self._sink(s) is not None and stream in s.active
                if ok:
                    s.need_idr.discard(stream)
            if ok:
                for au, key, params in cached:
                    self._send_au(s, stream, au, key, params)
                self._mark_switch(s, stream)
                return
        e = self.encoders.get(stream)
        if e:
            e.restart(min_interval=0.0)

    # ---- control
    def send(self, conn: socket.socket, msg: dict, lock: Optional[threading.Lock] = None) -> None:
        data = P.encode_control(msg)
        try:
            if lock:
                with lock:
                    conn.sendall(data)
            else:
                conn.sendall(data)
        except OSError:
            pass

    def ensure_encoders(self, s: Session) -> None:
        for d in self.displays:
            if d.stream in self.encoders:
                continue
            w, h = s.sizes[d.stream]
            e = Encoder(d, w, h, self.a.fps, self.a.bitrate_mbps, self.a.keyint, self.text, self.on_au)
            self.encoders[d.stream] = e
            e.start()

    def stop_encoders(self) -> None:
        for e in self.encoders.values():
            e.stop()
        self.encoders.clear()
        with self.vlock:
            self.gop = {0: [], 1: []}

    def apply_select(self, s: Session, mode: str, stream: int) -> None:
        with s.lock:
            target = stream if stream in (0, 1) else 0
            new_active = {0, 1} if mode == "both" else {target}
            added = new_active - s.active
            s.active, s.mode, s.primary = new_active, mode, target
            for st in added:
                s.need_idr.add(st)
                s.switch_marks[st] = time.monotonic()
        for st in added:
            self.bring_up_stream(s, st)
        emit("selected", mode=mode, stream=target)

    def handle_control(self, conn: socket.socket, peer: Tuple[str, int]) -> None:
        deframer = P.StreamDeframer(4)
        mine: Optional[Session] = None
        wl = threading.Lock()
        try:
            conn.settimeout(None)
            while not self.stop_evt.is_set():
                chunk = conn.recv(65536)
                if not chunk:
                    break
                for body in deframer.push(chunk):
                    try:
                        m = P.parse_control(body)
                    except P.ProtocolError as e:
                        emit("bad-control-message", error=str(e))
                        continue
                    t = m["type"]
                    if t == "hello":
                        h = m["hello"]
                        r = self.gate.check(h["pairCode"], time.monotonic())
                        if r == "rejected":
                            emit("pairing-rejected", name=h["name"])
                            self.send(conn, P.reject("Wrong pairing code"), wl)
                            return
                        if r == "locked":
                            self.send(conn, P.reject("Too many wrong codes, wait 30 seconds"), wl)
                            return
                        if h["proto"] != P.PROTOCOL_VERSION:
                            self.send(conn, P.reject(f"Unsupported protocol {h['proto']}"), wl)
                            return
                        sizes = {d.stream: P.fit_size(d.width, d.height, h["maxWidth"], h["maxHeight"])
                                 for d in self.displays}
                        mine = Session(conn, peer, m, sizes)
                        mine.send_lock = wl
                        with self.slock:
                            old = self.session
                            self.session = mine
                        if old:
                            self.close_session(old)
                        self.ensure_encoders(mine)
                        self.send(conn, P.welcome(mine.token, [d.info(*sizes[d.stream]) for d in self.displays],
                                                  udp_port=self.a.udp_port, tcp_port=self.a.tcp_port,
                                                  fps=self.a.fps), wl)
                        self.send(conn, P.state(mine.mode, mine.primary), wl)
                        emit("client-connected", name=h["name"], transport=h["transport"],
                             displays=len(self.displays))
                    elif mine is None or self.session is not mine:
                        continue
                    elif t == "select":
                        self.apply_select(mine, m["mode"], m.get("stream", 0))
                        self.send(conn, P.state(mine.mode, mine.primary), wl)
                    elif t == "keyframe":
                        with mine.lock:
                            mine.need_idr.add(m["stream"])
                        e = self.encoders.get(m["stream"])
                        if e:
                            e.restart()
                    elif t == "ping":
                        self.send(conn, P.pong(m["t"], now_us()), wl)
        except OSError:
            pass
        finally:
            if mine is not None:
                self.close_session(mine)
            try:
                conn.close()
            except OSError:
                pass

    def close_session(self, s: Session) -> None:
        with self.slock:
            if self.session is s:
                self.session = None
                last = True
            else:
                last = False
        if s.tcp_sock:
            try:
                s.tcp_sock.close()
            except OSError:
                pass
        if last:
            self.stop_encoders()
            emit("client-disconnected", name=s.hello["hello"]["name"], frames=s.sent_frames,
                 bytes=s.sent_bytes, udpDropped=s.dropped_udp)

    # ---- listeners
    def accept_loop(self, srv: socket.socket, handler) -> None:
        while not self.stop_evt.is_set():
            try:
                c, addr = srv.accept()
            except OSError:
                return
            if not P.is_lan_address(addr[0]):
                c.close()
                continue
            c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            threading.Thread(target=handler, args=(c, addr), daemon=True).start()

    def tcp_video(self, c: socket.socket, addr) -> None:
        try:
            buf = b""
            while len(buf) < P.CLIENT_HELLO_SIZE:
                chunk = c.recv(P.CLIENT_HELLO_SIZE - len(buf))
                if not chunk:
                    c.close()
                    return
                buf += chunk
            token = P.decode_client_hello(buf)
            s = self.session
            if token is None or s is None or token != s.token:
                c.close()
                return
            with s.lock:
                s.tcp_sock = c
                s.need_idr.update(s.active)
            for st in list(s.active):
                self.bring_up_stream(s, st)
            emit("video-attached", transport="tcp")
            while c.recv(4096):
                pass
        except OSError:
            pass

    def udp_loop(self) -> None:
        while not self.stop_evt.is_set():
            r, _, _ = selectmod.select([self.udp], [], [], 0.2)
            if not r:
                continue
            try:
                data, addr = self.udp.recvfrom(2048)
            except OSError:
                return
            token = P.decode_client_hello(data)
            s = self.session
            if token is None or s is None or token != s.token or not P.is_lan_address(addr[0]):
                continue
            first = s.udp_addr != addr
            with s.lock:
                s.udp_addr = addr
                if first:
                    s.need_idr.update(s.active)
            if first:
                emit("video-attached", transport="udp", peer=f"{addr[0]}:{addr[1]}")
                for st in list(s.active):
                    self.bring_up_stream(s, st)

    def stats_loop(self) -> None:
        while not self.stop_evt.wait(self.a.status_interval):
            s = self.session
            if s:
                emit("stats", mode=s.mode, stream=s.primary, frames=s.sent_frames, bytes=s.sent_bytes,
                     udpDropped=s.dropped_udp)

    def run(self) -> int:
        a = self.a
        if shutil.which("ffmpeg") is None:
            print("ffmpeg not found (apt install ffmpeg)", file=sys.stderr)
            return 2
        ctl = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcpv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        for sk, port in ((ctl, a.control_port), (tcpv, a.tcp_port)):
            sk.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sk.bind((a.bind, port))
            sk.listen(4)
        self.udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.udp.bind((a.bind, a.udp_port))
        self.udp.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 << 20)
        for target, args in ((self.accept_loop, (ctl, self.handle_control)),
                             (self.accept_loop, (tcpv, self.tcp_video)), (self.udp_loop, ()),
                             (self.stats_loop, ())):
            threading.Thread(target=target, args=args, daemon=True).start()
        emit("ready", pairCode=self.gate.code, bind=a.bind, controlPort=a.control_port,
             tcpVideoPort=a.tcp_port, udpVideoPort=a.udp_port, protocol=P.PROTOCOL_VERSION,
             fps=a.fps, loss=a.loss, drawtext=self.text, displays=[
                 {"stream": d.stream, "name": d.name, "width": d.width, "height": d.height} for d in self.displays])
        signal.signal(signal.SIGTERM, lambda *_: self.stop_evt.set())
        try:
            self.stop_evt.wait(a.duration if a.duration > 0 else None)
        except KeyboardInterrupt:
            pass
        self.stop_evt.set()
        self.stop_encoders()
        for sk in (ctl, tcpv, self.udp):
            sk.close()
        return 0


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="DexCast tablet-mirror loopback test streamer (protocol v1)")
    p.add_argument("--bind", default="127.0.0.1", help="listen address (default 127.0.0.1; use 0.0.0.0 for a LAN tablet)")
    p.add_argument("--control-port", type=int, default=P.CONTROL_PORT)
    p.add_argument("--tcp-port", type=int, default=P.TCP_VIDEO_PORT)
    p.add_argument("--udp-port", type=int, default=P.UDP_VIDEO_PORT)
    p.add_argument("--pair-code", help="six-digit pairing code (default: random, printed in the 'ready' line)")
    p.add_argument("--fps", type=int, default=30, help="test feed frame rate (default 30)")
    p.add_argument("--bitrate-mbps", type=float, default=6.0)
    p.add_argument("--keyint", type=float, default=1.0, help="seconds between IDR frames (default 1)")
    p.add_argument("--switch-mode", choices=["replay", "restart"], default="replay",
                   help="replay: on a switch send the cached GOP at once (fast, burst); restart: restart the "
                        "encoder to get a fresh IDR (slow, ~0.3 s, single-IDR like the real host)")
    p.add_argument("--fec-group", type=int, default=P.DEFAULT_FEC_GROUP, help="UDP XOR parity group size (0 = off)")
    p.add_argument("--loss", type=float, default=0.0, help="randomly drop this fraction of UDP datagrams (0-1)")
    p.add_argument("--seed", type=int, default=None, help="RNG seed for --loss")
    p.add_argument("--no-text", action="store_true", help="skip drawtext overlays (frame counter / display label)")
    p.add_argument("--status-interval", type=float, default=2.0)
    p.add_argument("--duration", type=float, default=0, help="exit after N seconds (0 = run until Ctrl-C)")
    a = p.parse_args(argv)
    if a.pair_code is not None and not (len(a.pair_code) == 6 and a.pair_code.isdigit()):
        p.error("--pair-code must be six digits")
    if not 0 <= a.loss <= 1:
        p.error("--loss must be between 0 and 1")
    return a


if __name__ == "__main__":
    sys.exit(Streamer(parse_args()).run())
