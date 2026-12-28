import Foundation

/// A phone or tablet can share its screen and its camera at the same time, as two separate shares:
/// "DexCast <MODEL>" (TXT kind=screen) and "DexCast <MODEL> camera" (TXT kind=camera).
/// Apps from before that advertise "DexCast <MODEL>" for either and say nothing: `unknown`.
public enum ShareKind: String {
    case screen, camera, unknown

    public static func of(bonjour name: String, txt: String?) -> ShareKind {
        if let t = txt?.lowercased(), let k = ShareKind(rawValue: t), k != .unknown { return k }
        return DeviceKey.namesCamera(name) ? .camera : .unknown
    }
}

/// Which advertised share a viewer should open. View wants a screen, the Webcam Mixer wants a camera. Opening the
/// wrong one would push out whoever is watching it, so a share known to be the other kind is never taken.
public enum ShareChoice: Equatable {
    case take(Int)
    /// Only a share of unknown kind so far. Its details may still be on the way, so look again shortly before taking it.
    case settle(Int)
    /// Two devices of the same model; the pairing can't tell them apart.
    case ambiguous
    /// The device is here, but it is sharing only the other kind.
    case otherKind
    case none

    public static func pick(_ shares: [(name: String, kind: ShareKind)], wanted: String, camera: Bool) -> ShareChoice {
        let want = DeviceKey.model(fromBonjour: wanted)
        let mine = shares.indices.filter {
            wanted.isEmpty || DeviceKey.model(fromBonjour: shares[$0].name).caseInsensitiveCompare(want) == .orderedSame
        }
        let right = mine.filter { shares[$0].kind == (camera ? .camera : .screen) }
        if right.count == 1 { return .take(right[0]) }
        if right.count > 1 { return .ambiguous }
        let unknown = mine.filter { shares[$0].kind == .unknown }
        if unknown.count > 1 { return .ambiguous }
        // A camera share says so in its name, so for View an unknown one is an older app and safe to take now.
        if let i = unknown.first { return camera ? .settle(i) : .take(i) }
        return mine.isEmpty ? .none : .otherKind
    }
}
