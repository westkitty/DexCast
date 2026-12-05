package com.westkitty.dexcast.tablet

import android.content.ContentValues
import android.content.Context
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.MediaMuxer
import android.net.Uri
import android.os.Build
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.util.Log
import java.nio.ByteBuffer
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * v5 recording without re-encoding the picture: the already-encoded H.264/HEVC frames go
 * straight into an MP4 (MediaMuxer) in Movies/DexCast. Sound (PCM) is AAC-encoded on the side.
 * Thread-safe: frames arrive on the network thread, audio on the UDP thread.
 */
class ClipRecorder(
    private val context: Context,
    private val codec: String,
    private val width: Int,
    private val height: Int,
    private val withAudio: Boolean,
    source: String,
) {
    val name: String = "DexCast $source " + SimpleDateFormat("yyyy-MM-dd HH.mm.ss", Locale.US).format(Date()) + ".mp4"
    private val hevc = codec == "hevc"
    private var uri: Uri? = null
    private var pfd: ParcelFileDescriptor? = null
    private var muxer: MediaMuxer? = null
    private var videoTrack = -1
    private var audioTrack = -1
    private var started = false
    private var finished = false
    private var firstUs = -1L
    private var lastVideoUs = -1L
    private var aac: MediaCodec? = null
    private var audioSamples = 0L
    private var audioRate = 48000
    private var audioChannels = 2
    private val info = MediaCodec.BufferInfo()

    /** Opens the file. Returns false (and logs) when storage isn't available. */
    @Synchronized fun open(): Boolean = try {
        if (Build.VERSION.SDK_INT < 29) error("recording needs Android 10+")
        val values = ContentValues().apply {
            put(MediaStore.Video.Media.DISPLAY_NAME, name)
            put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
            put(MediaStore.Video.Media.RELATIVE_PATH, "Movies/DexCast")
            put(MediaStore.Video.Media.IS_PENDING, 1)
        }
        val u = context.contentResolver.insert(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values)
            ?: throw IllegalStateException("MediaStore refused the file")
        uri = u
        val fd = context.contentResolver.openFileDescriptor(u, "rw") ?: throw IllegalStateException("no file descriptor")
        pfd = fd
        muxer = MediaMuxer(fd.fileDescriptor, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
        true
    } catch (e: Exception) {
        Log.w("DexCast", "recording open failed", e); abandon(); false
    }

    /** An encoded frame (Annex B). Recording starts at the first keyframe carrying parameter sets. */
    @Synchronized fun video(data: ByteArray, keyframe: Boolean, captureUs: Long) {
        val m = muxer ?: return
        if (finished) return
        try {
            if (!started) {
                if (!keyframe) return
                val csd = MuxConfig.codecConfig(data, hevc) ?: return
                val mime = if (hevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
                val f = MediaFormat.createVideoFormat(mime, width, height)
                csd.forEachIndexed { i, b -> f.setByteBuffer("csd-$i", ByteBuffer.wrap(b)) }
                videoTrack = m.addTrack(f)
                if (withAudio) {
                    val af = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, audioRate, audioChannels)
                    af.setByteBuffer("csd-0", ByteBuffer.wrap(MuxConfig.aacConfig(audioRate, audioChannels)))
                    audioTrack = m.addTrack(af)
                    startAac()
                }
                m.start()
                started = true
                firstUs = captureUs
            }
            var pts = captureUs - firstUs
            if (pts <= lastVideoUs) pts = lastVideoUs + 1
            lastVideoUs = pts
            val bi = MediaCodec.BufferInfo().apply {
                set(0, data.size, pts, if (keyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0)
            }
            m.writeSampleData(videoTrack, ByteBuffer.wrap(data), bi)
        } catch (e: Exception) { Log.w("DexCast", "recording video failed", e) }
    }

    /** Interleaved PCM16. Timestamps count samples so the track stays gap-free. */
    @Synchronized fun audio(pcm: ByteArray, channels: Int, sampleRate: Int) {
        if (!withAudio || finished) return
        if (!started) { audioChannels = channels; audioRate = sampleRate; return }
        val c = aac ?: return
        try {
            var off = 0
            while (off < pcm.size) {
                val idx = c.dequeueInputBuffer(2_000)
                if (idx < 0) break
                val buf = c.getInputBuffer(idx) ?: break
                buf.clear()
                val n = minOf(buf.remaining(), pcm.size - off)
                buf.put(pcm, off, n)
                val pts = audioSamples * 1_000_000L / audioRate
                c.queueInputBuffer(idx, 0, n, pts, 0)
                audioSamples += n / (2 * audioChannels)
                off += n
            }
            drainAac(false)
        } catch (e: Exception) { Log.w("DexCast", "recording audio failed", e) }
    }

    private fun startAac() {
        val f = MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_AAC, audioRate, audioChannels).apply {
            setInteger(MediaFormat.KEY_AAC_PROFILE, MediaCodecInfo.CodecProfileLevel.AACObjectLC)
            setInteger(MediaFormat.KEY_BIT_RATE, 160_000)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 64 * 1024)
        }
        aac = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_AAC).apply {
            configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE); start()
        }
    }

    private fun drainAac(eos: Boolean) {
        val c = aac ?: return
        val m = muxer ?: return
        while (true) {
            val idx = c.dequeueOutputBuffer(info, if (eos) 10_000 else 0)
            if (idx < 0) { if (idx == MediaCodec.INFO_TRY_AGAIN_LATER && !eos) return; if (idx == MediaCodec.INFO_TRY_AGAIN_LATER) return; continue }
            val out = c.getOutputBuffer(idx)
            if (out != null && info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                out.position(info.offset); out.limit(info.offset + info.size)
                m.writeSampleData(audioTrack, out, info)
            }
            c.releaseOutputBuffer(idx, false)
            if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
        }
    }

    /** Closes the file and makes it visible in Gallery. Returns the name, or null if nothing was recorded. */
    @Synchronized fun finish(): String? {
        if (finished) return null
        finished = true
        return try {
            aac?.let { c ->
                val idx = c.dequeueInputBuffer(10_000)
                if (idx >= 0) c.queueInputBuffer(idx, 0, 0, audioSamples * 1_000_000L / audioRate, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                drainAac(true)
                c.stop(); c.release()
            }
            aac = null
            if (!started) { abandon(); return null }
            muxer?.stop(); muxer?.release(); muxer = null
            pfd?.close(); pfd = null
            uri?.let { context.contentResolver.update(it, ContentValues().apply { put(MediaStore.Video.Media.IS_PENDING, 0) }, null, null) }
            name
        } catch (e: Exception) {
            Log.w("DexCast", "recording finish failed", e); abandon(); null
        }
    }

    private fun abandon() {
        try { aac?.release() } catch (_: Exception) {}
        aac = null
        try { muxer?.release() } catch (_: Exception) {}
        muxer = null
        try { pfd?.close() } catch (_: Exception) {}
        pfd = null
        uri?.let { try { context.contentResolver.delete(it, null, null) } catch (_: Exception) {} }
        uri = null
    }
}
