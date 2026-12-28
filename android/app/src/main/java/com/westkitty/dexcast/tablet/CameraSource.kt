package com.westkitty.dexcast.tablet

import android.annotation.SuppressLint
import android.content.Context
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.TotalCaptureResult
import android.media.MediaCodec
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.util.Range
import android.view.Surface
import org.json.JSONObject

/**
 * v8 camera-as-webcam: pure choices (unit tested). The camera feeds the same encoder and share server as
 * screen sharing, so the Mac viewer/mixer and the phone<->tablet viewer receive it with no new protocol.
 */
object CameraPlan {
    const val FRONT = "front"
    const val BACK = "back"
    const val FPS = 30

    data class Size(val w: Int, val h: Int)

    /** Landscape 16:9 first (what video calls want), smallest acceptable last. */
    val PREFERRED = listOf(Size(1920, 1080), Size(1280, 720), Size(960, 540), Size(640, 480))

    /**
     * The first preferred size that EVERY camera offers, so flipping front/back keeps the same encoder
     * (no new stream, no viewer re-setup). Falls back to the first preferred size the first camera offers.
     */
    fun pick(offered: List<Set<Size>>): Size? {
        val nonEmpty = offered.filter { it.isNotEmpty() }
        if (nonEmpty.isEmpty()) return null
        PREFERRED.firstOrNull { s -> nonEmpty.all { s in it } }?.let { return it }
        return PREFERRED.firstOrNull { it in nonEmpty.first() }
    }

    fun other(facing: String) = if (facing == FRONT) BACK else FRONT
    fun parseFacing(s: String?): String? = when (s) { FRONT -> FRONT; BACK -> BACK; else -> null }

    /** Picks a steady 30 fps auto-exposure range: exactly [30,30] if offered, else the widest range ending at 30. */
    fun fpsRange(ranges: List<Pair<Int, Int>>, fps: Int = FPS): Pair<Int, Int>? =
        ranges.firstOrNull { it.first == fps && it.second == fps }
            ?: ranges.filter { it.second == fps }.maxByOrNull { it.first }

    /** Control message the Mac mixer sends: {"type":"camera","facing":"front"|"back"|"flip"}. */
    const val TYPE = "camera"
    const val FLIP = "flip"
    fun command(o: JSONObject): String? =
        if (o.optString("type") != TYPE) null else when (val f = o.optString("facing")) { FRONT, BACK, FLIP -> f; else -> null }

    /** What the facing becomes after [cmd] (null = no change). */
    fun apply(current: String, cmd: String): String? = when (cmd) {
        FLIP -> other(current)
        current -> null
        FRONT, BACK -> cmd
        else -> null
    }

    fun label(facing: String) = if (facing == FRONT) "Front camera" else "Back camera"

    /**
     * v8.1 privacy: the camera only runs while a paired viewer is connected. [live] = camera running now,
     * [viewer] = the connected viewer's name (null = nobody). OPEN/CLOSE/NONE is what the service does.
     */
    enum class Step { OPEN, CLOSE, NONE }
    fun onViewer(live: Boolean, viewer: String?): Step = when {
        viewer != null && !live -> Step.OPEN
        viewer == null && live -> Step.CLOSE
        else -> Step.NONE
    }

    /** [degrees] from the tilt sensor as a quarter turn. Keeps [current] until clearly past halfway, so it can't flicker. */
    fun quarterTurn(current: Int, degrees: Int): Int {
        if (degrees < 0) return current   // lying flat
        val away = Math.abs(degrees - current).let { minOf(it, 360 - it) }
        return if (away <= 60) current else (degrees + 45) / 90 * 90 % 360
    }

    /** Clockwise turn that makes the raw camera picture upright (Android's JPEG orientation rule). */
    fun upright(sensor: Int, held: Int, facing: String): Int =
        (sensor + (if (facing == FRONT) -held else held) + 360) % 360

    /** Facing after [cmd] when this device only has some cameras ([has]); null = nothing to do. */
    fun next(current: String, cmd: String, has: (String) -> Boolean): String? =
        apply(current, cmd)?.takeIf(has)
}

/** Camera2 straight into the encoder's input surface: no copies, no preview, the GPU does the scaling. */
class CameraSource(context: Context) {
    private val mgr = context.getSystemService(CameraManager::class.java)
    private val thread = HandlerThread("dexcast-camera").apply { start() }
    private val handler = Handler(thread.looper)
    private val lock = Any()
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var requestTarget: Surface? = null
    @Volatile private var frameRate = CameraPlan.FPS
    @Volatile var torch = false; private set
    @Volatile var aeAfLock = false; private set
    /** Bumped by every open()/close(): callbacks from an older open close their camera and stay quiet. */
    private var gen = 0
    @Volatile var facing = CameraPlan.BACK; private set
    var onError: ((String) -> Unit)? = null
    var onInterrupted: (() -> Unit)? = null
    var onFrame: (() -> Unit)? = null

    fun cameraId(f: String): String? = try {
        val want = if (f == CameraPlan.FRONT) CameraCharacteristics.LENS_FACING_FRONT else CameraCharacteristics.LENS_FACING_BACK
        mgr.cameraIdList.firstOrNull { mgr.getCameraCharacteristics(it).get(CameraCharacteristics.LENS_FACING) == want }
    } catch (_: Exception) { null }

    fun available(): List<String> = listOf(CameraPlan.BACK, CameraPlan.FRONT).filter { cameraId(it) != null }

    private fun characteristics(f: String) = cameraId(f)?.let { mgr.getCameraCharacteristics(it) }

    fun sensorOrientation(f: String = facing): Int =
        try { characteristics(f)?.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0 } catch (_: Exception) { 0 }

    fun hasTorch(f: String = facing): Boolean =
        characteristics(f)?.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true

    fun canLock(f: String = facing): Boolean {
        val caps = characteristics(f) ?: return false
        return caps.get(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE) == true &&
            caps.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES)?.contains(CaptureRequest.CONTROL_AF_MODE_AUTO) == true
    }

    private fun ranges(caps: CameraCharacteristics?) =
        caps?.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES)
            ?.map { it.lower to it.upper }.orEmpty()

    fun supports(f: String, preset: CameraPreset): Boolean {
        val caps = characteristics(f) ?: return false
        val size = CameraPlan.Size(preset.width, preset.height)
        if (size !in sizes(f) || CameraPlan.fpsRange(ranges(caps), preset.fps) == null) return false
        val map = caps.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) ?: return false
        val minNanos = map.getOutputMinFrameDuration(MediaCodec::class.java, android.util.Size(size.w, size.h))
        return minNanos == 0L || minNanos <= 1_000_000_000L / preset.fps + 1
    }

    private fun sizes(f: String): Set<CameraPlan.Size> = try {
        val id = cameraId(f)
        val map = id?.let { mgr.getCameraCharacteristics(it).get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP) }
        map?.getOutputSizes(MediaCodec::class.java)?.map { CameraPlan.Size(it.width, it.height) }?.toSet() ?: emptySet()
    } catch (_: Exception) { emptySet() }

    /** One size both cameras can send, so a flip never changes the stream. */
    fun planSize(): CameraPlan.Size? = CameraPlan.pick(available().map { sizes(it) })

    @SuppressLint("MissingPermission")   // ShareService checks CAMERA before calling this.
    fun open(f: String, target: Surface, fps: Int = CameraPlan.FPS) {
        close()
        val chosen = if (cameraId(f) != null) f else CameraPlan.other(f)
        val id = cameraId(chosen) ?: run { onError?.invoke("This device has no camera DexCast can use"); return }
        if (facing != chosen) {
            torch = false
            aeAfLock = false
        }
        facing = chosen
        frameRate = fps
        val my = synchronized(lock) { gen }
        fun current() = synchronized(lock) { my == gen }
        try {
            mgr.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(d: CameraDevice) {
                    val keep = synchronized(lock) { if (my == gen) { device = d; true } else false }
                    if (keep) startSession(d, target, my) else d.close()   // closed/flipped meanwhile
                }
                override fun onDisconnected(d: CameraDevice) {
                    d.close()
                    if (current()) { synchronized(lock) { if (device === d) device = null }; onInterrupted?.invoke() }
                }
                override fun onError(d: CameraDevice, error: Int) {
                    d.close()
                    if (!current()) return
                    synchronized(lock) { if (device === d) device = null }
                    if (error == ERROR_CAMERA_IN_USE || error == ERROR_MAX_CAMERAS_IN_USE || error == ERROR_CAMERA_DEVICE)
                        onInterrupted?.invoke()
                    else onError?.invoke("The camera stopped (error $error)")
                }
            }, handler)
        } catch (e: android.hardware.camera2.CameraAccessException) {
            if (e.reason == android.hardware.camera2.CameraAccessException.CAMERA_DISABLED) onError?.invoke("Camera access is off")
            else onInterrupted?.invoke()
        } catch (e: Exception) { onError?.invoke("Couldn't open the camera: ${e.message}") }
    }

    private fun startSession(d: CameraDevice, target: Surface, my: Int) {
        try {
            @Suppress("DEPRECATION")
            d.createCaptureSession(listOf(target), object : CameraCaptureSession.StateCallback() {
                override fun onConfigured(s: CameraCaptureSession) {
                    val keep = synchronized(lock) { if (my == gen && device === d) { session = s; requestTarget = target; true } else false }
                    if (!keep) { s.close(); return }
                    try {
                        repeatRequest(d, s, target, focusTrigger = aeAfLock)
                    } catch (e: Exception) { if (synchronized(lock) { my == gen }) onError?.invoke("Camera didn't start: ${e.message}") }
                }
                override fun onConfigureFailed(s: CameraCaptureSession) {
                    if (synchronized(lock) { my == gen }) onError?.invoke("The camera refused this video size")
                }
            }, handler)
        } catch (e: Exception) { if (synchronized(lock) { my == gen }) onError?.invoke("Camera didn't start: ${e.message}") }
    }

    fun setControls(lockExposureAndFocus: Boolean?, light: Boolean?, onApplied: () -> Unit) {
        handler.post {
            synchronized(lock) {
                val previousLock = aeAfLock
                val previousTorch = torch
                aeAfLock = (lockExposureAndFocus ?: aeAfLock) && canLock()
                torch = (light ?: torch) && hasTorch()
                val d = device
                val s = session
                val target = requestTarget
                if (d != null && s != null && target != null) {
                    try {
                        repeatRequest(d, s, target, focusTrigger = aeAfLock != previousLock)
                    } catch (e: Exception) {
                        aeAfLock = previousLock
                        torch = previousTorch
                        Log.w("DexCamera", "Camera rejected the settings", e)
                    }
                }
            }
            onApplied()
        }
    }

    private fun repeatRequest(d: CameraDevice, s: CameraCaptureSession, target: Surface, focusTrigger: Boolean) {
        val caps = mgr.getCameraCharacteristics(d.id)
        val req = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
            addTarget(target)
            set(CaptureRequest.CONTROL_MODE, CaptureRequest.CONTROL_MODE_AUTO)
            val afModes = caps.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES)
            if (aeAfLock) set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO)
            else if (afModes?.contains(CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO) == true)
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
            if (caps.get(CameraCharacteristics.CONTROL_AE_LOCK_AVAILABLE) == true)
                set(CaptureRequest.CONTROL_AE_LOCK, aeAfLock)
            if (caps.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true)
                set(CaptureRequest.FLASH_MODE, if (torch) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF)
            CameraPlan.fpsRange(ranges(caps), frameRate)?.let {
                set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(it.first, it.second))
            }
        }
        if (focusTrigger) {
            req.set(CaptureRequest.CONTROL_AF_TRIGGER, if (aeAfLock) CaptureRequest.CONTROL_AF_TRIGGER_START
                else CaptureRequest.CONTROL_AF_TRIGGER_CANCEL)
            s.capture(req.build(), null, handler)
            req.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_IDLE)
        }
        s.setRepeatingRequest(req.build(), object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
                if (synchronized(lock) { this@CameraSource.session === session }) onFrame?.invoke()
            }
        }, handler)
    }

    /** Stops capturing and frees the camera (the green privacy dot goes away). Safe to call any time. */
    fun close() {
        val (s, d) = synchronized(lock) { gen++; val pair = session to device; session = null; device = null; requestTarget = null; pair }
        try { s?.close() } catch (_: Exception) {}
        try { d?.close() } catch (_: Exception) {}
    }

    /** Lets the service pick front/back while the camera is off (standby). */
    fun choose(f: String) {
        if (f != facing && cameraId(f) != null) {
            facing = f
            torch = false
            aeAfLock = false
        }
    }

    fun release() {
        close()
        thread.quitSafely()
        Log.i("DexCamera", "camera released")
    }
}
