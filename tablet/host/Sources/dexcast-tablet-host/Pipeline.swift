#if os(macOS)
import Foundation
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreVideo
import DexMirrorProtocol

enum VideoCodec: String {
    case hevc, h264
    var cmType: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }
}

struct EncodedFrame {
    let stream: UInt8
    let annexB: Data
    let keyframe: Bool
    let hasParameterSets: Bool
    let captureUs: Int64
    let encodeUs: Int64
    /// v5: the VideoToolbox output, for recording without re-encoding.
    var sample: CMSampleBuffer? = nil
}

/// One display: a ScreenCaptureKit stream feeding a VideoToolbox real-time encoder.
/// Both pipelines run all the time while a tablet is connected ("warm standby"),
/// so switching screens only needs a forced keyframe, not a new capture session.
final class DisplayPipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    let display: DisplayInfo
    let width: Int
    let height: Int
    private(set) var fps: Int
    let codec: VideoCodec
    let keyframeIntervalSeconds: Double
    let onFrame: (EncodedFrame) -> Void

    private let queue: DispatchQueue
    private var scStream: SCStream?
    private var config: SCStreamConfiguration?
    private var session: VTCompressionSession?
    private var lastPixelBuffer: CVPixelBuffer?
    private var forceKeyframe = true
    private var lastKeyframeRequestUs: Int64 = 0
    private var lastPtsUs: Int64 = 0
    private var bitrate: Int
    private(set) var lowLatencyRateControl = false

    // Stats (read on the pipeline queue via statsSnapshot()).
    private var framesEncoded = 0
    private var encodeUsTotal: Int64 = 0
    private var bytesOut = 0

    init(display: DisplayInfo, width: Int, height: Int, fps: Int, codec: VideoCodec, bitrate: Int,
         keyframeIntervalSeconds: Double, onFrame: @escaping (EncodedFrame) -> Void) {
        self.display = display
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.bitrate = bitrate
        self.keyframeIntervalSeconds = keyframeIntervalSeconds
        self.onFrame = onFrame
        self.queue = DispatchQueue(label: "dexcast.pipeline.\(display.stream)", qos: .userInteractive)
    }

    // MARK: Lifecycle

    func start() async throws {
        try queue.sync { try makeEncoder() }
        let cfg = SCStreamConfiguration()
        cfg.width = width
        cfg.height = height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // NV12, what the encoder wants
        cfg.queueDepth = 3                                                    // smallest allowed: least buffering
        cfg.showsCursor = true
        cfg.scalesToFit = true
        // v5: a single window (window casting) or the whole display.
        let filter = display.scWindow.map { SCContentFilter(desktopIndependentWindow: $0) }
            ?? SCContentFilter(display: display.scDisplay, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        scStream = s
        config = cfg
        Status.log("stream \(display.stream) (\(display.name)) capturing \(width)x\(height) @\(fps) \(codec.rawValue), low-latency RC: \(lowLatencyRateControl)")
    }

    func stop() {
        let s = scStream
        scStream = nil
        s?.stopCapture { _ in }
        queue.sync {
            if let session = session {
                VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
                VTCompressionSessionInvalidate(session)
            }
            session = nil
            lastPixelBuffer = nil
        }
    }

    /// Ask for an IDR frame now. Uses kVTEncodeFrameOptionKey_ForceKeyFrame on the running
    /// session (no encoder restart), so recovery after packet loss costs one frame.
    /// If the screen is idle (ScreenCaptureKit sends no new frames), the last captured
    /// image is re-encoded so the tablet gets a picture at once.
    func requestKeyframe() {
        queue.async {
            let now = HostClock.nowUs()
            if now - self.lastKeyframeRequestUs < 20_000 { return }   // coalesce duplicate requests within one frame
            self.lastKeyframeRequestUs = now
            self.forceKeyframe = true
            if let pb = self.lastPixelBuffer { self.encode(pb, captureUs: now) }
        }
    }

    func setBitrate(_ bps: Int) {
        queue.async {
            self.bitrate = bps
            if let s = self.session { self.applyBitrate(s) }
        }
    }

    /// v5 auto-tune: lower/raise the capture rate without restarting the stream.
    func setFrameRate(_ newFps: Int) {
        queue.async {
            guard newFps != self.fps, let s = self.scStream, let cfg = self.config else { return }
            self.fps = newFps
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(newFps))
            if let session = self.session {
                VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: newFps))
            }
            s.updateConfiguration(cfg) { err in if let err { Status.log("fps change failed: \(err.localizedDescription)") } }
        }
    }

    func statsSnapshot(reset: Bool) -> (frames: Int, avgEncodeMs: Double, bytes: Int) {
        queue.sync {
            let r = (framesEncoded, framesEncoded > 0 ? Double(encodeUsTotal) / Double(framesEncoded) / 1000 : 0, bytesOut)
            if reset { framesEncoded = 0; encodeUsTotal = 0; bytesOut = 0 }
            return r
        }
    }

    // MARK: Encoder

    private func makeEncoder() throws {
        var s: VTCompressionSession?
        // Low-latency rate control (WWDC21) avoids frame-level bitrate overshoot that
        // otherwise builds queueing delay. Not every codec/OS supports it with HEVC,
        // so fall back to the normal real-time encoder and report which one we got.
        let lowLatencySpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let hwSpec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: codec.cmType, encoderSpecification: lowLatencySpec as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        lowLatencyRateControl = status == noErr
        if status != noErr {
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: codec.cmType, encoderSpecification: hwSpec as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let session = s else {
            throw NSError(domain: "dexcast.encoder", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "VTCompressionSessionCreate failed (\(status))"])
        }
        func set(_ key: CFString, _ value: CFTypeRef) {
            let st = VTSessionSetProperty(session, key: key, value: value)
            if st != noErr { Status.log("encoder property \(key) not applied (\(st))") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)          // no B-frames
        set(kVTCompressionPropertyKey_ProfileLevel,
            codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: Int(Double(fps) * keyframeIntervalSeconds)))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: keyframeIntervalSeconds))
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0))
        applyBitrate(session)
        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    private func applyBitrate(_ session: VTCompressionSession) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        // Hard cap at 1.5x average over 1 s so a burst can't flood Wi-Fi queues.
        let limits = [NSNumber(value: bitrate / 8 * 3 / 2), NSNumber(value: 1)] as CFArray
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits)
    }

    private func encode(_ pb: CVPixelBuffer, captureUs: Int64) {
        guard let session = session else { return }
        // VideoToolbox needs strictly increasing timestamps; a re-encoded idle frame
        // could otherwise collide with the next captured one.
        let ptsUs = max(captureUs, lastPtsUs + 1)
        lastPtsUs = ptsUs
        let pts = CMTime(value: ptsUs, timescale: 1_000_000)
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary
            forceKeyframe = false
        }
        let st = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: pts,
                                                 duration: .invalid, frameProperties: props, infoFlagsOut: nil) {
            [weak self] status, _, sample in
            guard let self = self, status == noErr, let sample = sample else { return }
            self.handleEncoded(sample, captureUs: captureUs)
        }
        if st != noErr { Status.log("encode failed on stream \(display.stream): \(st)") }
    }

    private func handleEncoded(_ sample: CMSampleBuffer, captureUs: Int64) {
        guard CMSampleBufferDataIsReady(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return }
        var notSync = false
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let first = atts.first {
            notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        }
        let keyframe = !notSync
        var paramSets: [Data] = []
        var nalLength: Int32 = 4
        if let fmt = CMSampleBufferGetFormatDescription(sample) {
            let ps = Self.parameterSets(fmt, codec: codec)
            nalLength = ps.nalLength
            if keyframe { paramSets = ps.sets }
        }
        let length = CMBlockBufferGetDataLength(block)
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copyStatus == noErr, let annexB = try? AnnexB.convert(avcc: avcc, lengthSize: Int(nalLength), parameterSets: paramSets)
        else { return }
        let encodeUs = max(0, HostClock.nowUs() - captureUs)
        framesEncoded += 1
        encodeUsTotal += encodeUs
        bytesOut += annexB.count
        onFrame(EncodedFrame(stream: display.stream, annexB: annexB, keyframe: keyframe,
                             hasParameterSets: !paramSets.isEmpty, captureUs: captureUs, encodeUs: encodeUs, sample: sample))
    }

    static func parameterSets(_ fmt: CMFormatDescription, codec: VideoCodec) -> (sets: [Data], nalLength: Int32) {
        var count = 0
        var nal: Int32 = 4
        var sets: [Data] = []
        if codec == .hevc {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nal) == noErr
            else { return ([], 4) }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = ptr {
                    sets.append(Data(bytes: p, count: size))
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nal) == noErr
            else { return ([], 4) }
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = ptr {
                    sets.append(Data(bytes: p, count: size))
                }
            }
        }
        return (sets, nal)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        guard let atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = atts.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var captureUs = HostClock.nowUs()
        if let displayTime = info[.displayTime] as? UInt64 {
            captureUs = HostClock.machToUs(displayTime)
        }
        lastPixelBuffer = pb
        encode(pb, captureUs: captureUs)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Status.log("capture stopped on stream \(display.stream): \(error.localizedDescription)")
        Status.emit(["event": "capture-stopped", "stream": Int(display.stream), "message": error.localizedDescription])
    }
}
#endif
