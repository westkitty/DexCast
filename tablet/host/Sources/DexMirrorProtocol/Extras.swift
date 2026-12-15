import Foundation

// Protocol 1.3 (DexCast v4): audio packets, quality presets, status light, file transfer,
// keyboard shortcuts, live-drag pacing and auto-connect. Pure Foundation so it is tested on Linux.

public enum Proto13 {
    /// Sent in hello.proto by v4 peers. Older peers send 1 or 2 and keep working.
    public static let helloProto = 3
    /// Feature names exchanged in hello.features / welcome.features.
    public static let features = ["audio", "clipboard", "files", "quality", "rotation", "keys2", "livedrag", "stats"]
}

// MARK: Audio

/// One audio datagram ("DA" magic). Travels on the same UDP socket (or USB TCP stream) as
/// video; receivers route packets by their first two bytes. 20-byte big-endian header.
public struct AudioPacket: Equatable {
    public static let magic: UInt16 = 0x4441          // "DA"
    public static let version: UInt8 = 1
    public static let headerSize = 20
    public static let formatPCM16: UInt8 = 1           // signed 16-bit little-endian, interleaved
    /// 5 ms of 48 kHz stereo PCM16 = 960 bytes, so a packet fits one Ethernet frame.
    public static let defaultFrameMs = 5

    public var format: UInt8
    public var channels: UInt8
    public var sampleRate: UInt16
    public var seq: UInt32
    public var captureUs: UInt64
    public var payload: Data

    public init(format: UInt8 = AudioPacket.formatPCM16, channels: UInt8 = 2, sampleRate: UInt16 = 48000,
                seq: UInt32, captureUs: UInt64, payload: Data) {
        self.format = format; self.channels = channels; self.sampleRate = sampleRate
        self.seq = seq; self.captureUs = captureUs; self.payload = payload
    }

    public func encode() -> Data {
        var d = Data(capacity: Self.headerSize + payload.count)
        d.appendBE(Self.magic)
        d.append(Self.version)
        d.append(format)
        d.append(channels)
        d.append(0)
        d.appendBE(sampleRate)
        d.appendBE(seq)
        d.appendBE(captureUs)
        d.append(payload)
        return d
    }

    public static func isAudio(_ d: Data) -> Bool {
        d.count >= 2 && d[d.startIndex] == 0x44 && d[d.startIndex + 1] == 0x41
    }

    public static func decode(_ d: Data) -> AudioPacket? {
        guard d.count >= headerSize else { return nil }
        let b = [UInt8](d.prefix(headerSize))
        guard b[0] == 0x44, b[1] == 0x41, b[2] == version else { return nil }
        func be(_ o: Int, _ n: Int) -> UInt64 { (0..<n).reduce(UInt64(0)) { $0 << 8 | UInt64(b[o + $1]) } }
        let ch = b[4]
        guard ch >= 1, ch <= 8 else { return nil }
        return AudioPacket(format: b[3], channels: ch, sampleRate: UInt16(be(6, 2)), seq: UInt32(be(8, 4)),
                           captureUs: be(12, 8), payload: Data(d.dropFirst(headerSize)))
    }

    /// Float samples (-1...1) to interleaved PCM16 little-endian.
    public static func pcm16(fromFloat samples: [Float]) -> Data {
        var d = Data(capacity: samples.count * 2)
        for s in samples {
            let v = Int16(max(-32768, min(32767, (s * 32767).rounded())))
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF)); d.append(UInt8(u >> 8))
        }
        return d
    }

    /// Interleaved PCM16 little-endian to Float samples.
    public static func floats(fromPCM16 d: Data) -> [Float] {
        let b = [UInt8](d)
        var out = [Float](); out.reserveCapacity(b.count / 2)
        var i = 0
        while i + 1 < b.count {
            let v = Int16(bitPattern: UInt16(b[i]) | UInt16(b[i + 1]) << 8)
            out.append(Float(v) / 32768)
            i += 2
        }
        return out
    }
}

/// Playout policy: keep a small cushion against Wi-Fi jitter, but never let audio drift behind
/// the picture. Packets older than the newest played one are dropped.
public struct AudioJitterPolicy {
    public var targetMs: Double
    public var maxMs: Double
    public init(targetMs: Double = 40, maxMs: Double = 120) { self.targetMs = targetMs; self.maxMs = maxMs }
    public enum Action: Equatable { case play, drop, waitForCushion }
    private var lastSeq: UInt32?
    private var primed = false

    /// `queuedMs` is how much audio is already scheduled for playback.
    public mutating func decide(seq: UInt32, queuedMs: Double) -> Action {
        if let l = lastSeq, !(seq != l && (seq &- l) < 0x8000_0000) { return .drop }   // old or duplicate
        lastSeq = seq
        if queuedMs > maxMs { primed = false; return .drop }                           // fell behind: shed
        if !primed {
            if queuedMs + Double(AudioPacket.defaultFrameMs) >= targetMs { primed = true }
            return .play   // schedule now; the player starts when the cushion is reached
        }
        return .play
    }
    public var isPrimed: Bool { primed }
}

// MARK: Quality

/// "Sharper ↔ Faster" slider. Three stops; the receiver of `quality` applies what it can.
public enum QualityPreset: String, CaseIterable, Codable {
    case sharp, balanced, fast

    /// Fraction of the native size the sender encodes at.
    public var scale: Double { switch self { case .sharp: return 1.0; case .balanced: return 1.0; case .fast: return 0.67 } }
    public var fps: Int { switch self { case .sharp: return 60; case .balanced: return 60; case .fast: return 60 } }
    /// Bitrate for one stream in bits/s.
    public var bitrate: Int { switch self { case .sharp: return 40_000_000; case .balanced: return 20_000_000; case .fast: return 10_000_000 } }
    /// Seconds between forced keyframes. Shorter heals faster after loss.
    public var gopSeconds: Double { switch self { case .sharp: return 2; case .balanced: return 2; case .fast: return 1 } }
    public var label: String { switch self { case .sharp: return "Sharper"; case .balanced: return "Balanced"; case .fast: return "Faster" } }

    /// Slider position 0...1 (0 = sharper) to a preset.
    public static func fromSlider(_ v: Double) -> QualityPreset {
        if v < 1.0 / 3 { return .sharp }
        if v < 2.0 / 3 { return .balanced }
        return .fast
    }
    public var sliderValue: Double { switch self { case .sharp: return 0; case .balanced: return 0.5; case .fast: return 1 } }
}

// MARK: Status light

public enum StatusLight: String, Equatable {
    case green, yellow, red, off

    /// fps: frames shown per second; latencyMs: best estimate of one-way delay (or RTT if that's
    /// all we have); lossPct: frames lost / frames expected over the last second.
    public static func grade(fps: Double, latencyMs: Double?, lossPct: Double, connected: Bool = true) -> StatusLight {
        guard connected else { return .off }
        let lat = latencyMs ?? 0
        if fps < 10 || lat > 150 || lossPct > 10 { return .red }
        if fps < 40 || lat > 60 || lossPct > 2 { return .yellow }
        return .green
    }

    public static func summary(fps: Double, latencyMs: Double?, lossPct: Double) -> String {
        let lat = latencyMs.map { String(format: "%.0f ms", $0) } ?? "– ms"
        return String(format: "%.0f fps · ", fps) + lat + String(format: " · %.1f%% loss", lossPct)
    }
}

/// Counts frames delivered/lost per window to give a loss percentage.
public struct LossMeter {
    private var lastLost = 0
    private var delivered = 0
    public init() {}
    public mutating func delivered(_ n: Int = 1) { delivered += n }
    /// `totalLost` is the receiver's running lost-frame counter. Returns loss % since the last call.
    public mutating func take(totalLost: Int) -> Double {
        let lost = max(0, totalLost - lastLost)
        lastLost = totalLost
        let d = delivered
        delivered = 0
        let expected = d + lost
        return expected == 0 ? 0 : Double(lost) * 100 / Double(expected)
    }
}

/// NTP-style midpoint offset from ping/pong; the lowest-RTT sample of the window wins.
public struct ClockOffset {
    private var samples: [(rtt: Int64, offset: Int64)] = []
    public let window: Int
    public init(window: Int = 16) { self.window = window }
    /// offset = peerClock - localClock
    public mutating func add(localSendUs: Int64, peerUs: Int64, localRecvUs: Int64) {
        let rtt = localRecvUs - localSendUs
        guard rtt >= 0 else { return }
        samples.append((rtt, peerUs - (localSendUs + localRecvUs) / 2))
        if samples.count > window { samples.removeFirst(samples.count - window) }
    }
    public var offsetUs: Int64? { samples.min { $0.rtt < $1.rtt }?.offset }
    public var lastRttUs: Int64? { samples.last?.rtt }
    /// One-way delay of a frame captured at `peerCaptureUs` (peer clock) that arrived at `localArrivalUs`.
    public func oneWayUs(peerCaptureUs: Int64, localArrivalUs: Int64) -> Int64? {
        guard let o = offsetUs else { return nil }
        return localArrivalUs + o - peerCaptureUs
    }
}

// MARK: File transfer

public enum FileTransfer {
    public static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024   // 2 GB
    /// Raw bytes per file-chunk message (base64 makes it ~43 KB, under the 64 KB control limit).
    public static let chunkBytes = 32 * 1024
    public static let folderName = "DexCast"

    /// Keeps a plain file name: no folders, no hidden-file dot, no control characters.
    public static func sanitizeName(_ raw: String) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/")
        if let last = name.split(separator: "/").last { name = String(last) } else { name = "" }
        name = String(name.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && !":*?\"<>|".unicodeScalars.contains($0) }.map(Character.init))
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "file" }
        if name.utf8.count > 200 {
            let ext = (name as NSString).pathExtension
            let base = String((name as NSString).deletingPathExtension.prefix(150))
            name = ext.isEmpty ? base : base + "." + String(ext.prefix(16))
        }
        return name
    }

    /// "photo.jpg" taken -> "photo (2).jpg", "photo (3).jpg", ...
    public static func uniqueName(_ name: String, exists: (String) -> Bool) -> String {
        guard exists(name) else { return name }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        for i in 2...9999 {
            let candidate = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"
            if !exists(candidate) { return candidate }
        }
        return "\(base)-\(UUID().uuidString)" + (ext.isEmpty ? "" : ".\(ext)")
    }

    public static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" }
    }

    public static func isValidSHA256Hex(_ s: String) -> Bool {
        s.count == 64 && s.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
}

/// Receiving side of one transfer: checks order, size and the SHA-256 at the end.
public final class FileReceiver {
    public enum Failure: Error, Equatable { case badId, tooLarge, badChecksumFormat, outOfOrder, overflow, checksumMismatch, notStarted }
    public let id: String
    public let name: String
    public let size: Int64
    public let sha256: String
    public private(set) var received: Int64 = 0
    private var hasher = SHA256()

    public init(id: String, name: String, size: Int64, sha256: String, limit: Int64 = FileTransfer.maxBytes) throws {
        guard FileTransfer.isValidId(id) else { throw Failure.badId }
        guard size >= 0, size <= limit else { throw Failure.tooLarge }
        let lower = sha256.lowercased()
        guard FileTransfer.isValidSHA256Hex(lower) else { throw Failure.badChecksumFormat }
        self.id = id; self.name = FileTransfer.sanitizeName(name); self.size = size; self.sha256 = lower
    }

    /// Returns the bytes to append to the file.
    public func chunk(offset: Int64, data: Data) throws -> Data {
        guard offset == received else { throw Failure.outOfOrder }
        guard received + Int64(data.count) <= size else { throw Failure.overflow }
        hasher.update(data)
        received += Int64(data.count)
        return data
    }

    public func finish() throws {
        guard received == size else { throw Failure.outOfOrder }
        guard hasher.finalizeHex() == sha256 else { throw Failure.checksumMismatch }
    }

    public var progress: Double { size == 0 ? 1 : Double(received) / Double(size) }
}

/// Minimal SHA-256 (FIPS 180-4) so the protocol module needs no CryptoKit (Linux CI).
public struct SHA256 {
    private var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var buffer = [UInt8]()
    private var length: UInt64 = 0
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

    public init() {}

    public mutating func update(_ data: Data) {
        length &+= UInt64(data.count)
        buffer.append(contentsOf: data)
        var off = 0
        while buffer.count - off >= 64 {
            block(buffer, off)
            off += 64
        }
        if off > 0 { buffer.removeFirst(off) }
    }

    private mutating func block(_ b: [UInt8], _ o: Int) {
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 {
            w[i] = UInt32(b[o + i * 4]) << 24 | UInt32(b[o + i * 4 + 1]) << 16 | UInt32(b[o + i * 4 + 2]) << 8 | UInt32(b[o + i * 4 + 3])
        }
        func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h[0], bb = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for i in 0..<64 {
            let S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ S1 &+ ch &+ Self.k[i] &+ w[i]
            let S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & bb) ^ (a & c) ^ (bb & c)
            let t2 = S0 &+ maj
            hh = g; g = f; f = e; e = d &+ t1; d = c; c = bb; bb = a; a = t1 &+ t2
        }
        h[0] &+= a; h[1] &+= bb; h[2] &+= c; h[3] &+= d; h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }

    public mutating func finalizeHex() -> String {
        let bitLen = length &* 8
        var tail = buffer
        tail.append(0x80)
        while tail.count % 64 != 56 { tail.append(0) }
        for i in (0..<8).reversed() { tail.append(UInt8((bitLen >> (UInt64(i) * 8)) & 0xFF)) }
        var off = 0
        while off < tail.count { block(tail, off); off += 64 }
        buffer = []
        return h.map { String(format: "%08x", $0) }.joined()
    }

    public static func hex(_ data: Data) -> String { var s = SHA256(); s.update(data); return s.finalizeHex() }
}

// MARK: Keyboard

/// Maps a Mac key press to a tablet `key` name. keyCode is the macOS virtual key code.
public enum KeyMap {
    public static let keys: Set<String> = [
        "backspace", "enter", "back", "home", "recents",
        // 1.3
        "delete", "tab", "left", "right", "up", "down", "lineStart", "lineEnd",
        "shiftLeft", "shiftRight", "selectAll", "copy", "cut", "paste", "notifications", "quickSettings", "lock", "screenshot",
    ]

    public static func key(keyCode: UInt16, command: Bool, shift: Bool, option: Bool, control: Bool, characters: String?) -> String? {
        let ch = (characters ?? "").lowercased()
        if command {
            if shift {
                switch ch {
                case "h": return "home"
                case "r": return "recents"
                case "n": return "notifications"
                case "s": return "screenshot"
                default: break
                }
                if ch == "q" { return "quickSettings" }
            }
            switch ch {
            case "a": return "selectAll"
            case "c": return "copy"
            case "x": return "cut"
            case "v": return "paste"
            case "[": return "back"
            default: break
            }
            switch keyCode {
            case 123: return "lineStart"
            case 124: return "lineEnd"
            case 51: return nil      // ⌘⌫ not mapped
            default: return nil
            }
        }
        switch keyCode {
        case 51: return "backspace"
        case 117: return "delete"
        case 36, 76: return "enter"
        case 53: return "back"
        case 48: return "tab"
        case 123: return shift ? "shiftLeft" : "left"
        case 124: return shift ? "shiftRight" : "right"
        case 125: return "down"
        case 126: return "up"
        case 115: return "lineStart"   // Home
        case 119: return "lineEnd"     // End
        default: return nil
        }
    }
}

// MARK: Auto-connect

/// Decides when the DexCast app should open the viewer by itself.
public struct AutoConnectPolicy {
    public private(set) var suppressedUntilGone = false
    public init() {}

    /// The user pressed Stop: don't reopen until the tablet stops sharing and starts again.
    public mutating func userStopped() { suppressedUntilGone = true }

    /// Call with the current Bonjour results. Returns true when the viewer should start now.
    public mutating func shouldConnect(enabled: Bool, paired: Bool, viewerRunning: Bool,
                                       visibleNames: [String], trustedName: String?) -> Bool {
        let present = Self.matches(visibleNames: visibleNames, trustedName: trustedName)
        if !present { suppressedUntilGone = false; return false }
        return enabled && paired && !viewerRunning && !suppressedUntilGone
    }

    public static func matches(visibleNames: [String], trustedName: String?) -> Bool {
        guard let t = trustedName, !t.isEmpty else { return visibleNames.count == 1 }
        return visibleNames.contains { $0 == t || $0.contains(t) || t.contains($0) }
    }
}
