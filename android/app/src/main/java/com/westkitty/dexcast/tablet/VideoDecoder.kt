package com.westkitty.dexcast.tablet

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import android.view.Surface
import java.util.concurrent.ConcurrentHashMap

/** Splits leading parameter-set NAL units (VPS/SPS/PPS) from an Annex B keyframe. */
object AnnexB {
    /** Returns the start offsets of every NAL unit (after its start code). */
    fun nalStarts(d: ByteArray): List<Int> {
        val out = ArrayList<Int>()
        var i = 0
        while (i + 3 <= d.size) {
            if (d[i].toInt() == 0 && d[i + 1].toInt() == 0) {
                if (d[i + 2].toInt() == 1) { out.add(i + 3); i += 3; continue }
                if (i + 4 <= d.size && d[i + 2].toInt() == 0 && d[i + 3].toInt() == 1) { out.add(i + 4); i += 4; continue }
            }
            i++
        }
        return out
    }

    fun isParameterSet(nalFirstByte: Int, hevc: Boolean): Boolean =
        if (hevc) ((nalFirstByte shr 1) and 0x3F) in 32..34 else (nalFirstByte and 0x1F) in 7..8

    /** (codec-config bytes, remaining picture bytes), both still in Annex B form. */
    fun splitParameterSets(d: ByteArray, hevc: Boolean): Pair<ByteArray, ByteArray> {
        val starts = nalStarts(d)
        for (s in starts) {
            if (s < d.size && !isParameterSet(d[s].toInt() and 0xFF, hevc)) {
                // Back up over the start code (3 or 4 bytes).
                var cut = s - 3
                if (cut > 0 && d[cut - 1].toInt() == 0) cut -= 1
                return d.copyOfRange(0, cut) to d.copyOfRange(cut, d.size)
            }
        }
        return d to ByteArray(0)
    }
}

/**
 * One hardware decoder rendering straight onto a SurfaceView's Surface, configured for
 * the lowest latency Android offers: KEY_LOW_LATENCY (API 30), realtime priority, and
 * Qualcomm's vendor low-latency key (the Tab S9 Ultra uses a Snapdragon 8 Gen 2).
 * Frames are released for display the moment they are decoded; nothing is queued.
 */
class VideoDecoder(
    private val surface: Surface,
    private val codec: String,
    private val maxWidth: Int,
    private val maxHeight: Int,
    private val onDecoded: (decodeUs: Long, pts: Long, width: Int, height: Int) -> Unit,
) {
    private val hevc = codec == "hevc"
    private val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
    private var mc: MediaCodec? = null
    private var configuredCsd = false
    private val inputTimes = ConcurrentHashMap<Long, Long>()
    @Volatile private var running = false
    private var outputThread: Thread? = null
    @Volatile var width = 0; private set
    @Volatile var height = 0; private set
    var errors = 0; private set
    /** Name of the hardware decoder actually used, for the overlay (e.g. c2.qti.hevc.decoder). */
    @Volatile var codecName = ""; private set

    fun start() {
        val f = MediaFormat.createVideoFormat(mime, maxWidth, maxHeight)
        if (Build.VERSION.SDK_INT >= 30) f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        f.setInteger(MediaFormat.KEY_PRIORITY, 0)               // 0 = realtime
        f.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
        f.setInteger(MediaFormat.KEY_MAX_WIDTH, maxWidth)       // adaptive playback: the screen
        f.setInteger(MediaFormat.KEY_MAX_HEIGHT, maxHeight)     // being shown can change size
        f.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
        f.setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
        val c = pickDecoderName(mime)?.let { MediaCodec.createByCodecName(it) } ?: MediaCodec.createDecoderByType(mime)
        codecName = c.name
        c.configure(f, surface, null, 0)
        c.start()
        mc = c
        configuredCsd = false
        running = true
        outputThread = Thread({ drain(c) }, "dexcast-decoder-out").apply {
            priority = Thread.MAX_PRIORITY
            start()
        }
    }

    fun release() {
        running = false
        outputThread?.join(200)
        outputThread = null
        try { mc?.stop() } catch (_: Exception) {}
        try { mc?.release() } catch (_: Exception) {}
        mc = null
    }

    /** Called from the network thread. Returns false if the decoder had to be dropped. */
    fun submit(frame: Reassembler.Frame): Boolean {
        val c = mc ?: return false
        try {
            var data = frame.data
            if (frame.keyframe && frame.hasParameterSets && !configuredCsd) {
                val (csd, rest) = AnnexB.splitParameterSets(data, hevc)
                if (!queue(c, csd, 0, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)) return true
                configuredCsd = true
                data = rest
                if (data.isEmpty()) return true
            }
            if (!configuredCsd) return true   // can't decode before the first keyframe
            val flags = if (frame.keyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
            inputTimes[frame.captureUs] = System.nanoTime()
            queue(c, data, frame.captureUs, flags)
            if (inputTimes.size > 64) inputTimes.clear()
            return true
        } catch (e: Exception) {
            Log.w(TAG, "decoder input failed", e)
            errors++
            return false
        }
    }

    private fun queue(c: MediaCodec, data: ByteArray, pts: Long, flags: Int): Boolean {
        val idx = c.dequeueInputBuffer(20_000)
        if (idx < 0) return false   // decoder is backed up: skip rather than add latency
        val buf = c.getInputBuffer(idx) ?: return false
        buf.clear()
        if (data.size > buf.capacity()) {
            c.queueInputBuffer(idx, 0, 0, pts, 0)
            return false
        }
        buf.put(data)
        c.queueInputBuffer(idx, 0, data.size, pts, flags)
        return true
    }

    private fun drain(c: MediaCodec) {
        android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY)
        val info = MediaCodec.BufferInfo()
        while (running) {
            val idx = try { c.dequeueOutputBuffer(info, 10_000) } catch (e: Exception) { break }
            when {
                idx >= 0 -> {
                    val t0 = inputTimes.remove(info.presentationTimeUs)
                    try { c.releaseOutputBuffer(idx, true) } catch (_: Exception) { break }
                    val dec = if (t0 != null) (System.nanoTime() - t0) / 1000 else -1
                    onDecoded(dec, info.presentationTimeUs, width, height)
                }
                idx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val of = c.outputFormat
                    val w = if (of.containsKey("crop-right")) of.getInteger("crop-right") - of.getInteger("crop-left") + 1
                            else of.getInteger(MediaFormat.KEY_WIDTH)
                    val h = if (of.containsKey("crop-bottom")) of.getInteger("crop-bottom") - of.getInteger("crop-top") + 1
                            else of.getInteger(MediaFormat.KEY_HEIGHT)
                    width = w; height = h
                }
            }
        }
    }

    companion object {
        private const val TAG = "DexCastDecoder"

        /**
         * Prefers a hardware decoder that advertises FEATURE_LowLatency (Qualcomm also ships
         * dedicated "...low_latency" variants), then any hardware decoder, else the platform default.
         */
        fun pickDecoderName(mime: String): String? = try {
            val all = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { info ->
                !info.isEncoder && info.supportedTypes.any { it.equals(mime, ignoreCase = true) } &&
                    (Build.VERSION.SDK_INT < 29 || (info.isHardwareAccelerated && !info.isAlias))
            }
            fun lowLatency(i: MediaCodecInfo) = try {
                Build.VERSION.SDK_INT >= 30 &&
                    i.getCapabilitiesForType(mime).isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            } catch (_: Exception) { false }
            (all.firstOrNull { it.name.contains("low_latency") }
                ?: all.firstOrNull { lowLatency(it) }
                ?: all.firstOrNull())?.name
        } catch (e: Exception) { Log.w(TAG, "codec list failed", e); null }
    }
}
