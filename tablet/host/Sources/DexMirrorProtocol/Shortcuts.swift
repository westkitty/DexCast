import Foundation

/// Q34: user-chosen keyboard shortcuts for mixer menu commands. Commands are keyed by their menu path
/// ("Studio ▸ Go Live"), so the map survives rebuilding the menus. Only the mixer window's own menu commands can be
/// changed; reserved system shortcuts are refused, and text fields keep their normal keys.
public struct KeyCombo: Codable, Hashable {
    public var key: String           // lowercased key equivalent, "\r" for Return
    public var command, shift, option, control: Bool
    public init(key: String, command: Bool = true, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.key = key.lowercased(); self.command = command; self.shift = shift; self.option = option; self.control = control
    }
    public var display: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "")
            + (key == "\r" ? "↩" : key == " " ? "Space" : key.uppercased())
    }
    /// Plain letters/digits with no ⌘ or ⌃ would fire while typing; they're not allowed.
    public var isTypingKey: Bool { !command && !control }
}

public enum ShortcutScope: String, Codable { case mixerWindow, global, remoteInput
    public var label: String {
        switch self {
        case .mixerWindow: return "Mixer window"
        case .global: return "Everywhere (DexCast menu bar)"
        case .remoteInput: return "Sent to the remote device"
        }
    }
}

public struct ShortcutMap: Codable, Equatable {
    /// Shortcuts macOS and every app rely on. Never reassigned.
    public static let reserved: Set<KeyCombo> = Set(["q", "w", "h", "m", "z", "x", "c", "v", "a", ",", "`", "tab", " "].map { KeyCombo(key: $0) }
        + [KeyCombo(key: "z", shift: true), KeyCombo(key: "h", option: true), KeyCombo(key: " ", control: true),
           KeyCombo(key: "f", control: true), KeyCombo(key: "q", control: true)])

    /// path → combo. A path mapped to nil means "no shortcut" (the user cleared the default).
    public var custom: [String: KeyCombo?] = [:]
    public init() {}

    public enum Problem: Equatable {
        case reserved, typingKey, usedBy(String)
        public var message: String {
            switch self {
            case .reserved: return "That shortcut belongs to macOS."
            case .typingKey: return "Add ⌘ or ⌃ so it can't fire while you type."
            case .usedBy(let p): return "Already used by \(p)."
            }
        }
    }

    /// The shortcut each command has now.
    public func effective(defaults: [String: KeyCombo?]) -> [String: KeyCombo?] {
        var out = defaults
        for (k, v) in custom { out[k] = v }
        return out
    }

    public func check(_ combo: KeyCombo, for path: String, defaults: [String: KeyCombo?]) -> Problem? {
        if Self.reserved.contains(combo) { return .reserved }
        if combo.isTypingKey { return .typingKey }
        if let other = effective(defaults: defaults).first(where: { $0.key != path && $0.value == combo })?.key { return .usedBy(other) }
        return nil
    }

    @discardableResult
    public mutating func assign(_ combo: KeyCombo?, to path: String, defaults: [String: KeyCombo?]) -> Problem? {
        if let c = combo, let p = check(c, for: path, defaults: defaults) { return p }
        if (defaults[path] ?? nil) == combo { custom[path] = nil } else { custom[path] = .some(combo) }
        return nil
    }

    public mutating func reset(_ path: String) { custom[path] = nil }
    public mutating func resetAll() { custom = [:] }

    /// Copyable reference, one command per line, grouped by menu.
    public func reference(defaults: [String: KeyCombo?]) -> String {
        let eff = effective(defaults: defaults)
        return eff.keys.sorted().compactMap { p in (eff[p] ?? nil).map { "\($0.display)\t\(p)" } }.joined(separator: "\n")
    }
}
