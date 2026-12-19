#if os(macOS)
import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import AVFoundation
import ApplicationServices
import IOKit.pwr_mgt
import DexMirrorProtocol

// DexCast v5 additions to the Mac host: input from the tablet (finger, S Pen, gestures), waking the
// display for a trusted tablet, recording the stream, and the Wake-on-LAN address.

// MARK: Mac input

/// Posts mouse, tablet-pen and keyboard events for the tablet. Needs Accessibility permission for
/// DexCast (System Settings > Privacy & Security > Accessibility); without it macOS drops the events.
final class MacInput {
    static let shared = MacInput()
    let queue = DispatchQueue(label: "dexcast.input", qos: .userInteractive)
    private let source = CGEventSource(stateID: .hidSystemState)
    private var leftDown = false
    private var rightDown = false
    private var clickState: Int64 = 1
    private var clicks = ClickCounter()
    private var penDown = false
    private var penButtonRight = false
    private var penNear = false
    private var zoom = ZoomStepper()
    private var warned = false
    private static let penDeviceID: Int64 = 0x0D3C

    static func isTrusted(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }

    /// Asks once per run; returns whether events will be delivered.
    private func permitted() -> Bool {
        if Self.isTrusted(prompt: false) { return true }
        if !warned {
            warned = true
            _ = Self.isTrusted(prompt: true)
            Status.emit(["event": "needs-permission", "permission": "accessibility"])
            Status.log("tablet input ignored: allow DexCast in System Settings > Privacy & Security > Accessibility")
        }
        return false
    }

    private func post(_ e: CGEvent?) { e?.post(tap: .cghidEventTap) }

    // MARK: Finger as mouse

    func mouse(phase: String, at p: CGPoint, button: String) {
        queue.async { [self] in
            guard permitted() else { return }
            let right = button == "right"
            switch phase {
            case "hover":
                post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            case "down":
                clickState = Int64(clicks.down(x: Double(p.x), y: Double(p.y), now: ProcessInfo.processInfo.systemUptime))
                let e = CGEvent(mouseEventSource: source, mouseType: right ? .rightMouseDown : .leftMouseDown,
                                mouseCursorPosition: p, mouseButton: right ? .right : .left)
                e?.setIntegerValueField(.mouseEventClickState, value: right ? 1 : clickState)
                post(e)
                if right { rightDown = true } else { leftDown = true }
            case "move":
                if leftDown || rightDown {
                    let e = CGEvent(mouseEventSource: source, mouseType: rightDown ? .rightMouseDragged : .leftMouseDragged,
                                    mouseCursorPosition: p, mouseButton: rightDown ? .right : .left)
                    e?.setIntegerValueField(.mouseEventClickState, value: clickState)
                    post(e)
                } else {
                    post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
                }
            case "up", "cancel":
                if rightDown {
                    post(CGEvent(mouseEventSource: source, mouseType: .rightMouseUp, mouseCursorPosition: p, mouseButton: .right))
                    rightDown = false
                }
                if leftDown {
                    let e = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left)
                    e?.setIntegerValueField(.mouseEventClickState, value: clickState)
                    post(e)
                    leftDown = false
                }
            default: break
            }
        }
    }

    // MARK: S Pen as a pressure tablet

    /// Mouse events with the tablet-point subtype carry pressure and tilt; drawing apps (Photoshop, Krita,
    /// Affinity, Procreate-likes) read them from NSEvent.pressure / tilt. Proximity events announce the pen.
    func pen(_ s: PenSample, at p: CGPoint) {
        queue.async { [self] in
            guard permitted() else { return }
            switch s.phase {
            case "enter":
                proximity(true, at: p)
            case "leave":
                if penDown { penEvent(penButtonRight ? .rightMouseUp : .leftMouseUp, s, p, pressure: 0); penDown = false }
                proximity(false, at: p)
            case "hover":
                if !penNear { proximity(true, at: p) }
                penEvent(.mouseMoved, s, p, pressure: 0)
            case "down":
                if !penNear { proximity(true, at: p) }
                penButtonRight = s.barrel
                clickState = Int64(clicks.down(x: Double(p.x), y: Double(p.y), now: ProcessInfo.processInfo.systemUptime))
                penEvent(penButtonRight ? .rightMouseDown : .leftMouseDown, s, p, pressure: s.pressure)
                penDown = true
            case "move":
                if penDown { penEvent(penButtonRight ? .rightMouseDragged : .leftMouseDragged, s, p, pressure: s.pressure) }
                else { penEvent(.mouseMoved, s, p, pressure: 0) }
            case "up":
                if penDown { penEvent(penButtonRight ? .rightMouseUp : .leftMouseUp, s, p, pressure: 0) }
                penDown = false
            default: break
            }
        }
    }

    private func penEvent(_ type: CGEventType, _ s: PenSample, _ p: CGPoint, pressure: Double) {
        let button: CGMouseButton = (type == .rightMouseDown || type == .rightMouseDragged || type == .rightMouseUp) ? .right : .left
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        let pr = InputMath.clamp01(pressure)
        e.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        e.setDoubleValueField(.mouseEventPressure, value: pr)
        e.setIntegerValueField(.mouseEventClickState, value: clickState)
        e.setIntegerValueField(.tabletEventPointX, value: Int64(p.x * 10))
        e.setIntegerValueField(.tabletEventPointY, value: Int64(p.y * 10))
        e.setDoubleValueField(.tabletEventPointPressure, value: pr)
        e.setDoubleValueField(.tabletEventTiltX, value: InputMath.clampTilt(s.tiltX))
        e.setDoubleValueField(.tabletEventTiltY, value: InputMath.clampTilt(s.tiltY))
        e.setDoubleValueField(.tabletEventRotation, value: s.rotation)
        e.setIntegerValueField(.tabletEventDeviceID, value: Self.penDeviceID)
        e.setIntegerValueField(.tabletEventPointButtons, value: pr > 0 ? (button == .right ? 2 : 1) : 0)
        post(e)
    }

    private func proximity(_ enter: Bool, at p: CGPoint) {
        penNear = enter
        guard let e = CGEvent(source: source) else { return }
        e.type = .tabletProximity
        e.location = p
        e.setIntegerValueField(.tabletProximityEventVendorID, value: 0x0D3C)
        e.setIntegerValueField(.tabletProximityEventTabletID, value: 1)
        e.setIntegerValueField(.tabletProximityEventPointerID, value: 1)
        e.setIntegerValueField(.tabletProximityEventDeviceID, value: Self.penDeviceID)
        e.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 1)
        e.setIntegerValueField(.tabletProximityEventVendorPointerType, value: 0x0802)
        e.setIntegerValueField(.tabletProximityEventPointerType, value: 1)          // pen
        // device id, abs x/y, buttons, tilt x/y, pressure, rotation
        e.setIntegerValueField(.tabletProximityEventCapabilityMask, value: 0x2787)
        e.setIntegerValueField(.tabletProximityEventEnterProximity, value: enter ? 1 : 0)
        post(e)
    }

    // MARK: Gestures

    func wheel(dx: Int32, dy: Int32, at p: CGPoint) {
        queue.async { [self] in
            guard permitted() else { return }
            if !leftDown && !rightDown && !penDown {
                post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
            }
            guard let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
            else { return }
            e.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            e.location = p
            post(e)
        }
    }

    /// Pinch: macOS has no public way to post a magnify gesture, so each 25 % step is ⌘+ or ⌘−.
    func zoom(scale: Double, phase: String?) {
        queue.async { [self] in
            guard permitted() else { return }
            if phase == "begin" { zoom.reset() }
            let steps = zoom.update(scale: scale)
            for _ in 0..<abs(steps) { key(steps > 0 ? 24 : 27, flags: .maskCommand) }   // '=' / '-'
            if phase == "end" { zoom.reset() }
        }
    }

    /// Three-finger swipe -> Mission Control / App Exposé / Spaces via their default ⌃-arrow shortcuts.
    func swipe(_ dir: String) {
        guard let a = SwipeAction.forDirection(dir) else { return }
        queue.async { [self] in
            if a == .missionControl,
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher") {
                // Opening the Mission Control app works even when the shortcut was changed.
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                return
            }
            guard permitted() else { return }
            key(a.keyCode, flags: [.maskControl, .maskSecondaryFn])
        }
    }

    // MARK: v7 phone remote (protocol 1.5 B)

    /// Types text at the focused field, 20 UTF-16 units per key event (the CGEvent limit).
    func typeText(_ s: String) {
        queue.async { [self] in
            guard permitted() else { return }
            for chunk in RemotePad.textChunks(s) {
                let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
                let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                chunk.withUnsafeBufferPointer { b in
                    down?.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress)
                    up?.keyboardSetUnicodeString(stringLength: b.count, unicodeString: b.baseAddress)
                }
                post(down); post(up)
            }
        }
    }

    func keyPress(_ p: MacKeys.Press) {
        queue.async { [self] in
            guard permitted() else { return }
            var flags: CGEventFlags = []
            if p.command { flags.insert(.maskCommand) }
            if p.shift { flags.insert(.maskShift) }
            key(p.code, flags: flags)
        }
    }

    private func key(_ code: UInt16, flags: CGEventFlags) {
        let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true)
        down?.flags = flags
        let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false)
        up?.flags = flags
        post(down); post(up)
    }
}

// MARK: Where input lands

enum InputTargets {
    private static var windowCache: [CGWindowID: (rect: InputMath.Rect, at: Date)] = [:]
    private static let lock = NSLock()

    static func bounds(display: CGDirectDisplayID) -> InputMath.Rect {
        let b = CGDisplayBounds(display)
        return .init(x: Double(b.origin.x), y: Double(b.origin.y), width: Double(b.width), height: Double(b.height))
    }

    /// Window frame in global points, refreshed at most twice a second (windows move).
    static func bounds(window id: CGWindowID) -> InputMath.Rect? {
        lock.lock(); defer { lock.unlock() }
        if let c = windowCache[id], Date().timeIntervalSince(c.at) < 0.5 { return c.rect }
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let info = list.first, let d = info[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: d) else { return nil }
        let rect = InputMath.Rect(x: Double(r.origin.x), y: Double(r.origin.y), width: Double(r.width), height: Double(r.height))
        windowCache[id] = (rect, Date())
        return rect
    }
}

// MARK: Power

enum PowerControl {
    private static var displayAssertion: IOPMAssertionID = 0
    private static let lock = NSLock()

    /// Turns the display on (like touching the trackpad). Used when a trusted tablet asks to connect.
    static func wakeDisplay(reason: String = "DexCast tablet connected") {
        var id: IOPMAssertionID = 0
        let r = IOPMAssertionDeclareUserActivity(reason as CFString, kIOPMUserActiveLocal, &id)
        if r != kIOReturnSuccess { Status.log("wake: IOPMAssertionDeclareUserActivity returned \(r)") }
        // Belt and braces: caffeinate -u also declares user activity for a few seconds.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-u", "-t", "5"]
        try? p.run()
        Status.emit(["event": "woke-display"])
    }

    /// Keeps the display from sleeping while a tablet is watching it.
    static func keepDisplayAwake(_ on: Bool) {
        lock.lock(); defer { lock.unlock() }
        if on, displayAssertion == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString,
                                           IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "DexCast is mirroring to the tablet" as CFString, &id) == kIOReturnSuccess {
                displayAssertion = id
            }
        } else if !on, displayAssertion != 0 {
            IOPMAssertionRelease(displayAssertion)
            displayAssertion = 0
        }
    }
}

// MARK: Wake-on-LAN address

enum HardwareAddress {
    /// en0's MAC (Wi-Fi on a MacBook), else the first other en* interface.
    static func primary() -> String? {
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return nil }
        defer { freeifaddrs(ifap) }
        var found: [String: [UInt8]] = [:]
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let p = cur {
            defer { cur = p.pointee.ifa_next }
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK) else { continue }
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let bytes: [UInt8]? = sa.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { sdl in
                let nlen = Int(sdl.pointee.sdl_nlen), alen = Int(sdl.pointee.sdl_alen)
                guard alen == 6 else { return nil }
                let base = UnsafeRawPointer(sdl).advanced(by: 8 + nlen)   // sdl_data starts at byte 8
                return (0..<6).map { base.load(fromByteOffset: $0, as: UInt8.self) }
            }
            if let b = bytes, b.contains(where: { $0 != 0 }) { found[name] = b }
        }
        if let b = found["en0"] { return WakeOnLan.formatMAC(b) }
        return found.keys.sorted().first.flatMap { found[$0] }.map(WakeOnLan.formatMAC)
    }
}

// MARK: Recording

/// Writes an already-encoded HEVC/H.264 stream (no re-encode) plus PCM audio (encoded to AAC) to a .mov.
/// Used by the host (records the Mac screen it sends) and by the viewer (records the tablet it shows).
final class ClipRecorder {
    let url: URL
    private let withAudio: Bool
    private let q = DispatchQueue(label: "dexcast.recorder", qos: .utility)
    private var writer: AVAssetWriter?
    private var videoIn: AVAssetWriterInput?
    private var audioIn: AVAssetWriterInput?
    private var startPts = CMTime.invalid
    private var lastVideoPts = CMTime.invalid
    private var audioAnchorUs: Int64?
    private var audioFrames: Int64 = 0
    private var audioFormat: CMAudioFormatDescription?
    private var audioFormatKey = ""
    private var done = false
    // Q43 / M09: session manifest sidecar with markers. Written when the first frame lands and on finish.
    private(set) var manifest: RecordingManifest
    private var startedHost: CFTimeInterval?
    private var lastDiskCheck: CFTimeInterval = 0
    /// Called (on the recorder's queue) when free disk space runs out and the recording is finished safely.
    var onLowDisk: (() -> Void)?
    var manifestURL: URL { url.deletingLastPathComponent().appendingPathComponent(RecordingManifest.sidecarName(for: url.lastPathComponent)) }

    static var folder: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Movies")
        return movies.appendingPathComponent("DexCast", isDirectory: true)
    }

    static func newURL(source: String) -> URL {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = RecordingName.make(source: source, date: Date(), ext: "mov")
        let unique = FileTransfer.uniqueName(name) { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
        return folder.appendingPathComponent(unique)
    }

    init(url: URL, withAudio: Bool, source: String = "DexCast", role: String = "screen") {
        self.url = url
        self.withAudio = withAudio
        manifest = RecordingManifest(session: (url.lastPathComponent as NSString).deletingPathExtension, source: source,
                                     files: [.init(name: url.lastPathComponent, role: role, label: source)], startedAt: Date(), audio: withAudio)
    }

    static func freeBytes(at dir: URL = folder) -> Int64? {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let v = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let i = v?.volumeAvailableCapacityForImportantUsage { return i }
        return v?.volumeAvailableCapacity.map(Int64.init)
    }
    /// nil when there is room to start recording; otherwise why not.
    static func admission() -> String? { DiskAdmission.check(freeBytes: freeBytes()) }

    /// Adds a marker at the current point of the recording. nil until the first frame is written.
    func mark(_ name: String? = nil) -> RecordingMarker? {
        q.sync {
            guard !done, let t0 = startedHost else { return nil }
            let m = manifest.addMarker(at: CACurrentMediaTime() - t0, name: name)
            writeManifest()
            return m
        }
    }
    var markers: [RecordingMarker] { q.sync { manifest.markers } }

    private func writeManifest() {
        guard let d = manifest.encoded() else { return }
        try? d.write(to: manifestURL, options: .atomic)
    }

    private func begin(format: CMFormatDescription, pts: CMTime) -> Bool {
        do {
            let w = try AVAssetWriter(outputURL: url, fileType: .mov)
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            v.expectsMediaDataInRealTime = true
            guard w.canAdd(v) else { return false }
            w.add(v)
            if withAudio {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 160_000,
                ])
                a.expectsMediaDataInRealTime = true
                if w.canAdd(a) { w.add(a); audioIn = a }
            }
            guard w.startWriting() else { Status.log("recorder: \(w.error?.localizedDescription ?? "can't start")"); return false }
            w.startSession(atSourceTime: pts)
            writer = w; videoIn = v; startPts = pts
            // Marker time 0 is this first frame, so markers line up with the movie's own timeline.
            startedHost = CACurrentMediaTime()
            manifest.startedAt = Date()
            writeManifest()
            return true
        } catch {
            Status.log("recorder: \(error.localizedDescription)")
            return false
        }
    }

    /// Encoder output from VideoToolbox (has timing and a format description).
    func appendVideo(_ sb: CMSampleBuffer, keyframe: Bool) {
        q.async { [self] in
            guard !done else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            guard pts.isValid else { return }
            if writer == nil {
                guard keyframe, let fd = CMSampleBufferGetFormatDescription(sb), begin(format: fd, pts: pts) else { return }
            }
            guard let v = videoIn, v.isReadyForMoreMediaData else { return }
            if lastVideoPts.isValid && CMTimeCompare(pts, lastVideoPts) <= 0 { return }
            if v.append(sb) { lastVideoPts = pts }
            let now = CACurrentMediaTime()
            if now - lastDiskCheck > 5 {
                lastDiskCheck = now
                if DiskAdmission.shouldStop(freeBytes: Self.freeBytes(at: url.deletingLastPathComponent())) { onLowDisk?() }
            }
        }
    }

    /// Received frames (length-prefixed NAL units) with a timestamp in µs from the sender's clock.
    func appendVideo(lengthPrefixed data: Data, format: CMVideoFormatDescription, keyframe: Bool, ptsUs: Int64) {
        guard let sb = Self.sample(data, format: format, keyframe: keyframe, ptsUs: ptsUs) else { return }
        appendVideo(sb, keyframe: keyframe)
    }

    /// PCM16 little-endian interleaved. `captureUs` uses the same clock as the video timestamps.
    func appendAudio(pcm16 data: Data, channels: Int, rate: Int, captureUs: Int64) {
        q.async { [self] in
            guard !done, let a = audioIn, startPts.isValid, channels > 0, rate > 0, !data.isEmpty else { return }
            let frames = data.count / (2 * channels)
            guard frames > 0 else { return }
            // Timestamps from a running sample count keep the AAC track gap-free and monotonic;
            // re-anchor if the sender's clock runs away from it by more than 100 ms.
            if let anchor = audioAnchorUs {
                let expected = anchor + audioFrames * 1_000_000 / Int64(rate)
                if abs(captureUs - expected) > 100_000 && captureUs > expected { audioAnchorUs = captureUs; audioFrames = 0 }
            } else {
                audioAnchorUs = captureUs; audioFrames = 0
            }
            let ptsUs = audioAnchorUs! + audioFrames * 1_000_000 / Int64(rate)
            audioFrames += Int64(frames)
            let pts = CMTime(value: ptsUs, timescale: 1_000_000)
            guard CMTimeCompare(pts, startPts) >= 0, a.isReadyForMoreMediaData,
                  let fd = audioFormat(channels: channels, rate: rate),
                  let sb = Self.audioSample(data, format: fd, frames: frames, pts: CMTime(value: Int64(Double(ptsUs) * Double(rate) / 1_000_000), timescale: CMTimeScale(rate)))
            else { return }
            a.append(sb)
        }
    }

    private func audioFormat(channels: Int, rate: Int) -> CMAudioFormatDescription? {
        let key = "\(channels)/\(rate)"
        if key == audioFormatKey, let f = audioFormat { return f }
        var asbd = AudioStreamBasicDescription(mSampleRate: Float64(rate), mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1,
                                               mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 16, mReserved: 0)
        var fd: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &fd) == noErr else { return nil }
        audioFormat = fd; audioFormatKey = key
        return fd
    }

    private static func block(_ data: Data) -> CMBlockBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr,
              let bb = block else { return nil }
        let st: OSStatus = data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count)
        }
        return st == noErr ? bb : nil
    }

    private static func audioSample(_ data: Data, format: CMAudioFormatDescription, frames: Int, pts: CMTime) -> CMSampleBuffer? {
        guard let bb = block(data) else { return nil }
        var sb: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: bb,
                                                                   formatDescription: format, sampleCount: frames,
                                                                   presentationTimeStamp: pts, packetDescriptions: nil,
                                                                   sampleBufferOut: &sb) == noErr else { return nil }
        return sb
    }

    static func sample(_ data: Data, format: CMVideoFormatDescription, keyframe: Bool, ptsUs: Int64) -> CMSampleBuffer? {
        guard let bb = block(data) else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: ptsUs, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = data.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bb, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
              let s = sb else { return nil }
        if !keyframe, let atts = CMSampleBufferGetSampleAttachmentsArray(s, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return s
    }

    /// Finishes the file. `completion` gets the URL when something was written.
    func finish(_ completion: @escaping (URL?, String?) -> Void) {
        q.async { [self] in
            guard !done else { return }
            done = true
            guard let w = writer, w.status == .writing else {
                completion(nil, writer?.error?.localizedDescription ?? "no picture arrived while recording")
                // Nothing playable was written: remove the empty file. A partly written one is kept.
                if writer == nil { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: manifestURL) }
                else { manifest.note = "Writing failed: \(writer?.error?.localizedDescription ?? "unknown")"; writeManifest() }
                return
            }
            videoIn?.markAsFinished()
            audioIn?.markAsFinished()
            if lastVideoPts.isValid { w.endSession(atSourceTime: lastVideoPts) }
            let duration = lastVideoPts.isValid && startPts.isValid ? CMTimeGetSeconds(CMTimeSubtract(lastVideoPts, startPts)) : nil
            w.finishWriting {
                self.q.async {
                    if w.status == .completed { self.manifest.finish(at: Date(), duration: duration) }
                    else { self.manifest.note = "Writing failed: \(w.error?.localizedDescription ?? "unknown")" }
                    self.writeManifest()
                    completion(w.status == .completed ? self.url : nil, w.error?.localizedDescription)
                }
            }
        }
    }
}

// MARK: What the host shows (changed live from the DexCast app over stdin)

enum CastSelection {
    private static let lock = NSLock()
    private static var _window: CGWindowID?
    static var windowID: CGWindowID? {
        get { lock.lock(); defer { lock.unlock() }; return _window }
        set { lock.lock(); _window = newValue; lock.unlock() }
    }
}

/// Reads HostCommand lines from stdin (the DexCast app writes them) and applies them.
enum HostCommands {
    static func listen(server: MirrorServer) {
        let fh = FileHandle.standardInput
        var buffer = Data()
        fh.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            buffer.append(d)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard let cmd = HostCommand.parse(line) else { continue }
                DispatchQueue.main.async { apply(cmd, server: server) }
            }
            if buffer.count > 4096 { buffer.removeAll() }
        }
    }

    static func apply(_ cmd: HostCommand, server: MirrorServer) {
        switch cmd {
        case .castWindow(let id):
            CastSelection.windowID = id
            Status.emit(["event": "cast-target", "window": Int(id)])
            server.restartSession(reason: "window")
        case .castDisplay:
            CastSelection.windowID = nil
            Status.emit(["event": "cast-target", "window": 0])
            server.restartSession(reason: "display")
        case .extend(let on):
            if server.options.requestsCaptureApproval { server.setRequestedExtend(on) }
            else {
                setExtend(on)
                server.restartSession(reason: on ? "extend" : "mirror")
            }
        case .record(let on):
            server.setRecording(on)
        case .forgetTablet:
            server.forgetTablet()
        case .marker(let name):
            server.addMarker(name)
        case .approveShare(let id):
            server.approveShare(id)
        case .stopShare:
            server.stopSharing()
        }
    }

    /// Creates or removes the virtual "DexCast Tablet" display.
    static func setExtend(_ on: Bool) {
        if on {
            if let id = VirtualTabletDisplay.create() {
                DisplayCatalog.preferredID = id
                Status.emit(["event": "mode", "mode": "extend"])
            } else {
                Status.emit(["event": "error", "message": "Extend couldn't create a second display on this Mac; mirroring instead."])
                Status.emit(["event": "mode", "mode": "mirror"])
            }
        } else {
            VirtualTabletDisplay.destroy()
            DisplayCatalog.preferredID = nil
            Status.emit(["event": "mode", "mode": "mirror"])
        }
    }
}
#endif
