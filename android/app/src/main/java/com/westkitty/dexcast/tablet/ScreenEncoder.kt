package com.westkitty.dexcast.tablet

import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Bundle
import android.util.Log
import android.view.Surface

/**
 * MediaProjection -> VirtualDisplay -> MediaCodec (surface input) low-latency encoder.
 * Emits Annex B access units; every keyframe carries its parameter sets in-band.
 */
class ScreenEncoder(
    private var screenWidth: Int,
    private var screenHeight: Int,
    private val dpi: Int,
    val fps: Int = 60,
    private val sink: (data: ByteArray, keyframe: Boolean, parameterSets: Boolean, captureUs: Long, encodeUs: Long) -> Unit,
) {
    var codecName = "hevc"; private set
    var width = 0; private set
    var height = 0; private set

    private var codec: MediaCodec? = null
    private var surface: Surface? = null
    private var display: VirtualDisplay? = null
    private var thread: Thread? = null
    @Volatile private var running = false
    @Volatile private var lastSyncRequest = 0L
    @Volatile private var lastOutputNs = 0L
    private var csd: ByteArray? = null
    /** v4 quality preset: output scale and bitrate. Change it with reconfigure(). */
    @Volatile var preset: QualityPreset = QualityPreset.BALANCED; private set
    /** v8 camera: encode exactly this size (the camera writes the surface at its own size; no scaling). */
    var exactSize = false
    var requiredCodec: String? = null

    /** Picks HEVC, falling back to H.264, and a size the encoder supports. Call before start(). */
    fun prepare() {
        val hevcRate = preset.tabletBitrate
        val avcRate = (preset.tabletBitrate * 3L / 2).toInt()
        val attempts = listOf(
            Triple(MediaFormat.MIMETYPE_VIDEO_HEVC, true, hevcRate),
            Triple(MediaFormat.MIMETYPE_VIDEO_HEVC, false, hevcRate),
            Triple(MediaFormat.MIMETYPE_VIDEO_AVC, true, avcRate),
            Triple(MediaFormat.MIMETYPE_VIDEO_AVC, false, avcRate),
        )
        var lastError: Exception? = null
        for ((mime, extras, bitrate) in attempts) {
            if (requiredCodec != null && mime != requiredCodec) continue
            var c: MediaCodec? = null
            try {
                c = MediaCodec.createEncoderByType(mime)
                val caps = c.codecInfo.getCapabilitiesForType(mime)
                val video = caps.videoCapabilities
                val tw = (screenWidth * preset.scale).toInt(); val th = (screenHeight * preset.scale).toInt()
                var (w, h) = if (exactSize) screenWidth to screenHeight else fitEven(screenWidth, screenHeight, tw, th)
                var tries = 0
                while (!exactSize && !video.isSizeSupported(w, h) && tries++ < 6) {
                    val scaled = fitEven(w, h, (w * 0.8).toInt(), (h * 0.8).toInt())
                    w = scaled.first; h = scaled.second
                }
                if (requiredCodec != null && !video.areSizeAndRateSupported(w, h, fps.toDouble()))
                    error("The encoder does not support this size and frame rate")
                val f = MediaFormat.createVideoFormat(mime, w, h).apply {
                    setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                    setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                    setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                    setFloat(MediaFormat.KEY_I_FRAME_INTERVAL, 2f)
                    // Repeat when the screen goes still so a lost frame heals quickly. Android stops after
                    // 10 repeats (about a second); refreshIfStill() covers a screen that stays still.
                    setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000L)
                    if (caps.encoderCapabilities.isBitrateModeSupported(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)) {
                        setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR)
                    }
                    if (extras) {
                        setInteger(MediaFormat.KEY_LATENCY, 1)
                        setInteger(MediaFormat.KEY_PRIORITY, 0)
                        setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                        setInteger(MediaFormat.KEY_PREPEND_HEADER_TO_SYNC_FRAMES, 1)
                        setInteger("vendor.qti-ext-enc-low-latency.enable", 1)
                    }
                }
                c.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                codec = c
                codecName = if (mime == MediaFormat.MIMETYPE_VIDEO_HEVC) "hevc" else "h264"
                width = w; height = h
                Log.i(TAG, "encoder ${c.name} $codecName ${w}x$h extras=$extras")
                return
            } catch (e: Exception) {
                lastError = e
                try { c?.release() } catch (_: Exception) {}
            }
        }
        throw IllegalStateException("no usable video encoder", lastError)
    }

    fun start(projection: MediaProjection) {
        val c = codec ?: error("prepare() first")
        surface = c.createInputSurface()
        c.start()
        running = true
        display = projection.createVirtualDisplay("DexCastShare", width, height, dpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, surface, null, null)
        thread = Thread({ drain(c) }, "share-encoder").apply { priority = Thread.MAX_PRIORITY; start() }
    }

    /** v8 camera: start encoding and hand back the input surface the camera draws into. */
    fun startForSurface(): Surface {
        val c = codec ?: error("prepare() first")
        val s = c.createInputSurface()
        surface = s
        c.start()
        running = true
        thread = Thread({ drain(c) }, "share-encoder").apply { priority = Thread.MAX_PRIORITY; start() }
        return s
    }

    /**
     * v4: rebuilds the encoder for a new screen size (rotation) and/or quality preset while keeping the
     * same VirtualDisplay (Android 14 allows only one per capture grant, so we resize it instead).
     * Blocking; call off the main thread.
     */
    @Synchronized fun reconfigure(newScreenWidth: Int, newScreenHeight: Int, newPreset: QualityPreset = preset) {
        if (newScreenWidth == screenWidth && newScreenHeight == screenHeight && newPreset == preset && codec != null) return
        val d = display ?: run { screenWidth = newScreenWidth; screenHeight = newScreenHeight; preset = newPreset; return }
        running = false
        try { thread?.join(500) } catch (_: Exception) {}
        try { d.surface = null } catch (_: Exception) {}
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        try { surface?.release() } catch (_: Exception) {}
        codec = null; surface = null; csd = null
        screenWidth = newScreenWidth; screenHeight = newScreenHeight; preset = newPreset
        prepare()
        val c = codec ?: error("no encoder")
        surface = c.createInputSurface()
        c.start()
        running = true
        d.resize(width, height, dpi)
        d.surface = surface
        thread = Thread({ drain(c) }, "share-encoder").apply { priority = Thread.MAX_PRIORITY; start() }
        Log.i(TAG, "reconfigured ${width}x$height preset=${preset.wire}")
    }

    /** v5 auto-tune: change the bitrate live (no encoder rebuild). */
    fun setBitrate(bps: Int) {
        try { codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, bps) }) } catch (_: Exception) {}
    }

    fun requestKeyframe() {
        val now = System.nanoTime()
        if (now - lastSyncRequest < 100_000_000L) return
        lastSyncRequest = now
        try { codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) } catch (_: Exception) {}
    }

    /**
     * A still screen gives the encoder nothing to encode, so a keyframe request alone produces no picture.
     * Re-attaching the surface makes Android draw the screen once more. Blocking; call off the main thread.
     */
    @Synchronized fun refreshIfStill() {
        val d = display ?: return
        val s = surface ?: return
        if (!running || System.nanoTime() - lastOutputNs < STILL_NS) return
        try {
            d.surface = null
            d.surface = s
        } catch (e: Exception) { Log.w(TAG, "still-screen refresh failed", e) }
    }

    private fun drain(c: MediaCodec) {
        val info = MediaCodec.BufferInfo()
        val hevc = codecName == "hevc"
        while (running) {
            val idx = try { c.dequeueOutputBuffer(info, 10_000) } catch (_: Exception) { break }
            if (idx < 0) continue
            val buf = c.getOutputBuffer(idx)
            if (buf != null && info.size > 0) {
                lastOutputNs = System.nanoTime()
                buf.position(info.offset); buf.limit(info.offset + info.size)
                val data = ByteArray(info.size).also { buf.get(it) }
                if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) {
                    csd = data
                } else {
                    val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                    var out = data
                    var ps = false
                    if (key) {
                        if (startsWithParameterSets(data, hevc)) ps = true
                        else csd?.let { out = it + data; ps = true }
                    }
                    val nowUs = System.nanoTime() / 1000
                    sink(out, key, ps, info.presentationTimeUs, (nowUs - info.presentationTimeUs).coerceIn(0, 10_000_000))
                }
            }
            try { c.releaseOutputBuffer(idx, false) } catch (_: Exception) { break }
        }
    }

    fun stop() {
        running = false
        try { thread?.join(500) } catch (_: Exception) {}
        try { display?.release() } catch (_: Exception) {}
        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        try { surface?.release() } catch (_: Exception) {}
        codec = null; display = null; surface = null
    }

    companion object {
        private const val TAG = "DexShareEncoder"
        private const val STILL_NS = 300_000_000L
    }
}
