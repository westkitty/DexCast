import Foundation

// Confidence release: shared truth models. This file is part of DexMirrorProtocol (unit tested on Linux) AND is
// compiled straight into the main DexCast app by scripts/build.zsh. Keep it self-contained: Foundation only, no other
// DexCast types.

// MARK: C04 live output truth

public enum TruthKind: String, Codable {
    case live, waiting, paused, problem, off
}

public enum PermissionState: String, Codable {
    case granted, denied, notDetermined, unknown
}

/// Every distinct thing the mixer output can be doing. "Sending" is only claimed with fresh frames going out.
public enum OutputState: String, Codable, CaseIterable {
    case stopped, waitingForPermission, noVirtualCamera, connecting, paused, privacy, breakCard, noCameras,
         waitingForFrames, notTakingFrames, stale, sendingFresh, fallbackCard, rehearsal
}

public struct OutputInputs: Equatable {
    public var running = true
    public var outputEnabled = true
    public var sinkConnected = false
    /// VirtualCameraSink.lastError ("no-virtual-camera", "busy: …", …).
    public var sinkError = ""
    public var deviceName: String?
    public var privacy = false
    public var breakCard = false
    /// A Mac camera is on air, so camera permission matters.
    public var needsCameraPermission = false
    public var cameraPermission: PermissionState = .unknown
    /// Source ids on air, in tile order.
    public var liveSources: [String] = []
    /// Seconds since each source's last fresh frame (missing = no frame yet).
    public var sourceAges: [String: Double] = [:]
    /// Seconds since a frame was handed to the virtual camera (nil = never).
    public var lastSentAge: Double?
    /// M08: the continuity guard is covering the call with the plain card because a camera on air stopped.
    public var fallbackCard = false
    /// C23: rehearsal: output is held back; simulated sources may be on screen.
    public var rehearsal = false
    public init() {}
}

public struct OutputTruth: Equatable, Codable {
    public var state: OutputState
    public var kind: TruthKind
    public var text: String
    /// On-air sources without a fresh frame.
    public var staleSources: [String]

    public static let freshSeconds = 1.0
    public static let sentSeconds = 1.0

    public init(state: OutputState, kind: TruthKind, text: String, staleSources: [String] = []) {
        self.state = state; self.kind = kind; self.text = text; self.staleSources = staleSources
    }

    /// Plain words for exactly what the output is doing. Never claims "live" from a launch or a connect alone, and
    /// never claims a call app is using the camera (DexCast can't observe that).
    public static func evaluate(_ i: OutputInputs, label: (String) -> String = { $0 }) -> OutputTruth {
        let device = i.deviceName.map { "“\($0)”" } ?? "the virtual camera"
        guard i.running else { return OutputTruth(state: .stopped, kind: .off, text: "Stopped: DexCast isn't sending a camera") }
        if i.privacy {
            return OutputTruth(state: .privacy, kind: .paused, text: "Privacy on: the call sees a plain card, no cameras")
        }
        if i.rehearsal {
            return OutputTruth(state: .rehearsal, kind: .paused, text: "Rehearsal: the call sees a plain card; nothing you practise is sent")
        }
        guard i.outputEnabled else { return OutputTruth(state: .paused, kind: .paused, text: "Output paused") }
        if i.needsCameraPermission {
            switch i.cameraPermission {
            case .denied:
                return OutputTruth(state: .waitingForPermission, kind: .problem,
                                   text: "Camera permission is off. Turn on DexCast in System Settings ▸ Privacy ▸ Camera")
            case .notDetermined:
                return OutputTruth(state: .waitingForPermission, kind: .waiting, text: "Waiting for camera permission")
            default: break
            }
        }
        guard i.sinkConnected else {
            if i.sinkError == "no-virtual-camera" {
                return OutputTruth(state: .noVirtualCamera, kind: .problem, text: "No virtual camera installed yet")
            }
            let why = i.sinkError.isEmpty ? "" : " (" + i.sinkError.replacingOccurrences(of: "busy: ", with: "") + ")"
            return OutputTruth(state: .connecting, kind: .waiting, text: "Connecting to \(device)…" + why)
        }
        if i.breakCard { return OutputTruth(state: .breakCard, kind: .paused, text: "Be right back card is on air") }
        if i.fallbackCard {
            let gone = i.liveSources.filter { (i.sourceAges[$0] ?? .infinity) > freshSeconds }
            return OutputTruth(state: .fallbackCard, kind: .problem,
                               text: gone.isEmpty ? "Camera frames returned. Holding the reconnecting slate briefly." :
                                   "Camera not sending (\(gone.map(label).joined(separator: ", "))): sending the reconnecting slate",
                               staleSources: gone)
        }
        guard !i.liveSources.isEmpty else {
            return OutputTruth(state: .noCameras, kind: .problem, text: "No camera picked: sending a slate")
        }
        guard let sent = i.lastSentAge, sent <= sentSeconds else {
            return OutputTruth(state: .notTakingFrames, kind: .problem, text: "\(device) isn't taking frames")
        }
        let stale = i.liveSources.filter { (i.sourceAges[$0] ?? .infinity) > freshSeconds }
        let never = stale.filter { i.sourceAges[$0] == nil }
        let names = stale.map(label).joined(separator: ", ")
        if stale.count == i.liveSources.count {
            if never.count == stale.count {
                return OutputTruth(state: .waitingForFrames, kind: .waiting, text: "Waiting for frames from \(names)", staleSources: stale)
            }
            return OutputTruth(state: .stale, kind: .problem, text: "Reconnecting \(names): holding the last picture", staleSources: stale)
        }
        if !stale.isEmpty {
            return OutputTruth(state: .stale, kind: .waiting, text: "Sending to \(device) · reconnecting \(names)", staleSources: stale)
        }
        return OutputTruth(state: .sendingFresh, kind: .live, text: "Sending fresh frames to \(device) · call app use unknown")
    }
}

// MARK: Q20 / C10 / C13 readiness

public struct ReadinessItem: Equatable, Codable {
    public var id: String
    public var title: String
    /// nil = can't be checked here (unknown), shown as such rather than as a pass.
    public var ok: Bool?
    public var detail: String
    /// The next step, in plain words.
    public var fix: String?
    public init(id: String, title: String, ok: Bool?, detail: String, fix: String? = nil) {
        self.id = id; self.title = title; self.ok = ok; self.detail = detail; self.fix = fix
    }
}

public struct ReadinessInputs: Equatable {
    public var needsCamera = false
    public var cameraPermission: PermissionState = .unknown
    public var virtualCameraNames: [String] = []
    public var outputEnabled = true
    public var sinkConnected = false
    public var privacy = false
    public var sceneName = ""
    /// On-air sources: id, label, seconds since last fresh frame (nil = none yet).
    public var sources: [Source] = []
    public struct Source: Equatable {
        public var id: String, label: String, age: Double?
        public init(id: String, label: String, age: Double?) { self.id = id; self.label = label; self.age = age }
    }
    public init() {}
}

public enum Readiness {
    public static let knownVirtualCameras = ["DexCast Camera", "OBS Virtual Camera"]

    /// Actual checks, each with its fix. Only what was really observed counts as ready.
    public static func evaluate(_ i: ReadinessInputs) -> [ReadinessItem] {
        var out: [ReadinessItem] = []
        if i.needsCamera {
            switch i.cameraPermission {
            case .granted: out.append(ReadinessItem(id: "camera-permission", title: "Camera permission", ok: true, detail: "Allowed"))
            case .denied: out.append(ReadinessItem(id: "camera-permission", title: "Camera permission", ok: false, detail: "Turned off",
                                                   fix: "Open System Settings ▸ Privacy & Security ▸ Camera and turn on DexCast"))
            case .notDetermined: out.append(ReadinessItem(id: "camera-permission", title: "Camera permission", ok: false,
                                                          detail: "Not asked yet", fix: "Start the Mac camera and click Allow"))
            case .unknown: out.append(ReadinessItem(id: "camera-permission", title: "Camera permission", ok: nil, detail: "Unknown"))
            }
        }
        let installed = knownVirtualCameras.first { i.virtualCameraNames.contains($0) }
        out.append(ReadinessItem(id: "virtual-camera", title: "Virtual camera", ok: installed != nil,
                                 detail: installed ?? "Not installed",
                                 fix: installed == nil ? "Install OBS and start its virtual camera once" : nil))
        if i.privacy {
            out.append(ReadinessItem(id: "privacy", title: "Privacy", ok: false, detail: "On: the call sees a plain card",
                                     fix: "Turn Privacy off when you want to be seen"))
        }
        let publishing = i.outputEnabled && i.sinkConnected
        out.append(ReadinessItem(id: "output", title: "Output", ok: publishing,
                                 detail: !i.outputEnabled ? "Paused" : (i.sinkConnected ? "Sending to the virtual camera" : "Not connected"),
                                 fix: !i.outputEnabled ? "Resume output" : (i.sinkConnected ? nil : "Wait a moment, or close other apps using the virtual camera")))
        out.append(ReadinessItem(id: "scene", title: "Scene", ok: !i.sources.isEmpty,
                                 detail: i.sources.isEmpty ? "No camera picked" : (i.sceneName.isEmpty ? "\(i.sources.count) camera(s)" : i.sceneName),
                                 fix: i.sources.isEmpty ? "Pick a camera for a tile" : nil))
        for s in i.sources {
            let fresh = (s.age ?? .infinity) <= OutputTruth.freshSeconds
            let detail: String
            if let a = s.age { detail = fresh ? "Fresh frames" : String(format: "Last frame %.0f s ago", a) } else { detail = "No frames yet" }
            out.append(ReadinessItem(id: "frames:" + s.id, title: s.label, ok: fresh, detail: detail,
                                     fix: fresh ? nil : "Check that the camera is on and connected, then Retry"))
        }
        return out
    }

    public static func unresolved(_ items: [ReadinessItem]) -> [ReadinessItem] { items.filter { $0.ok != true } }
    public static func isReady(_ items: [ReadinessItem]) -> Bool { unresolved(items).isEmpty }
}

// MARK: Live camera continuity and operator-only preflight

public enum ProgramSafety {
    public enum Picture: Equatable { case scene, privacy, breakCard, reconnecting, noCamera }

    /// This policy produces only a picture role. It cannot choose, start, or substitute a source.
    public struct Decision: Equatable {
        public let picture: Picture
        public let missing: [String]
    }

    public struct Guard {
        private var previous: [String] = []
        private var covered = false
        private var freshSince: Double?
        public init() {}

        public mutating func update(now: Double, live: [String], ages: [String: Double],
                                    privacy: Bool, rehearsal: Bool, breakCard: Bool) -> Decision {
            if live != previous { previous = live; covered = false; freshSince = nil }
            if privacy || rehearsal { return Decision(picture: .privacy, missing: []) }
            if breakCard { return Decision(picture: .breakCard, missing: []) }
            guard !live.isEmpty else { return Decision(picture: .noCamera, missing: []) }
            let missing = live.filter { id in
                guard let age = ages[id] else { return true }
                return !age.isFinite || age < 0 || age > OutputTruth.freshSeconds
            }
            if !missing.isEmpty {
                covered = true
                freshSince = nil
            } else if covered {
                if freshSince == nil { freshSince = now }
                if let first = freshSince, now - first >= 3 { covered = false; freshSince = nil }
            }
            return Decision(picture: covered ? .reconnecting : .scene, missing: missing)
        }
    }
}

/// A pass is evidence of a stable five-second route and actual programme frames accepted by the sink.
/// Mere pairing, app detection, queued intent, stale snapshots and slate output cannot pass.
public struct LivePreflight {
    public struct Observation {
        public let route: [String]
        public let fresh: [String]
        public let connected: Bool
        public let hasRecentProgramEnqueue: Bool
        public init(route: [String], fresh: [String], connected: Bool, hasRecentProgramEnqueue: Bool) {
            self.route = route
            self.fresh = fresh
            self.connected = connected
            self.hasRecentProgramEnqueue = hasRecentProgramEnqueue
        }
    }

    public struct Result: Equatable {
        public let camerasVerified: Bool
        public let outputVerified: Bool
        public let changedRoute: Bool
    }

    private var began: Double?
    private var latest: Double?
    private var route: [String] = []
    private var cameras = true
    private var output = true
    private var changedRoute = false
    public init() {}

    public mutating func sample(at now: Double, _ o: Observation) -> Result? {
        guard now.isFinite, latest.map({ now > $0 }) ?? true else { return nil }
        if began == nil { began = now; route = o.route }
        if let latest, now - latest > 1.0 { cameras = false; output = false }
        latest = now
        changedRoute = changedRoute || route != o.route
        cameras = cameras && !o.route.isEmpty && Set(o.route).isSubset(of: Set(o.fresh))
        output = output && o.connected && o.hasRecentProgramEnqueue
        guard let began, now - began >= 5 else { return nil }
        return Result(camerasVerified: !changedRoute && cameras, outputVerified: !changedRoute && output,
                      changedRoute: changedRoute)
    }
}

// MARK: C09 session lifecycle

/// One operation's lifecycle: explicit transitions, a generation number per start/stop so late events from an older
/// attempt are rejected, duplicate starts refused, Stop always accepted (even while starting), bounded start timeout.
public struct SessionLifecycle: Equatable {
    public enum Phase: String, Codable { case idle, starting, running, stopping, failed }
    public private(set) var phase: Phase = .idle
    public private(set) var generation = 0
    public private(set) var startedAt: Double?
    public private(set) var lastError: String?
    public var startTimeout: Double

    public init(startTimeout: Double = 15) { self.startTimeout = startTimeout }

    /// Returns the new generation, or nil when a start is already in flight or running (double click, hotkey…).
    public mutating func requestStart(now: Double) -> Int? {
        guard phase == .idle || phase == .failed else { return nil }
        generation += 1
        phase = .starting
        startedAt = now
        lastError = nil
        return generation
    }

    /// The operation reported it is really running (e.g. first fresh frame). Stale generations are ignored.
    @discardableResult
    public mutating func confirmRunning(generation g: Int) -> Bool {
        guard g == generation, phase == .starting else { return false }
        phase = .running
        return true
    }

    @discardableResult
    public mutating func fail(generation g: Int, _ error: String) -> Bool {
        guard g == generation, phase == .starting || phase == .running else { return false }
        phase = .failed
        lastError = error
        return true
    }

    /// Always accepted unless already idle/stopping. Bumps the generation so in-flight start events become stale.
    public mutating func requestStop() -> Int? {
        guard phase == .starting || phase == .running || phase == .failed else { return nil }
        generation += 1
        phase = .stopping
        return generation
    }

    @discardableResult
    public mutating func confirmStopped(generation g: Int) -> Bool {
        guard g == generation, phase == .stopping else { return false }
        phase = .idle
        startedAt = nil
        return true
    }

    /// Starting for longer than the timeout: fail it (the caller tears down and offers Retry).
    @discardableResult
    public mutating func checkTimeout(now: Double) -> Bool {
        guard phase == .starting, let t = startedAt, now - t > startTimeout else { return false }
        phase = .failed
        lastError = "Didn't start within \(Int(startTimeout)) s"
        return true
    }
}

// MARK: C06 stable menus

/// Status refreshes that would rebuild menus are held while any menu is open, then run once when it closes.
public struct MenuTrackingGate: Equatable {
    public private(set) var depth = 0
    public private(set) var pending = false
    public private(set) var deferredCount = 0
    public init() {}
    public mutating func began() { depth += 1 }
    /// Returns true when the last menu closed and a refresh was waiting (run it now).
    public mutating func ended() -> Bool {
        depth = max(0, depth - 1)
        guard depth == 0, pending else { return false }
        pending = false
        return true
    }
    /// Returns true when the refresh may run now.
    public mutating func request() -> Bool {
        guard depth > 0 else { return true }
        pending = true
        deferredCount += 1
        return false
    }
}

// MARK: C15 atomic last-known-good snapshots

public enum SnapshotSource: String, Equatable { case current, previous, none }

/// Versioned, atomic JSON snapshots with the previous good copy kept. A corrupt file is moved aside (never deleted)
/// and the previous good copy is used.
public struct SnapshotStore<Value: Codable & Equatable> {
    struct Envelope: Codable {
        var schema: Int
        var savedAt: Date
        var value: Value
    }
    public let url: URL
    public let schema: Int
    public var previousURL: URL { url.appendingPathExtension("previous") }

    public init(url: URL, schema: Int = 1) { self.url = url; self.schema = schema }

    func decode(_ u: URL) -> Value? {
        guard let d = try? Data(contentsOf: u) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        guard let e = try? dec.decode(Envelope.self, from: d), e.schema <= schema else { return nil }
        return e.value
    }

    /// Saves atomically. The copy being replaced becomes the previous good copy (only if it decodes).
    public func save(_ value: Value, now: Date = Date()) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let old = decode(url) {
            if old == value { return }
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            let prev = try enc.encode(Envelope(schema: schema, savedAt: now, value: old))
            try prev.write(to: previousURL, options: .atomic)
        }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.sortedKeys]
        try enc.encode(Envelope(schema: schema, savedAt: now, value: value)).write(to: url, options: .atomic)
    }

    /// Loads the current copy, else the previous good one. A corrupt current file is renamed `.corrupt-<time>`.
    public func load(now: Date = Date()) -> (value: Value?, source: SnapshotSource, movedCorrupt: URL?) {
        let fm = FileManager.default
        if let v = decode(url) { return (v, .current, nil) }
        var moved: URL?
        if fm.fileExists(atPath: url.path) {
            let stamp = Int(now.timeIntervalSince1970)
            let dest = url.appendingPathExtension("corrupt-\(stamp)")
            if (try? fm.moveItem(at: url, to: dest)) != nil { moved = dest }
        }
        if let p = decode(previousURL) { return (p, .previous, moved) }
        return (nil, .none, moved)
    }
}

/// Distinguishes a clean stop from an interrupted run (crash, force quit, power loss).
public struct RunMarker {
    public let url: URL
    public init(url: URL) { self.url = url }
    /// True when the previous run never reached `stoppedCleanly()`.
    public var wasInterrupted: Bool { FileManager.default.fileExists(atPath: url.path) }
    public func started(now: Date = Date()) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(ISO8601DateFormatter().string(from: now).utf8).write(to: url, options: .atomic)
    }
    public func stoppedCleanly() { try? FileManager.default.removeItem(at: url) }
}


/// M08: decides when a stopped camera on air should be covered by the plain card (opt-in), and when to come back.
/// A camera that never delivered is given `after` seconds from when it went on air; recovery needs `recoverAfter`
/// seconds of fresh frames from every camera on air, so a flapping feed doesn't flicker the call.
public struct ContinuityGuard: Equatable {
    public var enabled: Bool
    public var after: Double
    public var recoverAfter: Double
    public private(set) var covering = false
    private var onAirSince: [String: Double] = [:]
    private var healthySince: Double?

    public init(enabled: Bool = false, after: Double = 8, recoverAfter: Double = 3) {
        self.enabled = enabled; self.after = max(1, after); self.recoverAfter = max(0, recoverAfter)
    }

    /// `ages`: seconds since each source's last frame (missing = none). Returns whether to send the card now.
    public mutating func update(now: Double, live: [String], ages: [String: Double]) -> Bool {
        for id in live where onAirSince[id] == nil { onAirSince[id] = now }
        onAirSince = onAirSince.filter { live.contains($0.key) }
        guard enabled, !live.isEmpty else { covering = false; healthySince = nil; return false }
        let stopped = live.contains { id in
            if let a = ages[id] { return a > after }
            return now - (onAirSince[id] ?? now) > after
        }
        let allFresh = live.allSatisfy { (ages[$0] ?? .infinity) <= OutputTruth.freshSeconds }
        if stopped { covering = true; healthySince = nil; return true }
        guard covering else { return false }
        if allFresh {
            if healthySince == nil { healthySince = now }
            if now - healthySince! >= recoverAfter { covering = false; healthySince = nil }
        } else { healthySince = nil }
        return covering
    }
}

// MARK: C21 recovery

/// What a problem means for the call right now, and the one fix that targets only the failed part.
public struct RecoveryAdvice: Equatable {
    public enum Fix: Equatable {
        case openCameraPrivacySettings
        /// Reconnect only these cameras; the rest keep running.
        case reconnect([String])
        case pickCamera
        case resumeOutput
        case openVirtualCameraHelp
    }
    /// Plain words: what the people in the call see now.
    public var callSees: String
    public var fix: Fix?
    public var fixTitle: String?

    public static func `for`(_ t: OutputTruth) -> RecoveryAdvice {
        switch t.state {
        case .waitingForPermission:
            return RecoveryAdvice(callSees: "The call gets no picture from this Mac's camera.", fix: .openCameraPrivacySettings, fixTitle: "Open Camera Settings")
        case .noVirtualCamera:
            return RecoveryAdvice(callSees: "The call can't see the mixer yet.", fix: .openVirtualCameraHelp, fixTitle: "How to Install")
        case .stale:
            return RecoveryAdvice(callSees: "The call sees the last picture from the stopped camera, held still.",
                                  fix: .reconnect(t.staleSources), fixTitle: t.staleSources.count == 1 ? "Reconnect This Camera" : "Reconnect These Cameras")
        case .fallbackCard:
            return RecoveryAdvice(callSees: "DexCast sends a slate instead of changing cameras.",
                                  fix: t.staleSources.isEmpty ? nil : .reconnect(t.staleSources),
                                  fixTitle: t.staleSources.isEmpty ? nil : "Reconnect Same Camera")
        case .noCameras:
            return RecoveryAdvice(callSees: "DexCast sends a slate until you select a camera.", fix: .pickCamera, fixTitle: "Pick a Camera")
        case .paused:
            return RecoveryAdvice(callSees: "The call sees its own “camera off” picture.", fix: .resumeOutput, fixTitle: "Resume Output")
        case .waitingForFrames, .connecting, .notTakingFrames:
            return RecoveryAdvice(callSees: "The call gets no new picture yet.", fix: nil, fixTitle: nil)
        case .privacy, .breakCard, .rehearsal:
            return RecoveryAdvice(callSees: "The call sees a plain card, nothing private.", fix: nil, fixTitle: nil)
        case .sendingFresh, .stopped:
            return RecoveryAdvice(callSees: "", fix: nil, fixTitle: nil)
        }
    }
}
