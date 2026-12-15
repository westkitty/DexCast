import Foundation

/// Rebuilds frames from datagrams, repairing one lost fragment per FEC group.
/// Low-latency policy: a frame is delivered as soon as it is complete; any older
/// incomplete frame is abandoned the moment a newer frame completes, and the
/// caller is told to wait for (and request) a keyframe, because decoding P-frames
/// on top of a missing reference would smear the picture.
public final class Reassembler {
    public struct Frame: Equatable {
        public let stream: UInt8
        public let frameSeq: UInt32
        public let keyframe: Bool
        public let hasParameterSets: Bool
        public let captureUs: UInt64
        public let encodeUs: UInt32
        public let data: Data
        public let recoveredFragments: Int
    }

    public enum Event: Equatable {
        case frame(Frame)
        /// Frames were lost; drop P-frames until a keyframe and ask the host for one.
        case needKeyframe(stream: UInt8)
    }

    private final class Pending {
        let header: PacketHeader
        var fragments: [[UInt8]?]
        var parity: [Int: [UInt8]] = [:]
        var received = 0
        var recovered = 0
        init(_ h: PacketHeader) {
            header = h
            fragments = Array(repeating: nil, count: Int(h.dataCount))
        }
    }

    static let maxPending = 8
    public let stream: UInt8
    private var pending: [UInt32: Pending] = [:]
    private var lastDelivered: UInt32?
    private var waitingForKeyframe = true
    public private(set) var framesLost = 0
    public private(set) var fragmentsRecovered = 0

    public init(stream: UInt8) { self.stream = stream }

    public func reset() {
        pending.removeAll()
        lastDelivered = nil
        waitingForKeyframe = true
    }

    /// Serial-number comparison so the 32-bit frame counter can wrap.
    static func newer(_ a: UInt32, than b: UInt32) -> Bool { a != b && (a &- b) < 0x8000_0000 }

    public func push(_ packet: Data) -> [Event] {
        guard let h = try? PacketHeader.decode(packet), h.stream == stream, h.dataCount > 0 else { return [] }
        if let last = lastDelivered, !Reassembler.newer(h.frameSeq, than: last) { return [] }
        let p: Pending
        if let existing = pending[h.frameSeq] { p = existing } else {
            p = Pending(h)
            pending[h.frameSeq] = p
            // Bound memory: never track more than a handful of in-flight frames.
            if pending.count > Reassembler.maxPending,
               let oldest = pending.keys.min(by: { Reassembler.newer($1, than: $0) }) {
                pending.removeValue(forKey: oldest)
            }
        }
        let payload = [UInt8](packet.dropFirst(PacketHeader.size))
        if h.flags.contains(.parity) {
            p.parity[Int(h.index)] = payload
        } else {
            let i = Int(h.index)
            guard i < p.fragments.count, p.fragments[i] == nil else { return [] }
            p.fragments[i] = payload
            p.received += 1
        }
        repair(p)
        guard p.received == p.fragments.count else { return [] }
        return complete(p)
    }

    private func expectedLength(_ h: PacketHeader, _ i: Int) -> Int {
        let fs = Int(h.fragSize)
        return i < Int(h.dataCount) - 1 ? fs : Int(h.frameLen) - (Int(h.dataCount) - 1) * fs
    }

    private func repair(_ p: Pending) {
        let k = Int(p.header.fecGroup)
        guard k > 0 else { return }
        for (g, par) in p.parity {
            let lo = g * k, hi = min(lo + k, p.fragments.count)
            guard lo < hi else { continue }
            let missing = (lo..<hi).filter { p.fragments[$0] == nil }
            guard missing.count == 1, let m = missing.first else { continue }
            var acc = par
            for j in lo..<hi where j != m { XOR.accumulate(&acc, p.fragments[j]!) }
            let len = expectedLength(p.header, m)
            guard len >= 0, len <= acc.count else { continue }
            p.fragments[m] = Array(acc.prefix(len))
            p.received += 1
            p.recovered += 1
        }
    }

    private func complete(_ p: Pending) -> [Event] {
        let h = p.header
        var events: [Event] = []
        // Abandon anything older that never completed.
        let older = pending.keys.filter { !Reassembler.newer($0, than: h.frameSeq) && $0 != h.frameSeq }
        var lost = older.count
        if let last = lastDelivered, h.frameSeq &- last > 1 {
            lost = max(lost, Int(h.frameSeq &- last) - 1)
        }
        for k in older { pending.removeValue(forKey: k) }
        pending.removeValue(forKey: h.frameSeq)
        lastDelivered = h.frameSeq
        fragmentsRecovered += p.recovered
        if lost > 0 {
            framesLost += lost
            if !h.flags.contains(.keyframe) {
                waitingForKeyframe = true
            }
        }
        if waitingForKeyframe && !h.flags.contains(.keyframe) {
            events.append(.needKeyframe(stream: stream))
            return events
        }
        waitingForKeyframe = false
        var data = Data(capacity: Int(h.frameLen))
        for f in p.fragments { data.append(contentsOf: f!) }
        events.append(.frame(Frame(stream: h.stream, frameSeq: h.frameSeq, keyframe: h.flags.contains(.keyframe),
                                   hasParameterSets: h.flags.contains(.parameterSets), captureUs: h.captureUs,
                                   encodeUs: h.encodeUs, data: data, recoveredFragments: p.recovered)))
        return events
    }
}
