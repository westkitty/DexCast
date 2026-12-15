package com.westkitty.dexcast.tablet

import android.annotation.SuppressLint
import android.content.ContentValues
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.projection.MediaProjection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.util.Log
import java.io.OutputStream

/**
 * v4: captures what the tablet is playing (AudioPlaybackCapture, Android 10+) and hands 5 ms PCM16
 * stereo packets to [sink]. Needs RECORD_AUDIO and the same MediaProjection as the screen.
 * Apps that opt out of capture (many video/DRM apps, calls) stay silent; that's an Android rule.
 */
class AudioCapture(private val projection: MediaProjection, private val sink: (ByteArray, Int, Long) -> Unit) {
    @Volatile private var running = false
    private var thread: Thread? = null
    private var record: AudioRecord? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running) return true
        if (Build.VERSION.SDK_INT < 29) { Log.w(TAG, "audio capture needs Android 10+"); return false }
        return try {
            val cfg = AudioPlaybackCaptureConfiguration.Builder(projection)
                .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                .addMatchingUsage(AudioAttributes.USAGE_GAME)
                .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                .build()
            val fmt = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(RATE).setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
            val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
            val r = AudioRecord.Builder().setAudioFormat(fmt).setAudioPlaybackCaptureConfig(cfg)
                .setBufferSizeInBytes(maxOf(min, FRAME_BYTES * 8)).build()
            r.startRecording()
            record = r
            running = true
            thread = Thread({ loop(r) }, "share-audio").apply { priority = Thread.MAX_PRIORITY; start() }
            true
        } catch (e: Exception) {
            Log.w(TAG, "audio capture unavailable", e); false
        }
    }

    private fun loop(r: AudioRecord) {
        val buf = ByteArray(FRAME_BYTES)
        while (running) {
            var n = 0
            while (n < buf.size && running) { val k = r.read(buf, n, buf.size - n); if (k <= 0) break; n += k }
            if (n > 0) sink(buf, n, System.nanoTime() / 1000)
        }
    }

    fun stop() {
        running = false
        try { thread?.join(300) } catch (_: Exception) {}
        try { record?.stop() } catch (_: Exception) {}
        try { record?.release() } catch (_: Exception) {}
        record = null; thread = null
    }

    companion object {
        const val RATE = 48000
        const val CHANNELS = 2
        const val FRAME_BYTES = RATE / 1000 * AudioPacket.FRAME_MS * CHANNELS * 2   // 960 bytes = 5 ms
        private const val TAG = "DexShareAudio"
    }
}

/**
 * This device's microphone for the Mac (camera mode, opt-in). Voice-call mode, so Android applies its echo
 * cancellation and noise suppression where the device offers them. 5 ms mono PCM16 packets at 48 kHz.
 */
class MicCapture(private val sink: (ByteArray, Int, Long) -> Unit) {
    @Volatile private var running = false
    private var thread: Thread? = null
    private var record: AudioRecord? = null

    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        if (running) return true
        return try {
            val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
            if (min <= 0) return false
            val r = AudioRecord(android.media.MediaRecorder.AudioSource.VOICE_COMMUNICATION, RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, maxOf(min, FRAME_BYTES * 8))
            if (r.state != AudioRecord.STATE_INITIALIZED) { r.release(); return false }
            r.startRecording()
            record = r
            running = true
            thread = Thread({ loop(r) }, "share-mic").apply { priority = Thread.MAX_PRIORITY; start() }
            true
        } catch (e: Exception) {
            Log.w(TAG, "microphone unavailable", e); false
        }
    }

    private fun loop(r: AudioRecord) {
        val buf = ByteArray(FRAME_BYTES)
        while (running) {
            var n = 0
            while (n < buf.size && running) { val k = r.read(buf, n, buf.size - n); if (k <= 0) break; n += k }
            if (n > 0) sink(buf, n, System.nanoTime() / 1000)
        }
    }

    fun stop() {
        running = false
        try { thread?.join(300) } catch (_: Exception) {}
        try { record?.stop() } catch (_: Exception) {}
        try { record?.release() } catch (_: Exception) {}
        record = null; thread = null
    }

    companion object {
        const val RATE = 48000
        const val CHANNELS = 1
        const val FRAME_BYTES = RATE / 1000 * AudioPacket.FRAME_MS * CHANNELS * 2   // 480 bytes = 5 ms
        private const val TAG = "DexShareMic"
    }
}

/** v4 (Mac -> tablet): plays PCM16 audio packets from the Mac with a small jitter cushion. */
class AudioPlayer {
    private var track: AudioTrack? = null
    private var channels = 0
    private var rate = 0
    private val policy = AudioJitterPolicy()

    @Synchronized fun play(p: AudioPacket) {
        if (p.format != AudioPacket.FORMAT_PCM16) return
        if (track == null || p.channels != channels || p.sampleRate != rate) open(p.channels, p.sampleRate)
        val t = track ?: return
        val queuedMs = 0.0   // AudioTrack has no cheap queue-depth query; WRITE_NON_BLOCKING drops when full.
        if (policy.decide(p.seq, queuedMs) == AudioJitterPolicy.Action.DROP) return
        t.write(p.payload, 0, p.payload.size, AudioTrack.WRITE_NON_BLOCKING)
    }

    private fun open(ch: Int, sr: Int) {
        close()
        val mask = if (ch == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val min = AudioTrack.getMinBufferSize(sr, mask, AudioFormat.ENCODING_PCM_16BIT)
        track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setAudioFormat(AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(sr).setChannelMask(mask).build())
            .setBufferSizeInBytes(maxOf(min, sr / 1000 * 60 * ch * 2))
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .setTransferMode(AudioTrack.MODE_STREAM).build().also { it.play() }
        channels = ch; rate = sr
    }

    @Synchronized fun close() {
        try { track?.stop() } catch (_: Exception) {}
        try { track?.release() } catch (_: Exception) {}
        track = null
    }
}

/** Saves files dropped on the Mac viewer to Downloads/DexCast via MediaStore (no storage permission needed). */
class DownloadsIncoming(private val context: Context) : ShareServer.IncomingFiles {
    override fun open(name: String, size: Long): ShareServer.Incoming {
        if (Build.VERSION.SDK_INT < 29) error("saving incoming files needs Android 10+")
        val cr = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS + "/" + FileTransfer.FOLDER)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri: Uri = cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: error("couldn't create the file")
        val out: OutputStream = cr.openOutputStream(uri) ?: error("couldn't open the file")
        return object : ShareServer.Incoming {
            override fun write(b: ByteArray) = out.write(b)
            override fun commit(): String {
                out.close()
                cr.update(uri, ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }, null, null)
                return "Downloads/${FileTransfer.FOLDER}/$name"
            }
            override fun abort() {
                try { out.close() } catch (_: Exception) {}
                try { cr.delete(uri, null, null) } catch (_: Exception) {}
            }
        }
    }
}
