#if os(macOS)
import Foundation
import AudioToolbox
import CoreAudio
import CoreVideo
import QuartzCore
import DexMirrorProtocol

/// Plays one phone's or tablet's microphone into an output device the person picks. A loopback device
/// (e.g. the free BlackHole 2ch) shows up in Zoom, Brave Talk or Jitsi as a microphone, so the device's
/// mic reaches the call. DexCast installs no audio driver itself. Fails closed: Privacy and Rehearsal
/// silence it, and nothing plays until an output is chosen.
final class MicRoute {
    static let shared = MicRoute()
    struct OutputDevice: Equatable { let id: AudioDeviceID; let uid: String; let name: String }

    private let lock = NSLock()
    private var routingValue: MicRouting
    private var lastPacketAt: CFTimeInterval?
    private var lastLevel: (level: DexMicLevel, time: CFTimeInterval)?
    private var clippingUntil: CFTimeInterval = 0
    private var clap: (source: String, probe: DexClapEstimate)?
    private var lastClapPicture: (time: CFTimeInterval, luma: [UInt8])?
    private var lastLocalEnqueueAt: CFTimeInterval?
    private var explicitlyBound = false
    private let player = ViewerAudio(explicitOnly: true)

    private init() {
        let d = UserDefaults.standard
        routingValue = MicRouting(source: nil, outputUID: d.string(forKey: "micOutputUID"), outputName: d.string(forKey: "micOutputName"))

    }

    var routing: MicRouting { lock.lock(); defer { lock.unlock() }; return routingValue }

    /// Which device's microphone is in use (nil = none). Not remembered across launches: choosing it is deliberate.
    func setSource(_ id: String?) {
        lock.lock(); defer { lock.unlock() }
        guard routingValue.source != id else { return }
        routingValue.source = id
        lastPacketAt = nil; lastLevel = nil; clippingUntil = 0
        clap = nil; lastClapPicture = nil
        revokeLocalOutput()
        bindLocalOutput()
    }

    func setOutput(_ dev: OutputDevice) {
        lock.lock(); defer { lock.unlock() }
        routingValue.outputUID = dev.uid; routingValue.outputName = dev.name
        UserDefaults.standard.set(dev.uid, forKey: "micOutputUID")
        UserDefaults.standard.set(dev.name, forKey: "micOutputName")
        revokeLocalOutput()
        bindLocalOutput()
    }

    private func revokeLocalOutput() {
        lastLocalEnqueueAt = nil
        explicitlyBound = false
        player.stop()
    }

    private func bindLocalOutput() {
        guard routingValue.source != nil, !routingValue.privacy, !routingValue.rehearsal,
              let uid = routingValue.outputUID,
              let out = Self.outputDevices().first(where: { $0.uid == uid }) else { return }
        explicitlyBound = player.setExplicitOutput(out.id, uid: uid)
    }

    func setBlocked(privacy: Bool, rehearsal: Bool) {
        lock.lock(); defer { lock.unlock() }
        let changed = routingValue.privacy != privacy || routingValue.rehearsal != rehearsal
        routingValue.privacy = privacy; routingValue.rehearsal = rehearsal
        if !privacy || rehearsal { clap = nil; lastClapPicture = nil }
        if changed && (privacy || rehearsal) {
            lastLevel = nil; clippingUntil = 0
            revokeLocalOutput()
        }
    }

    /// Network queue of the device's session. Serializing the route decision with stop prevents
    /// a packet already in flight from enqueueing after Privacy silenced the player.
    func receive(from id: String, _ p: AudioPacket) {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        guard routingValue.source == id, p.format == AudioPacket.formatPCM16,
              p.sampleRate >= 8000,
              let level = DexMicLevel.read(p.payload, channels: Int(p.channels)) else { return }
        lastPacketAt = now
        if !routingValue.privacy && !routingValue.rehearsal {
            lastLevel = (level, now)
            if level.clips { clippingUntil = now + 1.25 }
        }
        if routingValue.privacy, !routingValue.rehearsal, clap?.source == id {
            clap?.probe.addAudio(at: now, peak: level.peak, rms: level.rms)
        }
        if routingValue.shouldPlay(from: id), explicitlyBound {
            if player.playExplicit(p) { lastLocalEnqueueAt = now }
            else { lastLocalEnqueueAt = nil }
        }
    }

    /// Input only; this does not attest that a call app has selected or received this microphone.
    struct InputMeter { let text: String; let level: Double; let clipping: Bool }

    func inputMeter() -> InputMeter? {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        guard !routingValue.privacy, !routingValue.rehearsal,
              let sample = lastLevel, now - sample.time <= 0.8 else { return nil }
        if now <= clippingUntil {
            return InputMeter(text: "Mic input: clipping · lower the source volume", level: 1, clipping: true)
        }
        let db = Int(sample.level.rmsDBFS.rounded())
        let label = db < -62 ? "Mic input: quiet" : "Mic input: \(db) dBFS · local level"
        return InputMeter(text: label, level: min(1, max(0, (sample.level.peakDBFS + 60) / 60)), clipping: false)
    }

    /// Requires existing Privacy and an already-chosen mic. The UI additionally excludes recording.
    func beginPrivateClap(source id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        guard routingValue.privacy, !routingValue.rehearsal, routingValue.source == id,
              let at = lastPacketAt, now - at <= 0.8, clap == nil else { return false }
        clap = (id, DexClapEstimate(startedAt: now))
        lastClapPicture = nil
        return true
    }

    func cancelPrivateClap() {
        lock.lock(); defer { lock.unlock() }
        clap = nil; lastClapPicture = nil
    }

    /// Video decoder callback. No work unless a private sample is collecting for exactly this source.
    /// Only a 12 by 12 central luminance grid is retained, never a camera frame.
    func observePrivateClapVideo(from id: String, buffer: CVPixelBuffer, decodedAt: CFTimeInterval) {
        lock.lock()
        let key = clap?.probe.startedAt
        let wanted = clap?.source == id && routingValue.privacy && !routingValue.rehearsal
            && decodedAt > (lastClapPicture?.time ?? key ?? .infinity)
            && decodedAt < (key ?? -.infinity) + DexClapEstimate.duration
        lock.unlock()
        guard wanted, let key, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pixels = CVPixelBufferGetBaseAddress(buffer) else { return }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w >= 24, h >= 24 else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = pixels.assumingMemoryBound(to: UInt8.self)
        var luma: [UInt8] = []; luma.reserveCapacity(144)
        for y in 0..<12 {
            let row = (h / 4 + y * h / 24) * stride
            for x in 0..<12 {
                let p = row + 4 * (w / 4 + x * w / 24)
                luma.append(UInt8((29 * Int(bytes[p]) + 150 * Int(bytes[p + 1]) + 77 * Int(bytes[p + 2])) >> 8))
            }
        }
        lock.lock(); defer { lock.unlock() }
        guard clap?.probe.startedAt == key, clap?.source == id,
              routingValue.privacy, !routingValue.rehearsal else { return }
        if let prior = lastClapPicture {
            guard decodedAt > prior.time else { return }
            if decodedAt - prior.time <= 0.17 {
                let delta = zip(prior.luma, luma).reduce(0) { sum, pair in sum + abs(Int(pair.0) - Int(pair.1)) }
                let movement = Double(delta) / Double(255 * luma.count)
                clap?.probe.addVideo(at: decodedAt, motion: movement)
            }
        }
        lastClapPicture = (decodedAt, luma)
    }

    /// Caller polls only in the private operator window; no protocol, logs or disk receive the result.
    func takePrivateClap(now: CFTimeInterval = CACurrentMediaTime()) -> DexClapEstimate.Result? {
        lock.lock(); defer { lock.unlock() }
        guard let answer = clap?.probe.result(now: now) else { return nil }
        clap = nil; lastClapPicture = nil
        return answer
    }

    var privateClapInProgress: Bool {
        lock.lock(); defer { lock.unlock() }
        return clap != nil
    }

    func status(sourceName: String?) -> String? {
        lock.lock(); defer { lock.unlock() }
        let now = CACurrentMediaTime()
        if routingValue.source != nil, let out = routingValue.outputName ?? routingValue.outputUID,
           !routingValue.privacy, !routingValue.rehearsal,
           let at = lastPacketAt, now - at <= MicRouting.staleSeconds,
           !(lastLocalEnqueueAt.map { now - $0 <= MicRouting.staleSeconds } ?? false) {
            return "Input from \(sourceName ?? "the device"); muted to \(out). Select this output again to retry."
        }
        return routingValue.status(sourceName: sourceName, packetAge: lastPacketAt.map { now - $0 })
    }

    // MARK: CoreAudio output devices

    static func outputDevices() -> [OutputDevice] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard outputChannels(id) > 0, let uid = string(id, kAudioDevicePropertyDeviceUID), let name = string(id, kAudioObjectPropertyName) else { return nil }
            return OutputDevice(id: id, uid: uid, name: name)
        }
    }

    private static func outputChannels(_ id: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr, let v = value else { return nil }
        return v.takeRetainedValue() as String
    }
}
#endif
