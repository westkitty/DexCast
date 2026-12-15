import Foundation

/// M04: one row per device or source the mixer knows, with only the roles it has actually shown.
/// Nothing here grants trust: pairing stays a deliberate step on the device, and Forget touches one device only.
public struct DeviceRow: Equatable {
    public enum Kind: String { case macCamera, screen, android, simulated }
    public enum Pairing: Equatable { case notNeeded, paired, needsPairing, notPaired }
    public var id: String
    public var name: String
    public var kind: Kind
    /// What this device has shown it can do here (never assumed).
    public var roles: [String]
    public var pairing: Pairing
    public var connected: Bool
    public var available: Bool
    public var favorite: Bool
    public var lastSeen: Date?
    public init(id: String, name: String, kind: Kind, roles: [String], pairing: Pairing, connected: Bool, available: Bool, favorite: Bool, lastSeen: Date?) {
        self.id = id; self.name = name; self.kind = kind; self.roles = roles; self.pairing = pairing
        self.connected = connected; self.available = available; self.favorite = favorite; self.lastSeen = lastSeen
    }

    public var statusText: String {
        if connected { return "In use" }
        switch pairing {
        case .needsPairing: return "Needs pairing again (enter the code shown on the device)"
        case .notPaired: return available ? "Found — not paired yet" : "Not paired"
        default: return available ? "Available" : "Not found right now"
        }
    }
}

public enum DeviceOverview {
    public struct Paired: Equatable {
        public var bonjour: String
        public var needsPairing: Bool
        public init(bonjour: String, needsPairing: Bool) { self.bonjour = bonjour; self.needsPairing = needsPairing }
    }

    /// - local: (id, label) of this Mac's own sources (cameras "mac:…", "screen", "sim:…").
    /// - discovered: Bonjour names of Android cameras found on the network now.
    /// - paired: Android devices with a saved pairing on this Mac.
    /// - connected: source ids currently running in the mixer.
    /// - extraRoles: roles a connected device reported (e.g. "camera controls", "device health").
    public static func rows(registry: DeviceRegistry, local: [(String, String)], discovered: Set<String>, paired: [Paired],
                            connected: Set<String>, extraRoles: [String: [String]] = [:]) -> [DeviceRow] {
        var out: [DeviceRow] = []
        func name(_ id: String, _ fallback: String) -> String { registry.label(id, fallback: fallback) }
        for (id, label) in local {
            let kind: DeviceRow.Kind = id == "screen" ? .screen : id.hasPrefix("sim:") ? .simulated : .macCamera
            let base = kind == .screen ? ["screen capture"] : kind == .simulated ? ["practice picture (not a camera)"] : ["camera"]
            out.append(DeviceRow(id: id, name: name(id, label), kind: kind, roles: base + (extraRoles[id] ?? []),
                                 pairing: .notNeeded, connected: connected.contains(id), available: true,
                                 favorite: registry.record(id)?.favorite == true, lastSeen: registry.record(id)?.lastSeen))
        }
        var android = Set(discovered)
        for p in paired { android.insert(p.bonjour) }
        for r in registry.devices where r.id.hasPrefix("android:") { android.insert(String(r.id.dropFirst("android:".count))) }
        for b in android.sorted() {
            let id = "android:" + b
            let p = paired.first { $0.bonjour == b }
            let pairing: DeviceRow.Pairing = p == nil ? .notPaired : (p!.needsPairing ? .needsPairing : .paired)
            let rec = registry.record(id)
            var roles = Array(Set((rec?.roles ?? []) + (extraRoles[id] ?? []))).sorted()
            if roles.isEmpty && p != nil { roles = ["camera"] }   // a paired DexCast camera; nothing more is assumed
            out.append(DeviceRow(id: id, name: name(id, b), kind: .android, roles: roles, pairing: pairing,
                                 connected: connected.contains(id), available: discovered.contains(b),
                                 favorite: rec?.favorite == true, lastSeen: rec?.lastSeen))
        }
        return out
    }
}
