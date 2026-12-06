package com.westkitty.dexcast.tablet

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.CountDownLatch
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * Mac -> tablet regression (v7.3): the tablet app's real HostConnection against a stand-in for the Mac's
 * protocol-1.4 "Cast to Tablet" host, written byte-for-byte like the Swift host's messages (no peer extras,
 * features list the Mac sends). Guards the path the user reported as stuck on "Connecting".
 */
class MacHandshakeTest {
    private val loop = InetAddress.getLoopbackAddress()
    private val trustToken = "ab".repeat(32)

    private class Rec : HostConnection.Listener {
        val welcome = CountDownLatch(1); val closed = CountDownLatch(1)
        @Volatile var w: Welcome? = null
        @Volatile var token: String? = null
        @Volatile var features: Set<String> = emptySet()
        @Volatile var cause: ReconnectPolicy.Cause? = null
        override fun onWelcome(w: Welcome) { this.w = w; welcome.countDown() }
        override fun onState(both: Boolean, stream: Int) {}
        override fun onPacket(data: ByteArray, len: Int, arrivalUs: Long) {}
        override fun onClosed(reason: String, cause: ReconnectPolicy.Cause) { this.cause = cause; closed.countDown() }
        override fun onTrust(token: String?, mac: String?, mode: String?, features: Set<String>) { this.token = token; this.features = features }
    }

    /** One-connection fake Mac. [decide] gets the hello and returns the JSON to answer with. */
    private fun fakeMac(hellos: LinkedBlockingQueue<JSONObject>, decide: (JSONObject) -> JSONObject): ServerSocket {
        val srv = ServerSocket(0, 1, loop)
        Thread {
            try {
                srv.accept().use { s ->
                    val d = StreamDeframer(4, 64 * 1024)
                    val buf = ByteArray(8192)
                    val input = s.getInputStream()
                    while (true) {
                        val n = input.read(buf); if (n < 0) break
                        for (m in d.push(buf, n)) {
                            val o = JSONObject(String(m, Charsets.UTF_8))
                            if (o.optString("type") == "hello") {
                                hellos += o.getJSONObject("hello")
                                s.getOutputStream().apply { write(Control.frame(decide(o.getJSONObject("hello")))); flush() }
                            }
                        }
                    }
                }
            } catch (_: Exception) {}
        }.apply { isDaemon = true; start() }
        return srv
    }

    private fun macWelcome(): JSONObject = JSONObject().put("type", "welcome").put("welcome", JSONObject()
        .put("session", "18446744073709551000").put("udpPort", 47102).put("tcpVideoPort", 47101)
        .put("codec", "hevc").put("fps", 60)
        .put("displays", org.json.JSONArray().put(JSONObject().put("stream", 0).put("name", "Built-in Retina Display")
            .put("width", 2560).put("height", 1600).put("builtin", true)))
        .put("trust", trustToken).put("mac", "Andrew's MacBook").put("mode", "single")
        .put("features", org.json.JSONArray(listOf("autotune", "files", "audio"))))

    @Test fun cleanInstallTabletPairsWithTheMacUsingTheCode() {
        val hellos = LinkedBlockingQueue<JSONObject>()
        val srv = fakeMac(hellos) { macWelcome() }
        val rec = Rec()
        val c = HostConnection(loop.hostAddress!!, srv.localPort, "246802", "SM-X910", 2960, 1848, 120, false, rec,
            proto = Proto14.HELLO_PROTO, wake = false, autoQuality = true)
        try {
            c.start()
            assertTrue("Mac welcome reached the tablet", rec.welcome.await(5, TimeUnit.SECONDS))
            val h = hellos.poll(1, TimeUnit.SECONDS)!!
            assertEquals("246802", h.getString("pairCode"))
            assertEquals(Proto14.HELLO_PROTO, h.getInt("proto"))
            assertFalse("a Mac hello must not carry the phone/tablet peer flag", h.has(PeerDefaults.HELLO_PEER))
            assertFalse(h.has("deviceToken"))                    // clean install: nothing stored yet
            assertEquals(trustToken, rec.token)                  // tablet gets the long-lived token to store
            assertTrue("autotune" in rec.features)
            assertEquals(1, rec.w!!.displays.size)
            assertEquals("hevc", rec.w!!.codec)
        } finally { c.close("test", ReconnectPolicy.Cause.USER); srv.close() }
    }

    @Test fun storedTokenIsSentInsteadOfTheCode() {
        val hellos = LinkedBlockingQueue<JSONObject>()
        val srv = fakeMac(hellos) { macWelcome() }
        val rec = Rec()
        val c = HostConnection(loop.hostAddress!!, srv.localPort, "", "SM-X910", 2960, 1848, 120, false, rec,
            token = trustToken, proto = Proto14.HELLO_PROTO, wake = false)
        try {
            c.start()
            assertTrue(rec.welcome.await(5, TimeUnit.SECONDS))
            assertEquals(trustToken, hellos.poll(1, TimeUnit.SECONDS)!!.getString("deviceToken"))
        } finally { c.close("test", ReconnectPolicy.Cause.USER); srv.close() }
    }

    @Test fun wrongCodeIsAReadableRejectNotASilentStall() {
        val hellos = LinkedBlockingQueue<JSONObject>()
        val srv = fakeMac(hellos) { JSONObject().put("type", "reject").put("reason", "wrong pairing code") }
        val rec = Rec()
        val c = HostConnection(loop.hostAddress!!, srv.localPort, "000000", "SM-X910", 2960, 1848, 120, false, rec,
            proto = Proto14.HELLO_PROTO, wake = false)
        try {
            c.start()
            assertTrue(rec.closed.await(5, TimeUnit.SECONDS))
            assertEquals(ReconnectPolicy.Cause.REJECTED, rec.cause)
            assertNull(rec.w)
        } finally { c.close("test", ReconnectPolicy.Cause.USER); srv.close() }
    }

    @Test fun macBeingUnreachableEndsInAnErrorInsteadOfHanging() {
        val srv = ServerSocket(0, 1, loop); val port = srv.localPort; srv.close()   // nothing listens here now
        val rec = Rec()
        val c = HostConnection(loop.hostAddress!!, port, "246802", "SM-X910", 2960, 1848, 120, false, rec,
            proto = Proto14.HELLO_PROTO, wake = false)
        c.start()
        assertTrue("closed with a cause within 8 s", rec.closed.await(8, TimeUnit.SECONDS))
        assertTrue(rec.cause != null)
    }
}
