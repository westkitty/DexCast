#if os(macOS)
import Foundation
import CoreGraphics
import CoreMedia
import AudioToolbox
import ScreenCaptureKit
import DexMirrorProtocol

// DexCast v4 additions to the Mac -> tablet host: Mac audio to the tablet, and "Extend" mode
// (the tablet becomes a second Mac display through a CGVirtualDisplay).

// MARK: Extend (CGVirtualDisplay)

/// CGVirtualDisplay is private API (used by DisplayLink, BetterDisplay, Sidecar-likes). We reach it
/// through the Objective-C runtime so the host still builds and runs if Apple removes it: in that
/// case `create` returns nil and the host falls back to mirroring.
enum VirtualTabletDisplay {
    private static var display: NSObject?
    static private(set) var displayID: CGDirectDisplayID?

    static func create(width: Int = 2960, height: Int = 1848, name: String = "DexCast Tablet") -> CGDirectDisplayID? {
        if let id = displayID { return id }
        guard let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type,
              let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type else { return nil }
        let desc = descClass.init()
        desc.setValue(DispatchQueue.main, forKey: "queue")
        desc.setValue(name, forKey: "name")
        desc.setValue(NSValue(size: NSSize(width: 285, height: 178)), forKey: "sizeInMillimeters")   // 14.6" Tab S9 Ultra
        desc.setValue(NSNumber(value: UInt32(width)), forKey: "maxPixelsWide")
        desc.setValue(NSNumber(value: UInt32(height)), forKey: "maxPixelsHigh")
        // 0.9.3: macOS 27 refuses a virtual display whose vendor/product ID is 0
        // (WindowServer: "Invalid arguments, vendorID = 0x0, productId = 0x0"), so Extend silently mirrored.
        if desc.responds(to: NSSelectorFromString("setVendorID:")) { desc.setValue(NSNumber(value: UInt32(0xEEEE)), forKey: "vendorID") }
        if desc.responds(to: NSSelectorFromString("setProductID:")) { desc.setValue(NSNumber(value: UInt32(0xDC01)), forKey: "productID") }
        if desc.responds(to: NSSelectorFromString("setSerialNum:")) { desc.setValue(NSNumber(value: UInt32(1)), forKey: "serialNum") }
        // 0.9.4: macOS 27.2.1 returns nil from initWithDescriptor: unless the descriptor has sRGB color primaries.
        let primaries: [(String, String, CGFloat, CGFloat)] = [
            ("setWhitePoint:", "whitePoint", 0.3127, 0.3290),
            ("setRedPrimary:", "redPrimary", 0.6400, 0.3300),
            ("setGreenPrimary:", "greenPrimary", 0.3000, 0.6000),
            ("setBluePrimary:", "bluePrimary", 0.1500, 0.0600),
        ]
        for (setter, key, x, y) in primaries where desc.responds(to: NSSelectorFromString(setter)) {
            desc.setValue(NSValue(point: NSPoint(x: x, y: y)), forKey: key)
        }

        let initDesc = NSSelectorFromString("initWithDescriptor:")
        guard displayClass.instancesRespond(to: initDesc),
              let allocated = (displayClass as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject else { return nil }
        guard let vd = allocated.perform(initDesc, with: desc)?.takeUnretainedValue() as? NSObject else {
            Status.log("extend mode: CGVirtualDisplay initWithDescriptor: returned nil; mirroring instead")
            return nil
        }

        // 0.9.4: the real encoding of initWithWidth:height:refreshRate: is @32@0:8I16I20d24 (UInt32, UInt32, Double).
        // Passing Double width/height put them in floating-point registers on ARM64 and corrupted the mode.
        typealias InitMode = @convention(c) (AnyObject, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
        let initModeSel = NSSelectorFromString("initWithWidth:height:refreshRate:")
        guard modeClass.instancesRespond(to: initModeSel) else { return nil }
        func mode(_ w: Int, _ h: Int) -> AnyObject? {
            guard let m = (modeClass as AnyObject).perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() else { return nil }
            let imp = unsafeBitCast(m.method(for: initModeSel), to: InitMode.self)
            return imp(m, initModeSel, UInt32(w), UInt32(h), 60.0)?.takeUnretainedValue()
        }
        let settings = settingsClass.init()
        // HiDPI (Retina) keeps text readable on the 14.6" tablet: 1480x924 points on 2960x1848 pixels.
        let hiDPI = settings.responds(to: NSSelectorFromString("setHiDPI:"))
        if hiDPI { settings.setValue(NSNumber(value: UInt32(1)), forKey: "hiDPI") }
        let modes = (hiDPI ? [mode(width / 2, height / 2), mode(width, height)] : [mode(width, height)]).compactMap { $0 }
        guard !modes.isEmpty else { return nil }
        settings.setValue(modes, forKey: "modes")
        let apply = NSSelectorFromString("applySettings:")
        guard vd.responds(to: apply) else { return nil }
        // 0.9.3: applySettings: returns BOOL; only report Extend if macOS really brought the display online.
        typealias ApplySettings = @convention(c) (AnyObject, Selector, AnyObject?) -> Bool
        let applied = unsafeBitCast(vd.method(for: apply), to: ApplySettings.self)(vd, apply, settings)
        if !applied { Status.log("extend mode: CGVirtualDisplay applySettings: returned NO; mirroring instead") }
        guard applied,
              let idNum = vd.value(forKey: "displayID") as? NSNumber, idNum.uint32Value != 0 else { return nil }
        // The display can take a moment to come online; wait up to ~2 s.
        var online = CGDisplayIsOnline(idNum.uint32Value) != 0
        var tries = 0
        while !online && tries < 20 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            online = CGDisplayIsOnline(idNum.uint32Value) != 0
            tries += 1
        }
        guard online else {
            Status.log("extend mode: virtual display \(idNum.uint32Value) never came online")
            return nil
        }
        display = vd
        displayID = idNum.uint32Value
        Status.emit(["event": "virtual-display", "id": Int(idNum.uint32Value), "width": width, "height": height])
        return displayID
    }

    static func destroy() { display = nil; displayID = nil }
}

// MARK: Mac audio -> tablet

/// Captures system audio with ScreenCaptureKit (macOS 13+, same Screen Recording permission as the
/// picture) and emits 5 ms PCM16 stereo 48 kHz AudioPacket datagrams. DexCast's own sounds are excluded.
final class HostAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let queue = DispatchQueue(label: "dexcast.host.audio", qos: .userInteractive)
    private var stream: SCStream?
    private let emit: (Data) -> Void
    private var pending = Data()
    private var seq: UInt32 = 0
    static let rate = 48000
    static let channels = 2
    private static let packetFrames = rate / 1000 * AudioPacket.defaultFrameMs

    init(emit: @escaping (Data) -> Void) { self.emit = emit }

    func start(display: SCDisplay) async throws {
        let cfg = SCStreamConfiguration()
        cfg.capturesAudio = true
        cfg.sampleRate = Self.rate
        cfg.channelCount = Self.channels
        cfg.excludesCurrentProcessAudio = true
        // We only want audio: keep the (required) video side tiny and slow.
        cfg.width = 16; cfg.height = 16
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let s = SCStream(filter: filter, configuration: cfg, delegate: self)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try await s.startCapture()
        stream = s
        Status.log("audio capture started (48 kHz stereo)")
    }

    func stop() {
        let s = stream; stream = nil
        s?.stopCapture { _ in }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sb.isValid, let fd = CMSampleBufferGetFormatDescription(sb),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return }
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let ch = Int(asbd.mChannelsPerFrame)
        guard isFloat, asbd.mBitsPerChannel == 32, ch >= 1 else { return }
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &ablSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        guard ablSize > 0 else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl,
            bufferListSize: ablSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, blockBufferOut: &block) == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        func sample(_ frame: Int, _ c: Int) -> Float {
            if nonInterleaved {
                let b = buffers[min(c, buffers.count - 1)]
                guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                return p[frame]
            }
            guard let p = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
            return p[frame * ch + min(c, ch - 1)]
        }
        var out = Data(count: frames * Self.channels * 2)
        out.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            for i in 0..<frames {
                for c in 0..<Self.channels {
                    let v = max(-1, min(1, sample(i, c)))
                    let s = Int16(v * 32767).littleEndian
                    dst.storeBytes(of: s, toByteOffset: (i * Self.channels + c) * 2, as: Int16.self)
                }
            }
        }
        pending.append(out)
        let packetBytes = Self.packetFrames * Self.channels * 2
        if pending.count > packetBytes * 40 { pending.removeFirst(pending.count - packetBytes * 8) }   // fell behind
        while pending.count >= packetBytes {
            let payload = pending.prefix(packetBytes)
            pending.removeFirst(packetBytes)
            let pkt = AudioPacket(channels: UInt8(Self.channels), sampleRate: UInt16(Self.rate), seq: seq,
                                  captureUs: UInt64(max(0, HostClock.nowUs())), payload: Data(payload))
            seq &+= 1
            emit(pkt.encode())
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { Status.log("audio capture stopped: \(error.localizedDescription)") }
}
#endif
