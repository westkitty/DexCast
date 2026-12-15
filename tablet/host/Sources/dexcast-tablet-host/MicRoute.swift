#if os(macOS)
import Foundation
import AudioToolbox
import CoreAudio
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
    private let player = ViewerAudio()

    private init() {
        let d = UserDefaults.standard
        routingValue = MicRouting(source: nil, outputUID: d.string(forKey: "micOutputUID"), outputName: d.string(forKey: "micOutputName"))
        if let uid = routingValue.outputUID, let dev = Self.outputDevices().first(where: { $0.uid == uid }) { player.setOutputDevice(dev.id) }
    }

    var routing: MicRouting { lock.lock(); defer { lock.unlock() }; return routingValue }

    /// Which device's microphone is in use (nil = none). Not remembered across launches: choosing it is deliberate.
    func setSource(_ id: String?) {
        lock.lock(); routingValue.source = id; lastPacketAt = nil; lock.unlock()
        if id == nil { player.stop() }
    }

    func setOutput(_ dev: OutputDevice) {
        lock.lock(); routingValue.outputUID = dev.uid; routingValue.outputName = dev.name; lock.unlock()
        UserDefaults.standard.set(dev.uid, forKey: "micOutputUID")
        UserDefaults.standard.set(dev.name, forKey: "micOutputName")
        player.setOutputDevice(dev.id)
    }

    func setBlocked(privacy: Bool, rehearsal: Bool) {
        lock.lock()
        let changed = routingValue.privacy != privacy || routingValue.rehearsal != rehearsal
        routingValue.privacy = privacy; routingValue.rehearsal = rehearsal
        lock.unlock()
        if changed && (privacy || rehearsal) { player.stop() }   // drop anything already queued at once
    }

    /// Network queue of the device's session.
    func receive(from id: String, _ p: AudioPacket) {
        lock.lock()
        let play = routingValue.shouldPlay(from: id)
        if routingValue.source == id { lastPacketAt = CACurrentMediaTime() }
        lock.unlock()
        if play { player.play(p) }
    }

    func status(sourceName: String?) -> String? {
        lock.lock(); defer { lock.unlock() }
        return routingValue.status(sourceName: sourceName, packetAge: lastPacketAt.map { CACurrentMediaTime() - $0 })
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
