package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

/** Same golden vector as tablet/host/Tests (Swift): both sides must agree byte for byte. */
const val GOLDEN_HEADER_HEX = "444d0105010804b00003000a0102030400002af80011223344556677000010e1"

fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

/** Test-side fragmenter, written from the protocol spec (the host's is in Swift). */
fun fragment(frame: ByteArray, seq: Long, key: Boolean, stream: Int = 0, fragSize: Int = 1200, fec: Int = 8): List<ByteArray> {
    val dataCount = maxOf(1, (frame.size + fragSize - 1) / fragSize)
    val flags = (if (key) Wire.FLAG_KEYFRAME or Wire.FLAG_PARAMETER_SETS else 0)
    fun hdr(f: Int, i: Int) = PacketHeader(f, stream, fec, fragSize, i, dataCount, seq, frame.size, 1000, 2000).encode()
    val out = ArrayList<ByteArray>()
    var parity = ByteArray(fragSize)
    for (i in 0 until dataCount) {
        val s = i * fragSize; val e = minOf(s + fragSize, frame.size)
        val payload = frame.copyOfRange(s, e)
        out += hdr(flags, i) + payload
        if (fec > 0) {
            for (j in payload.indices) parity[j] = (parity[j].toInt() xor payload[j].toInt()).toByte()
            if (i % fec == fec - 1 || i == dataCount - 1) {
                out += hdr(flags or Wire.FLAG_PARITY, i / fec) + parity
                parity = ByteArray(fragSize)
            }
        }
    }
    return out
}

fun frameBytes(n: Int, seed: Int = 7) = ByteArray(n) { ((it * 31 + seed) and 0xFF).toByte() }

class PacketHeaderTest {
    private val golden = PacketHeader(Wire.FLAG_KEYFRAME or Wire.FLAG_PARAMETER_SETS, 1, 8, 1200, 3, 10,
        0x01020304L, 11000, 0x0011223344556677L, 4321)

    @Test fun goldenEncoding() = assertEquals(GOLDEN_HEADER_HEX, golden.encode().hex())

    @Test fun roundTrip() = assertEquals(golden, PacketHeader.decode(golden.encode() + byteArrayOf(1, 2)))

    @Test fun unsignedFieldsSurvive() {
        val h = golden.copy(frameSeq = 0xFFFFFFFFL, encodeUs = 0xFFFFFFF0L, fragSize = 65535, dataCount = 65535, index = 65535)
        assertEquals(h, PacketHeader.decode(h.encode()))
    }

    @Test fun rejectsGarbage() {
        assertNull(PacketHeader.decode(byteArrayOf(1, 2, 3)))
        assertNull(PacketHeader.decode(ByteArray(32)))
    }

    @Test fun clientHello() = assertEquals("444d4331deadbeef00000001", ClientHello.encode(0xDEADBEEF00000001uL.toLong()).hex())

    @Test fun wraparound() {
        assertTrue(seqNewer(0, 0xFFFFFFFFL))
        assertTrue(!seqNewer(0xFFFFFFFFL, 0))
    }
}

class ReassemblerTest {
    private fun delivered(ev: List<Reassembler.Event>) = ev.filterIsInstance<Reassembler.Event.Delivered>().map { it.frame }

    @Test fun inOrder() {
        val f = frameBytes(5000)
        val r = Reassembler(0)
        val out = delivered(fragment(f, 1, true).flatMap { r.push(it) })
        assertEquals(1, out.size)
        assertArrayEquals(f, out[0].data)
        assertEquals(2000L, out[0].encodeUs)
    }

    @Test fun outOfOrder() {
        val f = frameBytes(7777)
        val r = Reassembler(0)
        assertArrayEquals(f, delivered(fragment(f, 1, true).reversed().flatMap { r.push(it) })[0].data)
    }

    @Test fun repairsOneLossPerGroupIncludingShortLastFragment() {
        val f = frameBytes(20123)
        val pkts = fragment(f, 1, true, fec = 4)
        val dataIdx = pkts.indices.filter { !PacketHeader.decode(pkts[it])!!.parity }
        val lastGroup = PacketHeader.decode(pkts[dataIdx.last()])!!.index / 4
        val drop = HashSet<Int>()
        val seenGroups = HashSet<Int>()
        for (i in dataIdx) {
            val g = PacketHeader.decode(pkts[i])!!.index / 4
            if (g != lastGroup && seenGroups.add(g)) drop += i
        }
        drop += dataIdx.last()
        val r = Reassembler(0)
        val out = delivered(pkts.indices.filter { it !in drop }.flatMap { r.push(pkts[it]) })
        assertEquals(1, out.size)
        assertArrayEquals(f, out[0].data)
        assertEquals(drop.size, out[0].recoveredFragments)
    }

    @Test fun unrecoverableLossWaitsForKeyframe() {
        val r = Reassembler(0)
        assertEquals(1, delivered(fragment(frameBytes(3000), 1, true, fragSize = 1000, fec = 4).flatMap { r.push(it) }).size)
        fragment(frameBytes(3000, 2), 2, false, fragSize = 1000, fec = 4).drop(2).forEach { r.push(it) }
        val ev = fragment(frameBytes(3000, 3), 3, false, fragSize = 1000, fec = 4).flatMap { r.push(it) }
        assertEquals(listOf<Reassembler.Event>(Reassembler.Event.NeedKeyframe(0)), ev)
        assertEquals(1, r.framesLost)
        val k = frameBytes(3000, 4)
        assertArrayEquals(k, delivered(fragment(k, 4, true, fragSize = 1000, fec = 4).flatMap { r.push(it) })[0].data)
    }

    @Test fun ignoresOtherStreamAndStale() {
        val r = Reassembler(1)
        assertTrue(fragment(frameBytes(100), 1, true, stream = 0).flatMap { r.push(it) }.isEmpty())
        assertEquals(1, fragment(frameBytes(100), 5, true, stream = 1).flatMap { r.push(it) }.size)
        assertTrue(fragment(frameBytes(100), 4, true, stream = 1).flatMap { r.push(it) }.isEmpty())
    }

    @Test fun noFec() {
        val f = frameBytes(4000)
        val pkts = fragment(f, 1, true, fec = 0)
        assertEquals(4, pkts.size)
        val r = Reassembler(0)
        assertArrayEquals(f, delivered(pkts.flatMap { r.push(it) })[0].data)
    }
}

class ControlTest {
    @Test fun selectShapeMatchesHost() {
        val o = Control.select(false, 1)
        assertEquals("single", o.getString("mode")); assertEquals(1, o.getInt("stream")); assertEquals("select", o.getString("type"))
    }

    @Test fun framing() {
        val b = Control.frame(Control.ping(42))
        val len = ByteBuffer.wrap(b).int
        assertEquals(b.size - 4, len)
        val back = StreamDeframer(4).push(b)
        assertEquals(42L, JSONObject(String(back[0])).getLong("t"))
    }

    @Test fun deframerSplitsAndJoins() {
        val all = Control.frame(Control.ping(1)) + Control.frame(Control.keyframe(0))
        val d = StreamDeframer(4)
        val out = ArrayList<ByteArray>()
        var i = 0
        while (i < all.size) { val n = minOf(3, all.size - i); out += d.push(all.copyOfRange(i, i + n)); i += n }
        assertEquals(listOf("ping", "keyframe"), out.map { JSONObject(String(it)).getString("type") })
    }

    @Test fun parsesWelcomeFromHost() {
        // Exactly what the Swift host's JSONEncoder (sortedKeys) produces.
        val json = """{"type":"welcome","welcome":{"codec":"hevc","displays":[{"builtin":true,"height":1600,"name":"Built-in Retina Display","stream":0,"width":2560},{"builtin":false,"height":1664,"name":"DELL","stream":1,"width":2960}],"fps":60,"session":"18446744073709551615","tcpVideoPort":47101,"udpPort":47102}}"""
        val w = Control.parseWelcome(JSONObject(json))
        assertEquals(-1L, w.session)   // 2^64-1 as a signed Long
        assertEquals(2, w.displays.size)
        assertEquals(DisplayInfo(1, "DELL", 2960, 1664, false), w.displays[1])
        assertEquals("444d4331ffffffffffffffff", ClientHello.encode(w.session).hex())
    }

    @Test fun helloShape() {
        val h = Control.hello("123456", "SM-X910", 2960, 1848, 120, usb = true).getJSONObject("hello")
        assertEquals("tcp", h.getString("transport")); assertEquals(1, h.getInt("proto")); assertEquals(120, h.getInt("maxFps"))
    }
}

class AnnexBTest {
    @Test fun splitsHevcParameterSets() {
        val vps = byteArrayOf(0, 0, 0, 1, 0x40, 1)
        val sps = byteArrayOf(0, 0, 0, 1, 0x42, 1)
        val pps = byteArrayOf(0, 0, 0, 1, 0x44, 1)
        val idr = byteArrayOf(0, 0, 0, 1, 0x26, 1, 9, 9)
        val (csd, rest) = AnnexB.splitParameterSets(vps + sps + pps + idr, hevc = true)
        assertArrayEquals(vps + sps + pps, csd)
        assertArrayEquals(idr, rest)
    }

    @Test fun splitsH264WithThreeByteStartCode() {
        val sps = byteArrayOf(0, 0, 1, 0x67, 1)
        val pps = byteArrayOf(0, 0, 1, 0x68, 1)
        val idr = byteArrayOf(0, 0, 1, 0x65, 7)
        val (csd, rest) = AnnexB.splitParameterSets(sps + pps + idr, hevc = false)
        assertArrayEquals(sps + pps, csd)
        assertArrayEquals(idr, rest)
    }
}

class ClockSyncTest {
    @Test fun picksLowestRttSample() {
        val c = ClockSync()
        c.add(clientSendUs = 1000, hostUs = 51_000, clientRecvUs = 3000)    // rtt 2000, offset 49000
        c.add(clientSendUs = 5000, hostUs = 60_000, clientRecvUs = 15_000) // rtt 10000 (skewed)
        assertEquals(49_000L, c.offsetUs)
        assertEquals(10_000L, c.lastRttUs)
    }
}
