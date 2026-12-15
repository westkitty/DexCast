package com.westkitty.dexcast.tablet

/**
 * Rolling latency numbers for the overlay. All times in microseconds.
 * - encode: host capture timestamp -> encoder output (reported by the host per frame)
 * - network: encoder output -> last packet of the frame arrived here (needs clock sync)
 * - decode: frame handed to MediaCodec -> decoded picture released to the display
 * Not included: the panel's scan-out (up to ~8 ms at 120 Hz) and macOS compositing before capture.
 */
class LatencyStats {
    private class Window { var sum = 0L; var n = 0; fun add(v: Long) { sum += v; n++ }; fun avgMs() = if (n == 0) Double.NaN else sum / n / 1000.0 }

    private var enc = Window(); private var net = Window(); private var dec = Window()
    private var frames = 0
    private var windowStartUs = System.nanoTime() / 1000
    var lastSwitchMs: Double = Double.NaN
    var lastText = ""
        private set
    /** v5: last window's numbers, for the auto-tune stats sent to the Mac. */
    var lastFps = 0.0; private set
    var lastFrames = 0; private set
    var lastLatencyMs: Double? = null; private set

    @Synchronized fun onFrame(encodeUs: Long, networkUs: Long?) {
        enc.add(encodeUs)
        if (networkUs != null && networkUs in 0..2_000_000) net.add(networkUs)
        frames++
    }

    @Synchronized fun onDecoded(decodeUs: Long) { if (decodeUs >= 0) dec.add(decodeUs) }

    /** Builds the overlay text and starts a new window. */
    @Synchronized fun snapshot(rttUs: Long?, lost: Int, recovered: Int, bytes: Long, mode: String): String {
        val now = System.nanoTime() / 1000
        val secs = maxOf(0.001, (now - windowStartUs) / 1e6)
        val e = enc.avgMs(); val n = net.avgMs(); val d = dec.avgMs()
        val total = listOf(e, n, d).filter { !it.isNaN() }.sum()
        lastFps = frames / secs; lastFrames = frames
        lastLatencyMs = if (n.isNaN()) null else total
        lastText = buildString {
            append(String.format("%s  %.0f fps  %.1f Mbps\n", mode, frames / secs, bytes * 8 / secs / 1e6))
            append(String.format("encode %s  net %s  decode %s ms\n", fmt(e), fmt(n), fmt(d)))
            append(String.format("total ≈ %s ms (+display)  rtt %s ms\n", fmt(total), rttUs?.let { String.format("%.1f", it / 1000.0) } ?: "–"))
            append(String.format("lost %d  fec-fixed %d  switch %s ms", lost, recovered, fmt(lastSwitchMs)))
        }
        enc = Window(); net = Window(); dec = Window(); frames = 0; windowStartUs = now
        return lastText
    }

    private fun fmt(v: Double) = if (v.isNaN()) "–" else String.format("%.1f", v)
}
