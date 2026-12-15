package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Length-prefixed framing on both TCP channels (4-byte control, 2-byte USB video). */
class FramingTest {
    private fun usbFrame(p: ByteArray) = ByteBuffer.allocate(2 + p.size).putShort(p.size.toShort()).put(p).array()

    @Test fun usbVideoDeframerReassemblesPacketsSplitAtEveryByte() {
        val frame = frameBytes(5000)
        val packets = fragment(frame, seq = 1, key = true)
        val stream = packets.map(::usbFrame).reduce { a, b -> a + b }
        val d = StreamDeframer(2, 0xFFFF)
        val out = ArrayList<ByteArray>()
        for (b in stream) out += d.push(byteArrayOf(b))
        assertEquals(packets.size, out.size)
        packets.zip(out).forEach { (a, b) -> assertArrayEquals(a, b) }
        val r = Reassembler(0)
        val delivered = out.flatMap { r.push(it) }.filterIsInstance<Reassembler.Event.Delivered>()
        assertArrayEquals(frame, delivered.single().frame.data)
    }

    @Test fun usbDeframerAcceptsMaxSizedPacket() {
        val p = ByteArray(0xFFFF) { 7 }
        assertArrayEquals(p, StreamDeframer(2, 0xFFFF).push(usbFrame(p)).single())
    }

    @Test fun zeroLengthControlMessageAndBigEndianLength() {
        val d = StreamDeframer(4)
        assertEquals(0, d.push(byteArrayOf(0, 0, 0, 0)).single().size)
        val body = "{\"type\":\"pong\",\"t\":1,\"host\":2}".toByteArray()
        val framed = ByteBuffer.allocate(4 + body.size).putInt(body.size).put(body).array()
        assertEquals(0, framed[0].toInt()); assertEquals(body.size, framed[3].toInt())
        assertEquals("pong", JSONObject(String(d.push(framed).single())).getString("type"))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsOversizedControlMessage() { StreamDeframer(4, 1024).push(byteArrayOf(0, 0, 0x10, 0)) }

    @Test fun headerWithWrongVersionOrMagicIsIgnored() {
        val good = PacketHeader(0, 0, 0, 1200, 0, 1, 1, 10, 0, 0).encode() + ByteArray(10)
        val badVersion = good.copyOf().also { it[2] = 2 }
        val badMagic = good.copyOf().also { it[0] = 0x45 }
        assertNull(PacketHeader.decode(badVersion)); assertNull(PacketHeader.decode(badMagic))
        assertEquals(10, PacketHeader.decode(good)!!.frameLen)
    }

    @Test fun parityPacketForShortGroupRepairsLastFragment() {
        // dataCount 3, K 8: one parity packet for a short group; lose the (short) last fragment.
        val frame = frameBytes(2500, seed = 3)
        val pkts = fragment(frame, seq = 9, key = true)
        assertEquals(4, pkts.size)
        val r = Reassembler(0)
        val got = listOf(pkts[0], pkts[1], pkts[3]).flatMap { r.push(it) }.filterIsInstance<Reassembler.Event.Delivered>()
        assertArrayEquals(frame, got.single().frame.data)
        assertEquals(1, r.fragmentsRecovered)
    }

    @Test fun twoLossesInOneGroupAskForKeyframeThenRecoverOnIdr() {
        val r = Reassembler(0)
        fragment(frameBytes(3000), 1, key = true).forEach { r.push(it) }
        val p = fragment(frameBytes(5000), 2, key = false)
        // Drop two data fragments of group 0: frame 2 can't complete.
        p.filterIndexed { i, _ -> i != 0 && i != 1 }.forEach { r.push(it) }
        val after = fragment(frameBytes(1000), 3, key = false).flatMap { r.push(it) }
        assertTrue(after.single() is Reassembler.Event.NeedKeyframe)
        val idr = fragment(frameBytes(4000), 4, key = true).flatMap { r.push(it) }
        assertTrue(idr.single() is Reassembler.Event.Delivered)
    }

    @Test fun stateMessageParsing() {
        assertEquals(true to 1, Control.parseState(JSONObject("""{"type":"state","mode":"both","stream":1}""")))
        assertEquals(false to 0, Control.parseState(JSONObject("""{"type":"state","mode":"single"}""")))
    }

    @Test fun keyframeAndPingShapes() {
        assertEquals("""{"type":"keyframe","stream":1}""", JSONObject(String(StreamDeframer(4).push(Control.frame(Control.keyframe(1))).single())).let {
            """{"type":"${it.getString("type")}","stream":${it.getInt("stream")}}"""
        })
        assertEquals(1_700_000_000_123_456L, Control.ping(1_700_000_000_123_456L).getLong("t"))
    }
}

class ReconnectPolicyTest {
    @Test fun backoffAfterSessionIsUnbounded() {
        val p = ReconnectPolicy()
        p.onConnected()
        val delays = (1..8).map { p.nextDelayMs(ReconnectPolicy.Cause.NETWORK) }
        assertEquals(listOf(500L, 1000L, 2000L, 4000L, 5000L, 5000L, 5000L, 5000L), delays)
        p.onConnected()
        assertEquals(500L, p.nextDelayMs(ReconnectPolicy.Cause.NETWORK))
    }

    @Test fun firstConnectGivesUpAfterThreeTries() {
        val p = ReconnectPolicy()
        assertEquals(500L, p.nextDelayMs(ReconnectPolicy.Cause.NETWORK))
        assertEquals(1000L, p.nextDelayMs(ReconnectPolicy.Cause.NETWORK))
        assertNull(p.nextDelayMs(ReconnectPolicy.Cause.NETWORK))
    }

    @Test fun rejectAndUserNeverRetry() {
        val p = ReconnectPolicy(); p.onConnected()
        assertNull(p.nextDelayMs(ReconnectPolicy.Cause.REJECTED))
        assertNull(p.nextDelayMs(ReconnectPolicy.Cause.USER))
    }
}

class SwipeAndAddressTest {
    @Test fun swipes() {
        assertEquals(SwipeClassifier.Result.NEXT, SwipeClassifier.classify(-300f, 20f, 200f))
        assertEquals(SwipeClassifier.Result.PREVIOUS, SwipeClassifier.classify(300f, -40f, 200f))
        assertEquals(SwipeClassifier.Result.NONE, SwipeClassifier.classify(150f, 0f, 200f))   // too short
        assertEquals(SwipeClassifier.Result.NONE, SwipeClassifier.classify(250f, 220f, 200f)) // diagonal / scroll
    }

    @Test fun addresses() {
        assertEquals("10.0.0.42" to 47100, HostAddress.parse(" 10.0.0.42 "))
        assertEquals("10.0.0.42" to 5000, HostAddress.parse("10.0.0.42:5000"))
        assertEquals("mac.local" to 47100, HostAddress.parse("mac.local"))
        assertEquals("fe80::1" to 47100, HostAddress.parse("fe80::1"))
        assertEquals("fe80::1" to 47101, HostAddress.parse("[fe80::1]:47101"))
        assertNull(HostAddress.parse(""))
        assertNull(HostAddress.parse("10.0.0.42:notaport"))
        assertNull(HostAddress.parse("10.0.0.42:70000"))
    }

    @Test fun pairCodes() {
        assertTrue(HostAddress.validPairCode("012345"))
        assertFalse(HostAddress.validPairCode("12345"))
        assertFalse(HostAddress.validPairCode("12a456"))
    }
}
