"""End-to-end: loopback streamer + reference client (needs ffmpeg with libx265)."""
import os
import shutil
import subprocess
import sys
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.join(HERE, "..", "tools")
sys.path.insert(0, TOOLS)
from dexmirror import annexb as A, protocol as P  # noqa: E402
from loopback_client import Client  # noqa: E402

PORTS = ["--control-port", "47200", "--tcp-port", "47201", "--udp-port", "47202"]


@unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg not installed")
class LoopbackE2E(unittest.TestCase):
    def setUp(self):
        self.proc = subprocess.Popen([sys.executable, os.path.join(TOOLS, "loopback_streamer.py"), "--pair-code",
                                      "654321", "--no-text", "--duration", "60", *PORTS],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.proc.stdout.readline()  # "ready"

    def tearDown(self):
        self.proc.terminate()
        self.proc.wait(10)

    def client(self, transport):
        c = Client(control_port=47200, pair_code="654321", transport=transport)
        self.addCleanup(c.close)
        return c

    def run_session(self, transport):
        c = self.client(transport)
        c.connect()
        disp = c.welcome["welcome"]["displays"]
        self.assertEqual([(d["stream"], d["builtin"]) for d in disp], [(0, True), (1, False)])
        first = c.wait_for(lambda: c.frames_for(0), 15)
        self.assertTrue(first and first[0].keyframe and first[0].has_parameter_sets)
        self.assertEqual(A.au_info(first[0].data), (True, True))
        n = len(c.frames)
        c.select("single", 1)
        got = c.wait_for(lambda: c.frames_for(1, n), 15)
        self.assertTrue(got and got[0].keyframe, "switch must start with an IDR")
        self.assertTrue(c.wait_for(lambda: any(m["type"] == "state" and m["stream"] == 1 for m in c.messages), 15),
                        "host should ack the switch with a state message")
        n = len(c.frames)
        c.select("both", 0)
        self.assertTrue(c.wait_for(lambda: c.frames_for(0, n) and c.frames_for(1, n), 15))
        c.close()

    def test_udp_session_and_switch(self):
        self.run_session("udp")

    def test_tcp_session_and_switch(self):
        self.run_session("tcp")

    def test_wrong_pair_code_is_rejected(self):
        c = Client(control_port=47200, pair_code="000000")
        with self.assertRaises(ConnectionRefusedError):
            c.connect()
        c.close()


if __name__ == "__main__":
    unittest.main()
