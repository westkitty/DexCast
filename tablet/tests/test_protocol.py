"""Protocol unit tests (stdlib unittest; run: python3 -m unittest discover -s tablet/tests -v).

Covers framing, packet header, FEC / packet splitting and the control messages of
tablet/PROTOCOL.md (v1). The golden vectors are the same ones the Swift and Kotlin tests use.
"""
import os
import random
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "tools"))

from dexmirror import protocol as P  # noqa: E402
from dexmirror import annexb as A  # noqa: E402

def read_protocol_md() -> str:
    with open(os.path.join(HERE, "..", "PROTOCOL.md"), encoding="utf-8") as f:
        return f.read()


GOLDEN_HEADER = "444d0105010804b00003000a0102030400002af80011223344556677000010e1"


def golden_header() -> P.PacketHeader:
    return P.PacketHeader(flags=0x05, stream=1, fec_group=8, frag_size=1200, index=3, data_count=10,
                          frame_seq=0x01020304, frame_len=11000, capture_us=0x0011223344556677,
                          encode_us=4321)


def make_frame(n: int, seed: int = 1) -> bytes:
    return random.Random(seed).randbytes(n)


def frag(frame, seq=1, keyframe=True, stream=0, **kw):
    return P.fragment_frame(frame, stream=stream, frame_seq=seq, keyframe=keyframe,
                            has_parameter_sets=keyframe, capture_us=1_000_000 + seq, encode_us=5000, **kw)


class ProtocolDoc(unittest.TestCase):
    def test_protocol_md_version_matches_implementation(self):
        md = read_protocol_md()
        m = re.search(r"protocol v(\d+)", md, re.I)
        self.assertIsNotNone(m, "PROTOCOL.md has no 'protocol vN' title")
        self.assertEqual(int(m.group(1)), P.PROTOCOL_VERSION)
        m2 = re.search(r"Protocol version: (\d+)", md)
        if m2:
            self.assertEqual(int(m2.group(1)), P.PROTOCOL_VERSION)

    def test_golden_vector_in_protocol_md(self):
        md = read_protocol_md()
        self.assertIn(GOLDEN_HEADER, md)

    def test_ports(self):
        self.assertEqual((P.CONTROL_PORT, P.TCP_VIDEO_PORT, P.UDP_VIDEO_PORT), (47100, 47101, 47102))


class HeaderTests(unittest.TestCase):
    def test_golden_encoding(self):
        self.assertEqual(golden_header().encode().hex(), GOLDEN_HEADER)

    def test_golden_decoding(self):
        h = P.PacketHeader.decode(bytes.fromhex(GOLDEN_HEADER))
        self.assertEqual(h, golden_header())
        self.assertTrue(h.keyframe)
        self.assertFalse(h.parity)
        self.assertTrue(h.has_parameter_sets)

    def test_header_is_32_bytes(self):
        self.assertEqual(len(golden_header().encode()), 32)

    def test_rejects_garbage(self):
        good = bytes.fromhex(GOLDEN_HEADER)
        with self.assertRaises(P.ProtocolError):
            P.PacketHeader.decode(good[:31])
        with self.assertRaises(P.ProtocolError):
            P.PacketHeader.decode(b"\x00\x00" + good[2:])
        with self.assertRaises(P.ProtocolError):
            P.PacketHeader.decode(good[:2] + b"\x02" + good[3:])

    def test_extreme_values_round_trip(self):
        h = P.PacketHeader(0x07, 255, 255, 65535, 65535, 65535, 0xFFFFFFFF, 0xFFFFFFFF, 2**64 - 1, 0xFFFFFFFF)
        self.assertEqual(P.PacketHeader.decode(h.encode()), h)

    def test_client_hello(self):
        d = P.encode_client_hello(0x0102030405060708)
        self.assertEqual(d.hex(), "444d43310102030405060708")
        self.assertEqual(P.decode_client_hello(d), 0x0102030405060708)
        self.assertIsNone(P.decode_client_hello(d[:11]))
        self.assertIsNone(P.decode_client_hello(b"XXXX" + d[4:]))
        self.assertEqual(P.decode_client_hello(P.encode_client_hello(2**64 - 1)), 2**64 - 1)


class FragmenterTests(unittest.TestCase):
    def test_packet_counts_and_sizes(self):
        pkts = frag(make_frame(11000), fec_group=8)
        # 10 data fragments -> groups [0..7] and [8..9] -> 2 parity packets
        self.assertEqual(len(pkts), 12)
        hs = [P.PacketHeader.decode(p) for p in pkts]
        self.assertEqual(sum(1 for h in hs if h.parity), 2)
        self.assertTrue(all(h.data_count == 10 and h.frag_size == 1200 and h.frame_len == 11000 for h in hs))
        data_sizes = [len(p) - 32 for p, h in zip(pkts, hs) if not h.parity]
        self.assertEqual(data_sizes, [1200] * 9 + [200])
        self.assertTrue(all(len(p) - 32 == 1200 for p, h in zip(pkts, hs) if h.parity))
        self.assertTrue(all(len(p) <= 1232 for p in pkts))

    def test_parity_follows_its_group(self):
        pkts = frag(make_frame(11000), fec_group=8)
        order = [(P.PacketHeader.decode(p).parity, P.PacketHeader.decode(p).index) for p in pkts]
        self.assertEqual(order[8], (True, 0))     # after fragments 0..7
        self.assertEqual(order[11], (True, 1))    # after fragments 8..9 (last, short group)

    def test_parity_is_xor_zero_padded(self):
        frame = make_frame(2500, 7)  # 3 fragments, last 100 bytes
        pkts = frag(frame, fec_group=8)
        self.assertEqual(len(pkts), 4)
        par = pkts[3][32:]
        fr = [frame[0:1200], frame[1200:2400], frame[2400:]]
        exp = bytearray(1200)
        for f in fr:
            for i, b in enumerate(f):
                exp[i] ^= b
        self.assertEqual(par, bytes(exp))

    def test_flags_and_metadata(self):
        k = P.PacketHeader.decode(frag(make_frame(10), keyframe=True)[0])
        p = P.PacketHeader.decode(frag(make_frame(10), keyframe=False)[0])
        self.assertEqual(k.flags, P.FLAG_KEYFRAME | P.FLAG_PARAMSETS)
        self.assertEqual(p.flags, 0)
        self.assertEqual((k.capture_us, k.encode_us, k.stream), (1_000_001, 5000, 0))

    def test_empty_and_tiny_frames_have_one_fragment(self):
        pkts = frag(b"", fec_group=0)
        self.assertEqual(len(pkts), 1)
        self.assertEqual(P.PacketHeader.decode(pkts[0]).data_count, 1)
        self.assertEqual(len(frag(b"x", fec_group=8)), 2)

    def test_exact_multiple_of_frag_size(self):
        pkts = frag(make_frame(2400), fec_group=0)
        self.assertEqual(len(pkts), 2)
        self.assertEqual([len(p) - 32 for p in pkts], [1200, 1200])

    def test_no_fec_has_no_parity(self):
        pkts = frag(make_frame(5000), fec_group=0)
        self.assertTrue(all(not P.PacketHeader.decode(p).parity for p in pkts))
        self.assertTrue(all(P.PacketHeader.decode(p).fec_group == 0 for p in pkts))

    def test_seq_wraps_to_32_bits(self):
        h = P.PacketHeader.decode(frag(make_frame(5), seq=0x1_0000_0003)[0])
        self.assertEqual(h.frame_seq, 3)

    def test_rejects_bad_parameters(self):
        with self.assertRaises(ValueError):
            frag(b"x", frag_size=0)
        with self.assertRaises(ValueError):
            frag(b"x", fec_group=256)


class ReassemblerTests(unittest.TestCase):
    def feed(self, r, pkts):
        out = []
        for p in pkts:
            out += r.push(p)
        return out

    def test_in_order_delivery(self):
        frame = make_frame(6000, 3)
        r = P.Reassembler(0)
        ev = self.feed(r, frag(frame))
        self.assertEqual(len(ev), 1)
        self.assertIsInstance(ev[0], P.Frame)
        self.assertEqual(ev[0].data, frame)
        self.assertTrue(ev[0].keyframe and ev[0].has_parameter_sets)
        self.assertEqual(ev[0].capture_us, 1_000_001)
        self.assertEqual(ev[0].recovered_fragments, 0)

    def test_out_of_order_delivery(self):
        frame = make_frame(9000, 4)
        pkts = frag(frame)
        random.Random(9).shuffle(pkts)
        ev = self.feed(P.Reassembler(0), pkts)
        self.assertEqual([e.data for e in ev], [frame])

    def test_duplicates_are_ignored(self):
        frame = make_frame(3000)
        pkts = frag(frame)
        ev = self.feed(P.Reassembler(0), pkts + pkts)
        self.assertEqual(len(ev), 1)

    def test_recovers_any_one_loss_per_group(self):
        frame = make_frame(11000, 5)  # 10 fragments, 2 groups, last fragment in group 1
        pkts = frag(frame, fec_group=8)
        data_idx = [i for i, p in enumerate(pkts) if not P.PacketHeader.decode(p).parity]
        for lose in data_idx:
            ev = self.feed(P.Reassembler(0), [p for i, p in enumerate(pkts) if i != lose])
            self.assertEqual(len(ev), 1, f"lost packet {lose}")
            self.assertEqual(ev[0].data, frame, f"lost packet {lose}")
            self.assertEqual(ev[0].recovered_fragments, 1)

    def test_recovers_one_loss_in_each_group_at_once(self):
        frame = make_frame(11000, 6)
        pkts = frag(frame, fec_group=8)
        lose = {2, 9}  # fragment 2 (group 0), data fragment 9 (group 1)
        keep = []
        for p in pkts:
            h = P.PacketHeader.decode(p)
            if not h.parity and h.index in lose:
                continue
            keep.append(p)
        ev = self.feed(P.Reassembler(0), keep)
        self.assertEqual(ev[0].data, frame)
        self.assertEqual(ev[0].recovered_fragments, 2)

    def test_lost_parity_alone_is_harmless(self):
        frame = make_frame(11000, 7)
        pkts = [p for p in frag(frame) if not P.PacketHeader.decode(p).parity]
        ev = self.feed(P.Reassembler(0), pkts)
        self.assertEqual(ev[0].data, frame)

    def test_two_losses_in_one_group_are_unrecoverable(self):
        frame = make_frame(11000, 8)
        pkts = [p for p in frag(frame) if P.PacketHeader.decode(p).parity
                or P.PacketHeader.decode(p).index not in (1, 2)]
        self.assertEqual(self.feed(P.Reassembler(0), pkts), [])

    def test_unrecoverable_loss_waits_for_keyframe(self):
        r = P.Reassembler(0)
        self.assertEqual(len(self.feed(r, frag(make_frame(3000), seq=1, keyframe=True))), 1)
        # frame 2 loses two fragments of one group -> never completes
        broken = [p for p in frag(make_frame(5000, 2), seq=2, keyframe=False)
                  if P.PacketHeader.decode(p).parity or P.PacketHeader.decode(p).index not in (0, 1)]
        self.assertEqual(self.feed(r, broken), [])
        # frame 3 (P) completes but must be withheld, and a keyframe requested
        ev = self.feed(r, frag(make_frame(2000, 3), seq=3, keyframe=False))
        self.assertEqual(ev, [(P.NEED_KEYFRAME, 0)])
        self.assertEqual(r.frames_lost, 1)
        # still withheld
        self.assertEqual(self.feed(r, frag(make_frame(2000, 4), seq=4, keyframe=False)), [(P.NEED_KEYFRAME, 0)])
        # an IDR resumes delivery
        ev = self.feed(r, frag(make_frame(2000, 5), seq=5, keyframe=True))
        self.assertEqual(len(ev), 1)
        self.assertTrue(ev[0].keyframe)
        ev = self.feed(r, frag(make_frame(2000, 6), seq=6, keyframe=False))
        self.assertIsInstance(ev[0], P.Frame)

    def test_whole_frame_missing_counts_as_loss(self):
        r = P.Reassembler(0)
        self.feed(r, frag(make_frame(1000), seq=1))
        ev = self.feed(r, frag(make_frame(1000), seq=3, keyframe=False))  # seq 2 never arrived
        self.assertEqual(ev, [(P.NEED_KEYFRAME, 0)])
        self.assertEqual(r.frames_lost, 1)

    def test_keyframe_after_loss_is_delivered_immediately(self):
        r = P.Reassembler(0)
        self.feed(r, frag(make_frame(1000), seq=1))
        ev = self.feed(r, frag(make_frame(1000), seq=5, keyframe=True))
        self.assertEqual(len(ev), 1)
        self.assertEqual(r.frames_lost, 3)

    def test_first_p_frame_before_any_keyframe_is_withheld(self):
        ev = self.feed(P.Reassembler(0), frag(make_frame(500), seq=1, keyframe=False))
        self.assertEqual(ev, [(P.NEED_KEYFRAME, 0)])

    def test_ignores_other_streams_and_stale_frames(self):
        r = P.Reassembler(0)
        self.assertEqual(self.feed(r, frag(make_frame(500), seq=1, stream=1)), [])
        self.feed(r, frag(make_frame(500), seq=5))
        self.assertEqual(self.feed(r, frag(make_frame(500), seq=4, keyframe=False)), [])
        self.assertEqual(self.feed(r, frag(make_frame(500), seq=5)), [])

    def test_sequence_wraparound(self):
        self.assertTrue(P.serial_newer(0, 0xFFFFFFFF))
        self.assertFalse(P.serial_newer(0xFFFFFFFF, 0))
        self.assertFalse(P.serial_newer(5, 5))
        r = P.Reassembler(0)
        self.feed(r, frag(make_frame(500), seq=0xFFFFFFFE))
        ev = self.feed(r, frag(make_frame(500, 2), seq=0xFFFFFFFF, keyframe=False))
        self.assertIsInstance(ev[0], P.Frame)
        ev = self.feed(r, frag(make_frame(500, 3), seq=0, keyframe=False))
        self.assertIsInstance(ev[0], P.Frame)
        self.assertEqual(r.frames_lost, 0)

    def test_no_fec_path(self):
        frame = make_frame(7000, 9)
        ev = self.feed(P.Reassembler(0), frag(frame, fec_group=0))
        self.assertEqual(ev[0].data, frame)
        lossy = frag(frame, fec_group=0)[1:]
        self.assertEqual(self.feed(P.Reassembler(0), lossy), [])

    def test_garbage_datagrams_are_ignored(self):
        r = P.Reassembler(0)
        for junk in (b"", b"\x00" * 40, os.urandom(100), b"DM"):
            self.assertEqual(r.push(junk), [])

    def test_pending_memory_is_bounded(self):
        r = P.Reassembler(0)
        for seq in range(1, 40):  # only first fragment of each multi-fragment frame
            r.push(frag(make_frame(5000), seq=seq, keyframe=False)[0])
        self.assertLessEqual(len(r.pending), P.Reassembler.MAX_PENDING)

    def test_random_loss_fuzz_never_corrupts(self):
        rng = random.Random(1234)
        r = P.Reassembler(0)
        for seq in range(1, 120):
            frame = make_frame(rng.randint(1, 30000), seq)
            kf = seq % 20 == 1
            pkts = frag(frame, seq=seq, keyframe=kf)
            keep = [p for p in pkts if rng.random() > 0.04]
            for ev in self.feed(r, keep):
                if isinstance(ev, P.Frame):
                    self.assertEqual(ev.data, frame)


class DeframerTests(unittest.TestCase):
    def test_handles_splits_and_multiples(self):
        a = P.encode_control(P.ping(1))
        b = P.encode_control(P.keyframe(0))
        d = P.StreamDeframer(4)
        stream = a + b
        out = []
        for i in range(len(stream)):  # one byte at a time
            out += d.push(stream[i:i + 1])
        self.assertEqual(len(out), 2)
        self.assertEqual(P.parse_control(out[0])["type"], "ping")
        d2 = P.StreamDeframer(4)
        self.assertEqual(len(d2.push(a + b + a[:3])), 2)
        self.assertEqual(len(d2.push(a[3:])), 1)

    def test_rejects_huge_lengths(self):
        with self.assertRaises(P.ProtocolError):
            P.StreamDeframer(4, max_message=1000).push(b"\x00\x10\x00\x00xx")

    def test_frame16_round_trip_and_limits(self):
        pkt = make_frame(1232)
        framed = P.frame16(pkt)
        self.assertEqual(framed[:2], b"\x04\xd0")
        d = P.StreamDeframer(2)
        self.assertEqual(d.push(framed[:700]), [])
        self.assertEqual(d.push(framed[700:] + P.frame16(b"abc")), [pkt, b"abc"])
        with self.assertRaises(ValueError):
            P.frame16(bytes(65536))

    def test_empty_message(self):
        self.assertEqual(P.StreamDeframer(2).push(b"\x00\x00"), [b""])

    def test_tcp_video_stream_reassembles_frames(self):
        frame = make_frame(20000, 11)
        wire = b"".join(P.frame16(p) for p in frag(frame, fec_group=0))
        d, r, got = P.StreamDeframer(2), P.Reassembler(0), []
        for i in range(0, len(wire), 1460):  # simulate TCP segments
            for pkt in d.push(wire[i:i + 1460]):
                got += r.push(pkt)
        self.assertEqual(got[0].data, frame)


class ControlTests(unittest.TestCase):
    def test_golden_json_shapes(self):
        self.assertEqual(P.encode_control(P.select("single", 1))[4:],
                         b'{"mode":"single","stream":1,"type":"select"}')
        self.assertEqual(P.encode_control(P.ping(42))[4:], b'{"t":42,"type":"ping"}')
        self.assertEqual(P.encode_control(P.keyframe(0))[4:], b'{"stream":0,"type":"keyframe"}')

    def test_length_prefix_is_big_endian_u32(self):
        m = P.encode_control(P.ping(7))
        self.assertEqual(int.from_bytes(m[:4], "big"), len(m) - 4)

    def test_round_trip_all_message_types(self):
        displays = [{"stream": 0, "name": "Built-in", "width": 2560, "height": 1600, "builtin": True},
                    {"stream": 1, "name": "LG", "width": 1920, "height": 1080, "builtin": False}]
        msgs = [P.hello("123456", "SM-X910", 2960, 1848, 120, "udp"), P.hello("000001", transport="tcp"),
                P.welcome(2**64 - 1, displays), P.reject("Wrong pairing code"), P.select("both", 0),
                P.keyframe(1), P.ping(123), P.pong(123, 456), P.state("single", 0)]
        d = P.StreamDeframer(4)
        for m in msgs:
            (body,) = d.push(P.encode_control(m))
            self.assertEqual(P.parse_control(body), m)

    def test_session_is_a_decimal_string_for_full_uint64(self):
        w = P.welcome(2**64 - 1, [])
        self.assertEqual(w["welcome"]["session"], "18446744073709551615")
        self.assertEqual(int(w["welcome"]["session"]), 2**64 - 1)
        bad = dict(w)
        bad["welcome"] = dict(w["welcome"], session=2**40)  # a JSON number is not allowed
        with self.assertRaises(P.ProtocolError):
            P.parse_control(P.encode_control(bad)[4:])
        bad["welcome"]["session"] = "-1"
        with self.assertRaises(P.ProtocolError):
            P.parse_control(P.encode_control(bad)[4:])

    def test_hello_matches_documented_example(self):
        doc = ('{"type":"hello","hello":{"proto":1,"pairCode":"123456","name":"SM-X910",'
               '"maxWidth":2960,"maxHeight":1848,"maxFps":120,"transport":"udp"}}')
        self.assertEqual(P.parse_control(doc.encode()), P.hello("123456", "SM-X910", 2960, 1848, 120, "udp"))

    def test_select_defaults_and_validation(self):
        self.assertEqual(P.parse_control(b'{"type":"select","mode":"single"}')["mode"], "single")
        for bad in (b'{"type":"select","mode":"triple","stream":0}', b'{"type":"select","stream":0}',
                    b'{"type":"select","mode":"single","stream":"0"}'):
            with self.assertRaises(P.ProtocolError, msg=bad):
                P.parse_control(bad)

    def test_rejects_malformed(self):
        for bad in (b"not json", b"[]", b'{"nope":1}', b'{"type":5}', b'{"type":"bogus"}',
                    b'{"type":"ping"}', b'{"type":"ping","t":"x"}', b'{"type":"ping","t":true}',
                    b'{"type":"keyframe"}', b'{"type":"pong","t":1}', b'{"type":"hello"}',
                    b'{"type":"hello","hello":{"proto":1}}', b"\xff\xfe"):
            with self.assertRaises(P.ProtocolError, msg=bad):
                P.parse_control(bad)

    def test_hello_bad_transport(self):
        h = P.hello("1", transport="udp")
        h["hello"]["transport"] = "quic"
        with self.assertRaises(P.ProtocolError):
            P.parse_control(P.encode_control(h)[4:])

    def test_negative_clock_values_are_accepted(self):
        # tablet µs may be any int64; a ping with a negative value must still round-trip
        self.assertEqual(P.parse_control(P.encode_control(P.ping(-5))[4:])["t"], -5)

    def test_unicode_names(self):
        h = P.hello("123456", "Galaxy Tab ☃")
        self.assertEqual(P.parse_control(P.encode_control(h)[4:]), h)


class SecurityAndSizing(unittest.TestCase):
    def test_pairing_and_lockout(self):
        g = P.PairingGate("424242", 3, 30)
        self.assertEqual(g.check("000000", 0), "rejected")
        self.assertEqual(g.check("424242", 1), "accepted")
        for _ in range(3):
            g.check("1", 2)
        self.assertEqual(g.check("424242", 10), "locked")
        self.assertEqual(g.check("424242", 40), "accepted")

    def test_lan_guard(self):
        for h in ["10.0.0.115", "192.168.1.5", "172.20.1.1", "127.0.0.1", "169.254.3.3", "::1",
                  "fe80::1%en0", "fd00::5", "::ffff:192.168.0.9"]:
            self.assertTrue(P.is_lan_address(h), h)
        for h in ["8.8.8.8", "172.32.0.1", "100.64.1.1", "2001:db8::1", "example.com", "1.2.3", "300.1.1.1"]:
            self.assertFalse(P.is_lan_address(h), h)

    def test_fit_size(self):
        self.assertEqual(P.fit_size(2560, 1600, 2960, 1848), (2560, 1600))
        self.assertEqual(P.fit_size(3840, 2160, 2960, 1848), (2960, 1664))
        self.assertEqual(P.fit_size(1921, 1081, 4000, 4000), (1920, 1080))
        self.assertEqual(P.fit_size(0, 10, 10, 10), (0, 0))


class AnnexBTests(unittest.TestCase):
    def test_avcc_conversion(self):
        n1, n2 = b"\x40\x01\xaa", b"\x26\x01\xbb\xcc"
        avcc = len(n1).to_bytes(4, "big") + n1 + len(n2).to_bytes(4, "big") + n2
        out = A.avcc_to_annexb(avcc, 4, [b"\x42\x01\x01"])
        self.assertEqual(out, A.START_CODE + b"\x42\x01\x01" + A.START_CODE + n1 + A.START_CODE + n2)

    def test_two_byte_lengths_and_truncation(self):
        self.assertEqual(A.avcc_to_annexb(b"\x00\x02\x26\x01", 2), A.START_CODE + b"\x26\x01")
        with self.assertRaises(ValueError):
            A.avcc_to_annexb(b"\x00\x00\x00\x09\x26", 4)
        with self.assertRaises(ValueError):
            A.avcc_to_annexb(b"\x00\x00", 4)
        with self.assertRaises(ValueError):
            A.avcc_to_annexb(b"\x00\x00\x00\x00", 4)

    def test_split_and_au_info(self):
        vps, sps, pps = b"\x40\x01\x0c", b"\x42\x01\x01", b"\x44\x01\xc1"
        idr, trail = b"\x26\x01\xaf\x00\x01", b"\x02\x01\xd0"
        au = A.join_nals([vps, sps, pps, idr])
        self.assertEqual(A.split_nals(au), [vps, sps, pps, idr])
        self.assertEqual(A.au_info(au), (True, True))
        self.assertEqual(A.au_info(A.join_nals([trail])), (False, False))

    def test_access_unit_splitter_on_aud_boundaries(self):
        aud = b"\x46\x01\x50"
        idr = A.join_nals([b"\x40\x01\x0c", b"\x42\x01\x01", b"\x44\x01\xc1", b"\x26\x01\xaf"])
        p1, p2 = A.join_nals([b"\x02\x01\xd0\x11"]), A.join_nals([b"\x02\x01\xd0\x22"])
        stream = A.START_CODE + aud + idr + A.START_CODE + aud + p1 + A.START_CODE + aud + p2 + A.START_CODE + aud + b"\x00"
        s = A.AccessUnitSplitter()
        got = []
        for i in range(0, len(stream), 5):
            got += s.push(stream[i:i + 5])
        self.assertEqual(got, [idr, p1, p2])


if __name__ == "__main__":
    unittest.main()
