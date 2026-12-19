#if os(macOS)
import Foundation
import AudioToolbox
import CoreAudio
import DexMirrorProtocol

/// Unlike the screen viewer's playback, scene audio is never sent through the default output graph.
/// Each generation opens an output-only AUHAL bound to exactly the selected CoreAudio AudioDeviceID.
final class StrictSceneAudioOutput {
    private struct Choice: Equatable { let id: AudioDeviceID; let uid: String }
    private let lock = NSLock()
    private var choice: Choice?
    private var unit: AudioUnit?
    private var ring: StrictScenePCMRing?
    private var format: (rate: Int, channels: Int)?
    private var jitter = AudioJitterPolicy()

    deinit { closeLocked() }

    /// Configure a target for this generation. This query neither starts nor requests capture.
    @discardableResult
    func select(_ id: AudioDeviceID?, uid: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        closeLocked()
        choice = nil
        guard let id, let uid, Self.isAvailable(id, uid: uid) else { return false }
        choice = Choice(id: id, uid: uid)
        return true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        choice = nil
        closeLocked()
    }

    /// True means a valid PCM packet was accepted into the exact chosen device's queue.
    /// It does not attest that the device consumed the packet or that a meeting app heard it.
    func enqueue(_ p: AudioPacket) -> Bool {
        guard let cfg = DexExplicitAudioPolicy.format(of: p) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let choice else { return false }
        if let format {
            // Do not reopen the endpoint on a different or delayed packet format.
            guard format.rate == cfg.rate, format.channels == cfg.channels else { return false }
        } else {
            guard Self.isAvailable(choice.id, uid: choice.uid),
                  openLocked(choice, rate: cfg.rate, channels: cfg.channels) else {
                revokeLocked()
                return false
            }
        }
        guard let unit, let ring, Self.bound(unit, to: choice) else {
            revokeLocked()
            return false
        }
        guard jitter.decide(seq: p.seq, queuedMs: ring.queuedMilliseconds) != .drop else { return false }
        return ring.enqueue(p.payload)
    }

    private func revokeLocked() {
        choice = nil
        closeLocked()
    }

    private func closeLocked() {
        let oldRing = ring
        oldRing?.invalidate()
        if let unit {
            _ = AudioOutputUnitStop(unit)
            _ = AudioUnitUninitialize(unit)
            _ = AudioComponentInstanceDispose(unit)
        }
        // The AUHAL callback has an unretained ring pointer until disposal finishes.
        withExtendedLifetime(oldRing) {}
        unit = nil
        ring = nil
        format = nil
        jitter = AudioJitterPolicy()
    }

    private func openLocked(_ target: Choice, rate: Int, channels: Int) -> Bool {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput, componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else { return false }
        var instance: AudioUnit?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let instance else { return false }
        let newRing = StrictScenePCMRing(rate: rate, channels: channels)
        var committed = false
        defer {
            if !committed {
                newRing.invalidate()
                _ = AudioOutputUnitStop(instance)
                _ = AudioUnitUninitialize(instance)
                _ = AudioComponentInstanceDispose(instance)
                withExtendedLifetime(newRing) {}
            }
        }
        var output: UInt32 = 1
        var input: UInt32 = 0
        var device = target.id
        guard AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                  &output, UInt32(MemoryLayout<UInt32>.size)) == noErr,
              AudioUnitSetProperty(instance, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                  &input, UInt32(MemoryLayout<UInt32>.size)) == noErr,
              AudioUnitSetProperty(instance, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                  &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr,
              Self.bound(instance, to: target) else { return false }

        let stride = UInt32(channels * 2)
        var pcm = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        guard AudioUnitSetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                  &pcm, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr else { return false }

        var callback = AURenderCallbackStruct(inputProc: { opaque, _, _, _, nFrames, buffers in
            guard let buffers else { return noErr }
            let receiver = Unmanaged<StrictScenePCMRing>.fromOpaque(opaque).takeUnretainedValue()
            receiver.render(frames: Int(nFrames), to: buffers)
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(newRing).toOpaque())

        // The callback is registered while empty. Start does not admit media until device readback passes.
        guard AudioUnitSetProperty(instance, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                  &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(instance) == noErr,
              Self.bound(instance, to: target),
              AudioOutputUnitStart(instance) == noErr,
              Self.bound(instance, to: target) else { return false }

        unit = instance
        ring = newRing
        format = (rate, channels)
        committed = true
        return true
    }

    private static func isAvailable(_ id: AudioDeviceID, uid expected: String) -> Bool {
        id != kAudioObjectUnknown && !expected.isEmpty && uid(id) == expected && isAlive(id)
    }

    private static func isAlive(_ id: AudioDeviceID) -> Bool {
        guard id != kAudioObjectUnknown else { return false }
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private static func uid(_ id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr,
              let result else { return nil }
        return result.takeRetainedValue() as String
    }

    private static func bound(_ unit: AudioUnit, to expected: Choice) -> Bool {
        var readback: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                      &readback, &size)
        return DexExplicitAudioPolicy.matches(expected: expected.id, uid: expected.uid,
            readback: err == noErr ? readback : nil,
            discoveredUID: err == noErr ? uid(readback) : nil,
            isAlive: err == noErr && isAlive(readback))
    }
}

/// Bounded PCM queue for the HAL callback. The real-time consumer never waits behind producers.
private final class StrictScenePCMRing {
    private let lock = NSLock()
    private let capacity: Int
    private let bytesPerFrame: Int
    private let bytesPerSecond: Int
    private let primeBytes: Int
    private let data: UnsafeMutableRawPointer
    private var read = 0
    private var count = 0
    private var primed = false
    private var enabled = true

    init(rate: Int, channels: Int) {
        let stride = channels * 2
        bytesPerFrame = stride
        bytesPerSecond = rate * stride
        capacity = (rate * 120 / 1000) * stride
        primeBytes = (rate * 40 / 1000) * stride
        data = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    }

    deinit { data.deallocate() }

    var queuedMilliseconds: Double {
        lock.lock(); defer { lock.unlock() }
        return Double(count) * 1000 / Double(bytesPerSecond)
    }

    func enqueue(_ bytes: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard enabled, bytes.count <= capacity - count else { return false }
        return bytes.withUnsafeBytes { raw in
            guard let from = raw.baseAddress else { return false }
            let start = (read + count) % capacity
            let first = min(bytes.count, capacity - start)
            data.advanced(by: start).copyMemory(from: from, byteCount: first)
            if first < bytes.count {
                data.copyMemory(from: from.advanced(by: first), byteCount: bytes.count - first)
            }
            count += bytes.count
            return true
        }
    }

    func invalidate() {
        lock.lock(); defer { lock.unlock() }
        enabled = false
        count = 0
        read = 0
        primed = false
    }

    func render(frames: Int, to output: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        for buffer in buffers {
            if let dst = buffer.mData { memset(dst, 0, Int(buffer.mDataByteSize)) }
        }
        let wanted = frames * bytesPerFrame
        guard buffers.count == 1, wanted > 0, let dst = buffers[0].mData,
              Int(buffers[0].mDataByteSize) >= wanted, lock.try() else { return }
        defer { lock.unlock() }
        guard enabled else { return }
        if count >= max(primeBytes, wanted) { primed = true }
        guard primed else { return }
        let n = min(wanted, count)
        let first = min(n, capacity - read)
        dst.copyMemory(from: data.advanced(by: read), byteCount: first)
        if first < n {
            dst.advanced(by: first).copyMemory(from: data, byteCount: n - first)
        }
        read = (read + n) % capacity
        count -= n
        if n < wanted { primed = false }
    }
}
#endif
