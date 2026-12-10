#if os(macOS)
import Foundation
import AVFoundation
import CoreMedia
import CoreMediaIO
import QuartzCore
import DexMirrorProtocol

/// v8: feeds the mixer's output into an installed camera extension's *sink stream* through Apple's
/// public CoreMediaIO API, so Zoom/Brave/Jitsi can pick it as a camera.
///
/// Today that is OBS Studio's free, Apple-notarized "OBS Virtual Camera" extension (installed once by
/// OBS; OBS itself does not need to run). If DexCast later ships its own signed extension named
/// "DexCast Camera" (needs the paid Apple Developer Program), it is preferred automatically —
/// nothing else changes. Written against Apple's CMIO headers; no OBS code is used.
final class VirtualCameraSink {
    private(set) var deviceName: String?
    private(set) var lastError = ""
    private(set) var framesSent = 0
    private var deviceID = CMIOObjectID(0)
    private var streamID = CMIOStreamID(0)
    private var queue: CMSimpleQueue?
    private var format: CMVideoFormatDescription?
    private var fullSince: Double?

    var isConnected: Bool { queue != nil }

    private static func address<T: BinaryInteger>(_ selector: T) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func ids<T: BinaryInteger>(_ object: CMIOObjectID, _ selector: T) -> [CMIOObjectID] {
        var a = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        let st = out.withUnsafeMutableBytes { raw in
            CMIOObjectGetPropertyData(object, &a, 0, nil, size, &used, raw.baseAddress!)
        }
        guard st == noErr else { return [] }
        return Array(out.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    private static func name(_ object: CMIOObjectID) -> String? {
        var a = address(kCMIOObjectPropertyName)
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var used: UInt32 = 0
        var value: Unmanaged<CFString>?
        let st = withUnsafeMutablePointer(to: &value) { p in
            CMIOObjectGetPropertyData(object, &a, 0, nil, size, &used, p)
        }
        guard st == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }

    /// Every CoreMediaIO camera name this process can see (for status and the self-test).
    static func deviceNames() -> [String] {
        // Touching AVFoundation first makes CoreMediaIO publish extension cameras in this process.
        _ = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
        return ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).compactMap { name($0) }
    }

    @discardableResult
    func connect() -> Bool {
        disconnect()
        _ = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
        let devices = Self.ids(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)
        let named = devices.compactMap { id in Self.name(id).map { (id, $0) } }
        guard let want = VirtualCameraChoice.pick(named.map { $0.1 }),
              let dev = named.first(where: { $0.1 == want })?.0 else {
            lastError = "no-virtual-camera"
            return false
        }
        // A camera extension with a sink lists two streams: [0] what apps receive, [1] what we feed.
        let streams = Self.ids(dev, kCMIODevicePropertyStreams)
        guard streams.count >= 2 else { lastError = "\(want) has no input stream (update OBS to 30 or newer)"; return false }
        let sink = streams[1]
        var q: Unmanaged<CMSimpleQueue>?
        let st = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, nil, &q)
        guard st == noErr, let queue = q?.takeRetainedValue() else { lastError = "\(want): couldn't open its input (\(st))"; return false }
        let started = CMIODeviceStartStream(dev, sink)
        guard started == noErr else { lastError = "\(want) is busy or off (\(started))"; return false }
        fullSince = nil
        self.queue = queue
        deviceID = dev
        streamID = sink
        deviceName = want
        lastError = ""
        return true
    }

    /// Hands one frame to the extension. Drops it (never blocks) if the extension hasn't caught up.
    func send(_ pb: CVPixelBuffer) {
        guard let q = queue else { return }
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pb) {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
            format = fd
        }
        guard let fd = format else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(MixGeometry.fps)),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescription: fd,
                                                       sampleTiming: &timing, sampleBufferOut: &sb) == noErr,
              let sample = sb else { return }
        let full = CMSimpleQueueGetCount(q) >= CMSimpleQueueGetCapacity(q)
        let h = SinkHealth.check(queueFull: full, fullSince: fullSince, now: CACurrentMediaTime())
        fullSince = h.fullSince
        if h.reconnect {
            // The camera stopped taking frames (turned off, or another app is feeding it): let go and retry.
            let name = deviceName ?? "the virtual camera"
            disconnect()
            lastError = "\(name) stopped taking frames (another app using it, or it was turned off)"
            return
        }
        guard !full else { return }
        let st = CMSimpleQueueEnqueue(q, element: Unmanaged.passRetained(sample).toOpaque())
        if st != noErr { Unmanaged.passUnretained(sample).release() } else { framesSent += 1 }
    }

    /// Frames waiting in the camera's input queue (the extension drains it as it takes frames).
    var queued: Int { queue.map { Int(CMSimpleQueueGetCount($0)) } ?? 0 }

    func disconnect() {
        if queue != nil { CMIODeviceStopStream(deviceID, streamID) }
        queue = nil
        deviceName = nil
        format = nil
        fullSince = nil
    }
}
#endif
