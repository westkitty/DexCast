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
        guard (0...1).contains(nx), (0...1).contains(ny) else { return nil }
        return (nx, ny)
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
