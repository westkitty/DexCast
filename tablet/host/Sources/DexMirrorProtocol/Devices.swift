import Foundation

/// v8.3: one pairing record per Android device ("channel"), keyed by its Bonjour name
/// ("DexCast <MODEL>", from the device itself). The tablet and the phone never share a token, an
/// address or a file, so adding, removing or switching off one can't break the other.
public enum DeviceKey {
    /// Android shares as screenName "<MODEL>" (screen) or "<MODEL> camera" (DexCast → Camera).
    public static func model(fromScreenName s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.lowercased().hasSuffix(" camera") { return String(t.dropLast(7)).trimmingCharacters(in: .whitespaces) }
        return t
    }

    /// "DexCast SM-X910", "DexCast SM-X910 (2)" (Bonjour renamed a clash) or "DexCast SM-X910 camera" -> "SM-X910".
    public static func model(fromBonjour b: String) -> String { model(fromScreenName: withoutClash(b)) }

    /// The one name a device is known by, whichever of its shares was seen: "DexCast <MODEL>".
    public static func canonical(_ bonjour: String) -> String { "DexCast " + model(fromBonjour: bonjour) }

    /// True for a camera share's network or screen name.
    public static func namesCamera(_ bonjour: String) -> Bool { withoutClash(bonjour).lowercased().hasSuffix(" camera") }

    private static func withoutClash(_ b: String) -> String {
        var t = b.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("DexCast ") { t = String(t.dropFirst(8)) }
        if t.hasSuffix(")"), let open = t.range(of: " (", options: .backwards),
           t[open.upperBound..<t.index(before: t.endIndex)].allSatisfy(\.isNumber) {
            t = String(t[..<open.lowerBound])
        }
        return t
    }

    public static func bonjour(forScreenName s: String) -> String { "DexCast " + model(fromScreenName: s) }

    /// Same physical device? Unknown on either side counts as consistent.
    public static func sameDevice(bonjour: String?, screenName: String?) -> Bool {
        guard let b = bonjour, !b.isEmpty, let n = screenName, !n.isEmpty else { return true }
        return model(fromBonjour: b).caseInsensitiveCompare(model(fromScreenName: n)) == .orderedSame
    }

    public static func fileName(_ bonjour: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let cleaned = String(model(fromBonjour: bonjour).map { allowed.contains($0) ? $0 : "_" }.prefix(80))
        return (cleaned.isEmpty ? "device" : cleaned) + ".json"
    }
}

/// Per-device pairing files in <Application Support>/DexCast/devices/. Migrates the old single
/// View Tablet file (viewer-trust.json) and v8.0 camera files once, never deleting them.
public struct DeviceTrustStore {
    public let base: URL
    public init(base: URL = ViewerTrustFile.defaultURL().deletingLastPathComponent()) { self.base = base }

    public var devicesDir: URL { base.appendingPathComponent("devices", isDirectory: true) }
    public func url(for bonjour: String) -> URL { devicesDir.appendingPathComponent(DeviceKey.fileName(bonjour)) }
    var legacyViewer: URL { base.appendingPathComponent("viewer-trust.json") }
    func legacyCamera(_ bonjour: String) -> URL { base.appendingPathComponent(CameraTrust.fileName(forDevice: bonjour)) }

    /// The record for one device (new file first, then the old files if they really belong to it).
    public func load(_ bonjour: String) -> TrustedTablet? {
        if let t = ViewerTrustFile.load(at: url(for: bonjour)) { return t }
        return legacy(bonjour)
    }

    func legacy(_ bonjour: String) -> TrustedTablet? {
        if var t = ViewerTrustFile.load(at: legacyCamera(bonjour)), DeviceKey.sameDevice(bonjour: bonjour, screenName: t.name) {
            t.bonjour = bonjour
            return t
        }
        if var t = ViewerTrustFile.load(at: legacyViewer), Self.trustworthy(t), let b = t.bonjour,
           DeviceKey.model(fromBonjour: b) == DeviceKey.model(fromBonjour: bonjour) {
            t.bonjour = bonjour
            return t
        }
        return nil
    }

    /// The pre-8.3 single file could end up naming one device and pointing at another (the tablet's
    /// name with the phone's Bonjour name). Such a record can't be trusted for either device.
    public static func trustworthy(_ t: TrustedTablet) -> Bool {
        DeviceKey.sameDevice(bonjour: t.bonjour, screenName: t.name)
    }

    public func remember(bonjour: String, token: String? = nil, host: String? = nil, name: String? = nil, port: UInt16? = nil, camera: Bool = false) {
        guard !bonjour.isEmpty else { return }
        let current = load(bonjour)
        guard let tok = token ?? current?.token, DeviceToken.isWellFormed(tok) else { return }
        let ip = (host?.isEmpty == false) ? host : current?.host
        let n = (name?.isEmpty == false) ? name : current?.name
        // Screen and camera are two shares on two ports. A port now used by one can't still belong to the other.
        var screenPort = current?.port, cameraPort = current?.cameraPort
        if let port {
            if camera { cameraPort = port; if screenPort == port { screenPort = nil } }
            else { screenPort = port; if cameraPort == port { cameraPort = nil } }
        }
        try? ViewerTrustFile.save(TrustedTablet(token: tok, host: ip, bonjour: bonjour, name: n, port: screenPort, cameraPort: cameraPort),
                                  at: url(for: bonjour))
    }

    /// Keep the address and suppress migration of the same rejected legacy record.
    public func markPairingRequired(_ bonjour: String, rejectedToken: String) {
        guard var saved = load(bonjour), saved.token == rejectedToken else { return }
        saved.requiresPairing = true
        try? ViewerTrustFile.save(saved, at: url(for: bonjour))
    }

    public func forget(_ bonjour: String) {
        try? FileManager.default.removeItem(at: url(for: bonjour))
    }

    /// Every paired device, one record each, sorted by name.
    public func all() -> [TrustedTablet] {
        var out: [String: TrustedTablet] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: devicesDir, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.pathExtension == "json" {
            if let t = ViewerTrustFile.load(at: f), let b = t.bonjour { out[DeviceKey.model(fromBonjour: b)] = t }
        }
        for t in legacyCandidates() where out[DeviceKey.model(fromBonjour: t.bonjour ?? "")] == nil {
            out[DeviceKey.model(fromBonjour: t.bonjour ?? "")] = t
        }
        return out.values.sorted { ($0.bonjour ?? "") < ($1.bonjour ?? "") }
    }

    func legacyCandidates() -> [TrustedTablet] {
        var list: [TrustedTablet] = []
        let files = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        for f in files where f.lastPathComponent.hasPrefix("camera-trust-") && f.pathExtension == "json" {
            if let t = ViewerTrustFile.load(at: f), let b = t.bonjour, DeviceKey.sameDevice(bonjour: b, screenName: t.name) { list.append(t) }
        }
        if let t = ViewerTrustFile.load(at: legacyViewer), t.bonjour?.isEmpty == false, Self.trustworthy(t) { list.append(t) }
        return list
    }

    /// One-time copy of the old files into devices/. Returns the devices migrated. Old files stay.
    @discardableResult
    public func migrate() -> [String] {
        var done: [String] = []
        for t in legacyCandidates() {
            guard let b = t.bonjour, ViewerTrustFile.load(at: url(for: b)) == nil else { continue }
            try? ViewerTrustFile.save(t, at: url(for: b))
            done.append(b)
        }
        return done
    }
}

/// v8.3: an Android device streams to one viewer at a time. When a new viewer takes it, the old one
/// gets `reject` with reason "replaced:<new viewer>" and stops instead of reconnecting (no tug of war).
/// Older Macs simply show it as a refusal.
public enum ShareReplaced {
    public static let prefix = "replaced:"
    public static func reason(by viewer: String) -> String { prefix + viewer }
    public static func viewer(from reason: String) -> String {
        let v = reason.hasPrefix(prefix) ? String(reason.dropFirst(prefix.count)) : ""
        return v.isEmpty ? "another viewer" : v
    }
}
