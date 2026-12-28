import Foundation

/// Reverse direction ("Tablet -> Mac", protocol 1.1): the tablet runs the server and sends
/// video; the Mac connects, views it and sends input. Same packets, FEC and control framing.
public enum ShareDefaults {
    public static let controlPort: UInt16 = 47110
    public static let udpPort: UInt16 = 47112
    public static let serviceType = "_dexshare._tcp"
}

/// Maps a point in the viewer window to 0...1 coordinates of the tablet screen, accounting for
/// the letterbox bars an aspect-fit video leaves. `point` uses a top-left origin.
public enum VideoFit {
    public struct Rect: Equatable {
        public var x, y, width, height: Double
        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x; self.y = y; self.width = width; self.height = height
        }
    }

    public static func contentRect(viewWidth: Double, viewHeight: Double, videoWidth: Double, videoHeight: Double) -> Rect {
        guard viewWidth > 0, viewHeight > 0, videoWidth > 0, videoHeight > 0 else {
            return Rect(x: 0, y: 0, width: max(viewWidth, 0), height: max(viewHeight, 0))
        }
        let scale = min(viewWidth / videoWidth, viewHeight / videoHeight)
        let w = videoWidth * scale, h = videoHeight * scale
        return Rect(x: (viewWidth - w) / 2, y: (viewHeight - h) / 2, width: w, height: h)
    }

    /// Returns nil when the point is on a letterbox bar, unless `clamp` is set (used while
    /// dragging so a drag that leaves the picture still ends at the edge).
    public static func normalize(x: Double, y: Double, viewWidth: Double, viewHeight: Double,
                                 videoWidth: Double, videoHeight: Double, clamp: Bool = false) -> (x: Double, y: Double)? {
        let r = contentRect(viewWidth: viewWidth, viewHeight: viewHeight, videoWidth: videoWidth, videoHeight: videoHeight)
        guard r.width > 0, r.height > 0 else { return nil }
        let nx = (x - r.x) / r.width, ny = (y - r.y) / r.height
        if clamp { return (min(max(nx, 0), 1), min(max(ny, 0), 1)) }
        // A point exactly on the far edge can land a rounding error outside 0...1: still the device.
        let e = 1e-9
        guard (-e...1 + e).contains(nx), (-e...1 + e).contains(ny) else { return nil }
        return (min(max(nx, 0), 1), min(max(ny, 0), 1))
    }
}

/// Sums scroll-wheel/trackpad deltas so the tablet gets one swipe per flush instead of
/// one per event. Deltas are finger movement in screen fractions.
public struct ScrollAccumulator {
    public private(set) var dx = 0.0, dy = 0.0
    public private(set) var x = 0.5, y = 0.5
    public init() {}
    public mutating func add(x: Double, y: Double, dx: Double, dy: Double) {
        self.x = x; self.y = y; self.dx += dx; self.dy += dy
    }
    /// Returns the pending scroll (clamped to one screen per flush) and clears it.
    public mutating func flush(minimum: Double = 0.002) -> ControlMessage? {
        defer { dx = 0; dy = 0 }
        guard abs(dx) >= minimum || abs(dy) >= minimum else { return nil }
        return .scroll(x: x, y: y, dx: min(max(dx, -1), 1), dy: min(max(dy, -1), 1))
    }
}

public enum VideoCodecKind: String { case hevc, h264 }

extension AnnexB {
    /// Splits an Annex B stream (3- or 4-byte start codes) into NAL units without start codes.
    public static func splitNALs(_ data: Data) -> [Data] {
        let b = [UInt8](data)
        var starts: [(code: Int, payload: Int)] = []
        var i = 0
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                let code = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                starts.append((code, i + 3))
                i += 3
            } else { i += 1 }
        }
        var out: [Data] = []
        for (n, s) in starts.enumerated() {
            var end = n + 1 < starts.count ? starts[n + 1].code : b.count
            while end > s.payload && b[end - 1] == 0 && n + 1 < starts.count { end -= 1 }  // trailing zeros
            if end > s.payload { out.append(Data(b[s.payload..<end])) }
        }
        return out
    }

    /// Each NAL prefixed by a 4-byte big-endian length (the AVCC/HVCC layout VideoToolbox wants).
    public static func lengthPrefixed(_ nals: [Data]) -> Data {
        var d = Data(capacity: nals.reduce(0) { $0 + $1.count + 4 })
        for n in nals { d.appendBE(UInt32(n.count)); d.append(n) }
        return d
    }

    public static func nalType(_ nal: Data, codec: VideoCodecKind) -> Int {
        guard let first = nal.first else { return -1 }
        return codec == .hevc ? Int((first >> 1) & 0x3F) : Int(first & 0x1F)
    }

    /// VPS/SPS/PPS for HEVC (32/33/34) or SPS/PPS for H.264 (7/8).
    public static func isParameterSet(_ nal: Data, codec: VideoCodecKind) -> Bool {
        let t = nalType(nal, codec: codec)
        return codec == .hevc ? (32...34).contains(t) : (t == 7 || t == 8)
    }
}


/// Pure decisions for the Tablet → Mac viewer. Kept here so they can be tested on Linux.
public enum ViewerPolicy {
    public enum AfterDisconnect: Equatable {
        case reconnect
        case stop
        case fallback(ip: String)
    }

    /// After the control connection drops: never retry a pairing reject (that would burn
    /// through the tablet's 5-try lockout); otherwise reconnect, unless a remembered IP
    /// can replace a Bonjour name that failed to resolve.
    public static func afterDisconnect(pairingRejected: Bool, bonjourEndpoint: Bool, lastKnownIP: String?) -> AfterDisconnect {
        if pairingRejected { return .stop }
        if bonjourEndpoint, let ip = lastKnownIP, !ip.isEmpty { return .fallback(ip: ip) }
        return .reconnect
    }

    /// When Bonjour yields no result after the browse timeout, use the last IP if we have one.
    public static func afterBrowseTimeout(lastKnownIP: String?) -> AfterDisconnect {
        if let ip = lastKnownIP, !ip.isEmpty { return .fallback(ip: ip) }
        return .stop
    }

    /// Prefer a typed address, then the last IP that actually connected.
    public static func hostArgument(typed: String, lastKnownIP: String?) -> String? {
        let t = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let last = (lastKnownIP ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return last.isEmpty ? nil : last
    }
}

/// DexCast Direct: deterministic retry and credential state for a single native viewer session.
public struct DirectReconnect {
    public private(set) var failures = 0
    public private(set) var code: String
    public private(set) var trust: String
    public init(code: String, trust: String) {
        self.trust = trust
        self.code = trust.isEmpty ? code : ""
    }

    /// An accepted welcome upgrades this process immediately, not just the next launch.
    public mutating func accepted(token: String?) {
        if let token, DeviceToken.isWellFormed(token) {
            trust = token
            code = ""
        }
    }

    /// Only useful video (not merely a TCP socket) resets recovery backoff.
    public mutating func receivedFrame() { failures = 0 }
    public mutating func nextDelay() -> Double {
        let delays: [Double] = [1, 2, 4, 8, 15, 30]
        let delay = delays[min(failures, delays.count - 1)]
        failures = min(failures + 1, delays.count - 1)
        return delay
    }

    /// Multiple services of the same model are not interchangeable. Prefer an exact name;
    /// permit a collision-renamed legacy device only when there is exactly one candidate.
    public static func serviceIndex(names: [String], wanted: String) -> Int? {
        if wanted.isEmpty { return names.count == 1 ? 0 : nil }
        let matching = names.indices.filter {
            DeviceKey.model(fromBonjour: names[$0]).caseInsensitiveCompare(DeviceKey.model(fromBonjour: wanted)) == .orderedSame
        }
        // Legacy model-based trust cannot distinguish two devices of the same model.
        return matching.count == 1 ? matching[0] : nil
    }
}

/// Protocol 1.2 long-lived device token (32 random bytes, lowercase hex).
public enum DeviceToken {
    public static let hexCount = 64

    public static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        #if canImport(Security)
        // Use SystemRandom on every platform; Security is macOS-only in this package's Linux CI.
        #endif
        var g = SystemRandomNumberGenerator()
        for i in 0..<bytes.count { bytes[i] = UInt8.random(in: 0...255, using: &g) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func isWellFormed(_ t: String) -> Bool {
        t.count == hexCount && t.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    public static func equals(_ a: String?, _ b: String?) -> Bool {
        PairingGate.constantTimeEquals(a ?? "", b ?? "") && isWellFormed(a ?? "") && isWellFormed(b ?? "")
    }
}

/// One trusted Mac (or tablet, depending on who stores it). In-memory; persistence is separate.
public final class DeviceTrust {
    public private(set) var tokens: [String]
    public var token: String? { tokens.last }
    private let capacity: Int

    public init(token: String? = nil, previous: [String] = [], capacity: Int = 1) {
        self.capacity = max(1, capacity)
        let saved = previous + [token].compactMap { $0 }
        tokens = Array(saved.filter(DeviceToken.isWellFormed).suffix(self.capacity))
    }

    public enum HelloResult: Equatable {
        case accepted(token: String, issuedNew: Bool)
        case rejected
        case lockedOut
        case unknownDevice
    }

    /// `gate` is only consulted when no valid device token is presented (first pairing or re-pair).
    public func accept(deviceToken: String?, pairCode: String?, gate: PairingGate, now: Double) -> HelloResult {
        if let t = deviceToken, !t.isEmpty {
            if let known = tokens.first(where: { DeviceToken.equals(t, $0) }) { return .accepted(token: known, issuedNew: false) }
            // Unknown token: fall through to the pairing code if one was also sent (re-pair).
            if pairCode == nil || pairCode?.isEmpty == true { return .unknownDevice }
        }
        switch gate.check(pairCode ?? "", now: now) {
        case .accepted:
            let t = DeviceToken.generate()
            tokens = Array((tokens + [t]).suffix(capacity))
            return .accepted(token: t, issuedNew: true)
        case .rejected: return .rejected
        case .lockedOut: return .lockedOut
        }
    }

    public func forget() { tokens.removeAll() }
}

/// Saved on the Mac so View Tablet works after a relaunch with no code and no IP typed.
public struct TrustedTablet: Equatable, Codable {
    public var token: String
    public var host: String?
    public var bonjour: String?
    public var name: String?
    public var requiresPairing: Bool?
    /// Where the screen share last answered; `cameraPort` is the same for the camera share.
    public var port: UInt16?
    public var cameraPort: UInt16?
    public init(token: String, host: String? = nil, bonjour: String? = nil, name: String? = nil, requiresPairing: Bool? = nil, port: UInt16? = nil, cameraPort: UInt16? = nil) {
        self.port = port; self.cameraPort = cameraPort
        self.token = token; self.host = host; self.bonjour = bonjour; self.name = name
        self.requiresPairing = requiresPairing
    }

    /// The port to try when the network lookup finds nothing, or nil when it could be the other share's.
    public func rememberedPort(camera: Bool) -> UInt16? {
        if camera { return cameraPort }
        if let port, port > 0 { return port }
        return cameraPort == ShareDefaults.controlPort ? nil : ShareDefaults.controlPort
    }
}

public enum ViewerTrustFile {
    /// Override in tests. Default: ~/Library/Application Support/DexCast/viewer-trust.json
    public static var url: URL = defaultURL()

    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".dexcast")
        return base.appendingPathComponent("DexCast/viewer-trust.json", isDirectory: false)
    }

    /// `at`: another trust file (v8: one per Android camera in the Webcam Mixer). nil = the View Tablet file.
    public static func load(at file: URL? = nil) -> TrustedTablet? {
        guard let d = try? Data(contentsOf: file ?? url),
              let t = try? JSONDecoder().decode(TrustedTablet.self, from: d),
              DeviceToken.isWellFormed(t.token) else { return nil }
        return t
    }

    public static func save(_ t: TrustedTablet, at file: URL? = nil) throws {
        guard DeviceToken.isWellFormed(t.token) else { return }
        let target = file ?? url
        let dir = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(t)
        try data.write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    public static func forget() {
        try? FileManager.default.removeItem(at: url)
    }

    /// Merge a newly learned token / address into what's already saved.
    public static func remember(token: String? = nil, host: String? = nil, bonjour: String? = nil, name: String? = nil, at file: URL? = nil) {
        var current = load(at: file)
        let tok = token ?? current?.token
        guard let tok, DeviceToken.isWellFormed(tok) else { return }
        let ip = (host?.isEmpty == false) ? host : current?.host
        let b = (bonjour?.isEmpty == false) ? bonjour : current?.bonjour
        let n = (name?.isEmpty == false) ? name : current?.name
        try? save(TrustedTablet(token: tok, host: ip, bonjour: b, name: n, port: current?.port), at: file)
    }
}


/// What a person typed in the Mac's "Tablet IP" box. Pure so it is unit tested.
/// The tablet's share server is on 47110; 47100-47102 are the Mac's own "Cast to Tablet" ports, so a pasted
/// "10.0.0.5:47100" (the address the tablet's Mac box wants) must not send the viewer to the wrong port.
public enum ViewerHostInput {
    public enum Result: Equatable {
        case automatic
        case host(String, port: UInt16?)
        case ownAddress(String)
        case invalid
    }
    public static let macHostPorts: Set<UInt16> = [47100, 47101, 47102]

    public static func parse(_ raw: String, ownAddresses: Set<String>) -> Result {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return .automatic }
        var host = s
        var port: UInt16?
        if s.hasPrefix("[") {
            guard let end = s.firstIndex(of: "]") else { return .invalid }
            host = String(s[s.index(after: s.startIndex)..<end])
            let rest = s[s.index(after: end)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()) else { return .invalid }
                port = p
            }
        } else if s.filter({ $0 == ":" }).count == 1 {
            let parts = s.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            host = String(parts[0])
            guard let p = UInt16(parts[1]) else { return .invalid }
            port = p
        }
        host = host.trimmingCharacters(in: .whitespaces)
        if host.isEmpty { return .invalid }
        if ownAddresses.contains(host.lowercased()) { return .ownAddress(host) }
        if let p = port, macHostPorts.contains(p) || p == 0 { port = nil }
        return .host(host, port: port)
    }
}
