import Foundation

/// Six-digit pairing codes with a small lockout after repeated wrong guesses.
public final class PairingGate {
    public let code: String
    public let maxFailures: Int
    public let lockoutSeconds: Double
    private var failures = 0
    private var lockedUntil: Double = 0

    public init(code: String? = nil, maxFailures: Int = 5, lockoutSeconds: Double = 30) {
        self.code = code ?? PairingGate.randomCode()
        self.maxFailures = maxFailures
        self.lockoutSeconds = lockoutSeconds
    }

    public static func randomCode() -> String {
        var g = SystemRandomNumberGenerator()
        return String(format: "%06d", Int.random(in: 0..<1_000_000, using: &g))
    }

    public enum Result: Equatable { case accepted, rejected, lockedOut }

    /// `now` is seconds on any monotonic clock (injected for tests).
    public func check(_ attempt: String, now: Double) -> Result {
        if now < lockedUntil { return .lockedOut }
        if PairingGate.constantTimeEquals(attempt, code) {
            failures = 0
            return .accepted
        }
        failures += 1
        if failures >= maxFailures {
            failures = 0
            lockedUntil = now + lockoutSeconds
        }
        return .rejected
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        var diff = UInt8(truncatingIfNeeded: x.count ^ y.count)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            diff |= p ^ q
        }
        return diff == 0
    }
}

/// LAN-only guard: accepts loopback, RFC 1918, link-local and IPv6 ULA/link-local peers.
public enum LANGuard {
    public static func isLocal(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) }   // strip IPv6 zone
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }         // IPv4-mapped
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        if parts.count == 4 {
            let o = parts.compactMap { UInt8($0) }
            guard o.count == 4 else { return false }
            switch (o[0], o[1]) {
            case (10, _), (127, _), (192, 168), (169, 254): return true
            case (172, let b) where (16...31).contains(b): return true
            default: return false
            }
        }
        if h == "::1" { return true }
        if h.hasPrefix("fe8") || h.hasPrefix("fe9") || h.hasPrefix("fea") || h.hasPrefix("feb") { return true }
        if h.hasPrefix("fc") || h.hasPrefix("fd") { return true }
        return false
    }
}

/// Fits a display into the client's maximum size, keeping aspect ratio and even dimensions
/// (4:2:0 video needs even sizes).
public func fitSize(width: Int, height: Int, maxWidth: Int, maxHeight: Int) -> (Int, Int) {
    guard width > 0, height > 0, maxWidth > 0, maxHeight > 0 else { return (0, 0) }
    let scale = min(1.0, min(Double(maxWidth) / Double(width), Double(maxHeight) / Double(height)))
    var w = Int((Double(width) * scale).rounded(.down))
    var h = Int((Double(height) * scale).rounded(.down))
    w -= w % 2
    h -= h % 2
    return (max(w, 2), max(h, 2))
}
