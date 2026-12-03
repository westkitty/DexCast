package com.westkitty.dexcast.tablet

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class V4Test {
    @Test fun liveStrokeChainsSegmentsAndLifts() {
        val s = LiveStroke()
        val first = s.down(10f, 10f)
        assertTrue(first.first); assertTrue(first.willContinue)
        // In flight: moves are merged, nothing dispatched yet.
        assertNull(s.move(20f, 10f)); assertNull(s.move(30f, 10f))
        val seg = s.completed()!!
        assertFalse(seg.first); assertTrue(seg.willContinue)
        assertEquals(listOf(10f to 10f, 20f to 10f, 30f to 10f), seg.points)
        assertNull(s.up(30f, 10f))            // previous segment still in flight
        val lift = s.completed()!!
        assertFalse(lift.willContinue)
        assertNull(s.completed())
        assertFalse(s.active)
    }

    @Test fun liveStrokeDownsamplesBursts() {
        val s = LiveStroke(maxPoints = 4)
        s.down(0f, 0f)
        for (i in 1..50) s.move(i * 2f, 0f)
        val seg = s.completed()!!
        assertEquals(5, seg.points.size)     // start + 4 samples
        assertEquals(100f to 0f, seg.points.last())
    }

    @Test fun fileReceiverChecksSha() {
        val data = "hello dexcast".toByteArray()
        val r = FileReceiver("abc-1", "../../evil/notes.txt", data.size.toLong(), FileTransfer.sha256Hex(data))
        assertEquals("notes.txt", r.name)
        r.chunk(0, data.copyOfRange(0, 5)); r.chunk(5, data.copyOfRange(5, data.size))
        r.finish()
        val bad = FileReceiver("abc-2", "x", data.size.toLong(), "0".repeat(64))
        bad.chunk(0, data)
        try { bad.finish(); fail("checksum mismatch not detected") } catch (e: FileReceiver.Failure) { assertEquals("checksum mismatch", e.reason) }
        val ooo = FileReceiver("abc-3", "x", 10, FileTransfer.sha256Hex(ByteArray(10)))
        try { ooo.chunk(4, ByteArray(2)); fail() } catch (e: FileReceiver.Failure) { assertEquals("out of order", e.reason) }
    }

    @Test fun uniqueNames() {
        val taken = setOf("a.txt", "a (2).txt")
        assertEquals("a (3).txt", FileTransfer.uniqueName("a.txt") { it in taken })
        assertEquals(".hidden".let { FileTransfer.sanitizeName(it) }, "hidden")
    }

    @Test fun audioPacketRoundTrip() {
        val pcm = AudioPacket.pcm16FromShorts(shortArrayOf(1, -1, 32767, -32768))
        val p = AudioPacket(seq = 7, captureUs = 123456789L, payload = pcm)
        val e = p.encode()
        assertTrue(AudioPacket.isAudio(e))
        assertEquals(p, AudioPacket.decode(e))
        assertNull(AudioPacket.decode(e.copyOf(10)))
    }

    @Test fun jitterDropsOldAndOverfull() {
        val j = AudioJitterPolicy()
        assertEquals(AudioJitterPolicy.Action.PLAY, j.decide(1, 0.0))
        assertEquals(AudioJitterPolicy.Action.DROP, j.decide(1, 0.0))
        assertEquals(AudioJitterPolicy.Action.DROP, j.decide(2, 500.0))
    }

    @Test fun qualityAndStatus() {
        assertEquals(QualityPreset.SHARP, QualityPreset.fromSlider(0.0))
        assertEquals(QualityPreset.FAST, QualityPreset.fromSlider(1.0))
        assertEquals(QualityPreset.BALANCED, QualityPreset.parse("balanced"))
        assertEquals(StatusLight.GREEN, StatusLight.grade(60.0, 10.0, 0.0))
        assertEquals(StatusLight.YELLOW, StatusLight.grade(30.0, 10.0, 0.0))
        assertEquals(StatusLight.RED, StatusLight.grade(60.0, 300.0, 0.0))
        assertEquals(StatusLight.OFF, StatusLight.grade(60.0, 10.0, 0.0, connected = false))
        val st = Control13.parseStats(Control13.stats(59.0, null, 1.5))
        assertEquals(59.0, st.fps, 0.0); assertNull(st.latencyMs); assertEquals(1.5, st.lossPct, 0.0)
    }

    @Test fun cursorKeys() {
        assertEquals(2 to 2, TextEdit.moveCursor(5, 3, 3, "left"))
        assertEquals(1 to 1, TextEdit.moveCursor(5, 1, 4, "left"))
        assertEquals(3 to 4, TextEdit.moveCursor(5, 3, 3, "shiftRight"))
        assertEquals("ac", TextEdit.forwardDelete("abc", 1, 1).text)
        assertNotNull(ShareControl.KEYS.contains("paste").takeIf { it })
    }
}
