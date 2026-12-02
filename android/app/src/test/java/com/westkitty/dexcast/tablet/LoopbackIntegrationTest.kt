package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * End-to-end check of the app's real HostConnection + Reassembler against
 * tablet/tools/loopback_streamer.py (a protocol-v1 test host, not the Swift host).
 * Skipped unless DEXCAST_LOOPBACK="host:port:pairCode" is set, e.g.
 *   python3 tablet/tools/loopback_streamer.py --pair-code 123456 --control-port 48100 --tcp-port 48101 --udp-port 48102 --loss 0.03
 *   DEXCAST_LOOPBACK=127.0.0.1:48100:123456 gradle testDebugUnitTest --tests '*Loopback*'
 */
class LoopbackIntegrationTest {
    private val target = System.getenv("DEXCAST_LOOPBACK")?.split(":")

    private class Client(host: String, port: Int, code: String, usb: Boolean) : HostConnection.Listener {
        val welcome = CountDownLatch(1)
        val closed = CountDownLatch(1)
        @Volatile var w: Welcome? = null
        @Volatile var closeCause: ReconnectPolicy.Cause? = null
        @Volatile var closeReason = ""
        val states = ConcurrentLinkedQueue<Pair<Boolean, Int>>()
        val frames = ConcurrentLinkedQueue<Reassembler.Frame>()
        val asks = ConcurrentLinkedQueue<Int>()
        val r = arrayOf(Reassembler(0), Reassembler(1))
        val conn = HostConnection(host, port, code, "junit", 2960, 1848, 120, usb, this)

        override fun onWelcome(w: Welcome) { this.w = w; welcome.countDown() }
        override fun onState(both: Boolean, stream: Int) { states += both to stream }
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {
            val s = data[4].toInt() and 0xFF
            if (s > 1) return
            for (e in r[s].push(data, len)) when (e) {
                is Reassembler.Event.Delivered -> frames += e.frame
                is Reassembler.Event.NeedKeyframe -> { asks += e.stream; conn.requestKeyframe(e.stream) }
            }
        }
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) { closeReason = reason; closeCause = cause; closed.countDown() }
    }

    private fun run(usb: Boolean) {
        assumeTrue("set DEXCAST_LOOPBACK to run", target != null && target.size == 3)
        val (host, port, code) = target!!
        val c = Client(host, port.toInt(), code, usb)
        c.conn.start()
        assertTrue("welcome", c.welcome.await(10, TimeUnit.SECONDS))
        val w = c.w!!
        assertEquals("hevc", w.codec)
        assertEquals(2, w.displays.size)

        Thread.sleep(2500)
        val s0 = c.frames.filter { it.stream == 0 }
        assertTrue("stream 0 frames: ${s0.size}", s0.size > 20)
        val first = s0.first()
        assertTrue("first delivered frame is a keyframe with parameter sets", first.keyframe && first.hasParameterSets)
        val nal = AnnexB.nalStarts(first.data).map { (first.data[it].toInt() shr 1) and 0x3F }
        assertTrue("VPS/SPS/PPS + IDR in-band: $nal", nal.containsAll(listOf(32, 33, 34)) && nal.any { it in 16..21 })
        assertTrue("RTT measured", c.conn.clock.lastRttUs != null)

        // Switch to the external screen: the next delivered frames must be stream 1, starting with an IDR.
        c.frames.clear(); c.r[1].reset()
        c.conn.select(false, 1)
        Thread.sleep(1500)
        val s1 = c.frames.filter { it.stream == 1 }
        assertTrue("stream 1 frames after switch: ${s1.size}", s1.size > 10)
        assertTrue("switch starts on a keyframe", s1.first().keyframe)
        assertTrue("host confirmed state", c.states.any { !it.first && it.second == 1 })

        // Both side by side.
        c.frames.clear(); c.r.forEach { it.reset() }
        c.conn.select(true, 0)
        Thread.sleep(2000)
        println("both usb=$usb: s0=${c.frames.count { it.stream == 0 }} s1=${c.frames.count { it.stream == 1 }} asks0=${c.asks.count { it == 0 }} asks1=${c.asks.count { it == 1 }} lost=${c.r.map { it.framesLost }}")
        assertTrue("both: stream 0", c.frames.count { it.stream == 0 } > 10)
        assertTrue("both: stream 1", c.frames.count { it.stream == 1 } > 10)
        println("loopback usb=$usb: lost=${c.r.sumOf { it.framesLost }} fecFixed=${c.r.sumOf { it.fragmentsRecovered }} keyframeAsks=${c.asks.size} rtt=${c.conn.clock.lastRttUs}us")
        c.conn.close("done", ReconnectPolicy.Cause.USER)
    }

    @Test fun udpSessionSwitchAndBoth() = run(usb = false)
    @Test fun tcpSessionSwitchAndBoth() = run(usb = true)

    @Test fun wrongPairCodeIsRejectedAndNotRetried() {
        assumeTrue("set DEXCAST_LOOPBACK to run", target != null && target.size == 3)
        val (host, port, code) = target!!
        val wrong = if (code == "000000") "111111" else "000000"
        val c = Client(host, port.toInt(), wrong, false)
        c.conn.start()
        assertTrue(c.closed.await(10, TimeUnit.SECONDS))
        assertEquals(ReconnectPolicy.Cause.REJECTED, c.closeCause)
        println("reject reason: ${c.closeReason}")
    }
}
