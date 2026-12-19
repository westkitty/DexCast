import Foundation

// Confidence release, M10 / C01: one-click routines. Foundation-only: compiled into the DexCast app and tested
// on Linux. A routine is a list of idempotent steps; each is skipped when it is already true, so running a
// routine twice does nothing new. No step records or shares on its own: there is no such step.

public enum RoutineStep: Codable, Equatable, Hashable {
    case startWebcam            // the mixer sends the mix to the virtual camera
    case openMixer              // show the mixer window
    case waitForLiveOutput      // the mixer reports fresh frames actually going out
    case castScreen             // legacy stable ID: connect only; screen sharing requires approval
    case viewDevice(String)     // open a View window for this phone/tablet (Bonjour key)
    case privacy(Bool)          // set the mixer's privacy card on/off
    case legacy(String)         // an old Fire Stick action name, e.g. "mac-fire"

    public var label: String {
        switch self {
        case .startWebcam: return "Start the webcam mix"
        case .openMixer: return "Open the Webcam Mixer"
        case .waitForLiveOutput: return "Check the call is getting a live picture"
        case .castScreen: return "Connect the tablet (without sharing)"
        case .viewDevice(let k): return "View \(k)"
        case .privacy(let on): return on ? "Turn Privacy on" : "Turn Privacy off"
        case .legacy(let a): return a == "mac-fire" ? "Cast to the Fire Stick (legacy)" : "Run \(a) (legacy)"
        }
    }
    /// What the step touches, shown before the routine runs.
    public var affects: String {
        switch self {
        case .startWebcam, .waitForLiveOutput, .privacy: return "Virtual camera (what calls receive)"
        case .openMixer: return "Webcam Mixer window"
        case .castScreen: return "Connection only; Start Sharing stays manual"
        case .viewDevice(let k): return "Screen of \(k)"
        case .legacy: return "Fire Stick (legacy)"
        }
    }
    /// Seconds to wait for the step to be confirmed before it counts as failed.
    public var timeout: Double {
        switch self {
        case .waitForLiveOutput: return 25
        case .startWebcam, .castScreen, .viewDevice: return 20
        case .openMixer, .privacy: return 10
        case .legacy: return 60
        }
    }
}

public struct Routine: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var steps: [RoutineStep]
    public var builtIn: Bool
    public init(id: String, name: String, steps: [RoutineStep], builtIn: Bool = false) {
        self.id = id; self.name = name; self.steps = steps; self.builtIn = builtIn
    }
    /// Distinct things this routine will change, in order.
    public var affects: [String] {
        var seen: Set<String> = [], out: [String] = []
        for s in steps where seen.insert(s.affects).inserted { out.append(s.affects) }
        return out
    }

    public static let prepareCall = Routine(id: "prepare-call", name: "Prepare My Call",
                                            steps: [.startWebcam, .openMixer, .waitForLiveOutput], builtIn: true)
    public static let sitWithDexter = Routine(id: "sit-with-dexter", name: "Sit With Dexter",
                                              steps: [.castScreen], builtIn: true)
    public static let tabletDeck = Routine(id: "tablet-deck", name: "Tablet Remote Deck",
                                           steps: [.startWebcam, .waitForLiveOutput], builtIn: true)
    public static func phoneDemo(_ phone: String) -> Routine {
        Routine(id: "phone-demo", name: "Phone Demonstration", steps: [.startWebcam, .viewDevice(phone), .openMixer, .waitForLiveOutput], builtIn: true)
    }
}

/// Progress of one run. The app executes steps; this records the outcome and decides what comes next.
public struct RoutineRun: Equatable {
    public enum StepState: Equatable {
        case pending, running, done, alreadyDone, failed(String), canceled
        public var finished: Bool { switch self { case .pending, .running: return false; default: return true } }
        public var ok: Bool { self == .done || self == .alreadyDone }
    }
    public let routine: Routine
    public private(set) var states: [StepState]
    public private(set) var current: Int?

    public init(_ r: Routine) { routine = r; states = Array(repeating: .pending, count: r.steps.count) }

    /// The next step to execute (and marks it running), or nil when finished or stopped by a failure.
    public mutating func next() -> RoutineStep? {
        if let c = current, !states[c].finished { return nil }      // still running
        if states.contains(where: { if case .failed = $0 { return true }; return $0 == .canceled }) { current = nil; return nil }
        guard let k = states.firstIndex(of: .pending) else { current = nil; return nil }
        current = k; states[k] = .running
        return routine.steps[k]
    }
    public mutating func complete(alreadyTrue: Bool = false) {
        guard let c = current, states[c] == .running else { return }
        states[c] = alreadyTrue ? .alreadyDone : .done
    }
    public mutating func fail(_ why: String) {
        guard let c = current, states[c] == .running else { return }
        states[c] = .failed(why)
    }
    /// Stop: the running step and everything after it are canceled; finished steps are left as they are.
    public mutating func cancel() {
        for k in states.indices where !states[k].finished { states[k] = .canceled }
        current = nil
    }
    /// Retry only the failed step (and the ones after it). Steps that worked are not repeated.
    public mutating func retryFailed() -> Bool {
        guard let k = states.firstIndex(where: { if case .failed = $0 { return true }; return $0 == .canceled }) else { return false }
        for j in k..<states.count where !states[j].ok { states[j] = .pending }
        current = nil
        return true
    }

    public var finished: Bool { states.allSatisfy(\.finished) }
    public var succeeded: Bool { states.allSatisfy(\.ok) }
    public var failure: (step: RoutineStep, reason: String)? {
        for (k, s) in states.enumerated() { if case .failed(let r) = s { return (routine.steps[k], r) } }
        return nil
    }
    public var summary: String {
        if succeeded { return "\(routine.name): done" }
        if let f = failure { return "\(routine.name) stopped at “\(f.step.label)”: \(f.reason)" }
        if states.contains(.canceled) { return "\(routine.name) was stopped" }
        let done = states.filter(\.ok).count
        return "\(routine.name): \(done) of \(states.count)…"
    }
}

/// Saved custom routines plus the last one that finished successfully (remembered, never started by itself).
public struct RoutineLibrary: Codable, Equatable {
    public var custom: [Routine] = []
    public var lastSuccessful: String?
    public init() {}
    public func all(phone: String?) -> [Routine] {
        var r = [Routine.prepareCall, .sitWithDexter, .tabletDeck]
        if let p = phone { r.append(.phoneDemo(p)) }
        return r + custom
    }
    public mutating func save(_ r: Routine) {
        var r = r; r.builtIn = false
        if let k = custom.firstIndex(where: { $0.id == r.id }) { custom[k] = r } else { custom.append(r) }
    }
    public mutating func remove(_ id: String) { custom.removeAll { $0.id == id } }
}

// MARK: one-tap routine links

/// dexcast://routine/<slug> links (Apple Shortcuts, a desktop button, a browser bookmark). The slug is a
/// routine's id or its name in lowercase with dashes: dexcast://routine/sit-with-dexter,
/// dexcast://routine/prepare-my-call (or prepare-call), dexcast://routine/tablet-remote-deck (or tablet-deck).
/// Anything else, including other hosts, extra path parts or unknown names, is ignored.
public enum RoutineLink {
    public static let scheme = "dexcast"
    public static let host = "routine"

    /// "Prepare My Call" -> "prepare-my-call". Letters and digits only, joined by single dashes.
    public static func slug(_ s: String) -> String {
        var out = "", dash = false
        for c in s.lowercased().unicodeScalars {
            let alnum = (c.value >= 0x30 && c.value <= 0x39) || (c.value >= 0x61 && c.value <= 0x7A)
            if alnum {
                if dash && !out.isEmpty { out.append("-") }
                out.unicodeScalars.append(c); dash = false
            } else {
                dash = true
            }
        }
        return out
    }

    /// The slug a link names, or nil when it isn't a well-formed routine link.
    public static func requestedSlug(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme, url.host?.lowercased() == host else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 1 else { return nil }
        let s = slug(parts[0])
        return s.isEmpty ? nil : s
    }

    /// The routine a link names among the ones the app offers now (built-in and saved), or nil.
    public static func routine(for url: URL, in routines: [Routine]) -> Routine? {
        guard let want = requestedSlug(url) else { return nil }
        return routines.first { slug($0.id) == want } ?? routines.first { slug($0.name) == want }
    }

    /// The link to copy for a routine.
    public static func link(for r: Routine) -> String { "\(scheme)://\(host)/\(slug(r.name))" }
}

// MARK: C10 setup readiness (main app)

/// One prerequisite, checked against the real state each time. `ok == nil` means DexCast can't tell yet.
public struct SetupCheck: Equatable {
    public var id: String
    public var title: String
    public var ok: Bool?
    public var nextStep: String
    /// System Settings deep link, when macOS offers one.
    public var settingsURL: String?
    public init(id: String, title: String, ok: Bool?, nextStep: String, settingsURL: String? = nil) {
        self.id = id; self.title = title; self.ok = ok; self.nextStep = nextStep; self.settingsURL = settingsURL
    }
}

public enum SetupReadiness {
    /// What to show: every check that is failing now, plus unknown ones that have never been seen working.
    /// A step seen working before is not nagged about while unknown, but is shown again the moment it fails.
    public static func unresolved(_ checks: [SetupCheck], seenOK: Set<String>) -> [SetupCheck] {
        checks.filter { c in c.ok == false || (c.ok == nil && !seenOK.contains(c.id)) }
    }
    /// The remembered set after this round of checks (a failure forgets it; unknown keeps it).
    public static func remember(_ checks: [SetupCheck], seenOK: Set<String>) -> Set<String> {
        var s = seenOK
        for c in checks { if c.ok == true { s.insert(c.id) } else if c.ok == false { s.remove(c.id) } }
        return s
    }
}
