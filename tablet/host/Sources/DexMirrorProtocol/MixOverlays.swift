import Foundation

public struct MixOverlays: Codable, Equatable {
    public struct LowerThird: Codable, Equatable {
        public var title: String?
        public var subtitle: String?
        public var corner: PipCorner?

        public init(title: String? = nil, subtitle: String? = nil, corner: PipCorner? = nil) {
            self.title = title
            self.subtitle = subtitle
            self.corner = corner
        }
    }

    public struct Watermark: Codable, Equatable {
        public var path: String?
        public var corner: PipCorner?
        public var opacity: Double?
        public var scale: Double?

        public init(path: String? = nil, corner: PipCorner? = nil, opacity: Double? = nil, scale: Double? = nil) {
            self.path = path
            self.corner = corner
            self.opacity = opacity
            self.scale = scale
        }
    }

    public struct BRBCard: Codable, Equatable {
        public var headline: String?
        public var subtext: String?
        public var enabled: Bool?

        public init(headline: String? = nil, subtext: String? = nil, enabled: Bool? = nil) {
            self.headline = headline
            self.subtext = subtext
            self.enabled = enabled
        }
    }

    public var lowerThird: LowerThird?
    public var watermark: Watermark?
    public var brbCard: BRBCard?
    public var facade: FacadeSettings?

    public init(lowerThird: LowerThird? = nil, watermark: Watermark? = nil, brbCard: BRBCard? = nil,
                facade: FacadeSettings? = nil) {
        self.lowerThird = lowerThird
        self.watermark = watermark
        self.brbCard = brbCard
        self.facade = facade
    }
}

/// Dex Facade is an opt-in operator effect, never a camera replacement.
public struct FacadeSettings: Codable, Equatable {
    public enum Stage: String, Codable, CaseIterable {
        case ready, induction, mainLoop, sealAndReturn
        public var title: String {
            switch self {
            case .ready: return "Ready"
            case .induction: return "Induction"
            case .mainLoop: return "Main Loop"
            case .sealAndReturn: return "Seal & Return"
            }
        }
    }

    public enum ManualCue: String, Codable, CaseIterable {
        case focusLock, clear, snap, good, hold
        public var title: String {
            switch self {
            case .focusLock: return "Focus Lock"
            case .clear: return "Clear"
            case .snap: return "Snap"
            case .good: return "Good"
            case .hold: return "Hold"
            }
        }
        public var subtitle: String {
            switch self {
            case .focusLock: return "Steady attention · calm and centered"
            case .clear: return "Release extra thoughts · quiet space"
            case .snap: return "Clean reset · right back to center"
            case .good: return "Calm, balanced, and steady"
            case .hold: return "Hold the current moment"
            }
        }
    }

    public var enabled: Bool
    public var stage: Stage
    public var faceSafe: Bool
    public var paused: Bool
    public var imagePath: String?
    public var manualCue: ManualCue?

    public init(enabled: Bool = false, stage: Stage = .ready, faceSafe: Bool = true,
                paused: Bool = false, imagePath: String? = nil, manualCue: ManualCue? = nil) {
        self.enabled = enabled
        self.stage = stage
        self.faceSafe = faceSafe
        self.paused = paused
        self.imagePath = imagePath
        self.manualCue = manualCue
    }

    public mutating func advance() {
        switch stage {
        case .ready: stage = .induction
        case .induction: stage = .mainLoop
        case .mainLoop: stage = .sealAndReturn
        case .sealAndReturn: enabled = false; stage = .ready
        }
        paused = false
        manualCue = nil
    }

    public func cue(at elapsed: Double) -> (title: String, subtitle: String) {
        if let manualCue { return (manualCue.title, manualCue.subtitle) }
        let cues: [(String, String)]
        switch stage {
        case .ready:
            return ("Focus", "Take a quiet moment before starting")
        case .induction:
            cues = [("Breathe", "Slow breath in · slow breath out"),
                    ("Focus", "Settle attention on a calm point"),
                    ("Clear", "Let background noise drift away")]
        case .mainLoop:
            cues = [("Focus", "Calm, clear attention"), ("Clear", "Open and uncluttered"),
                    ("Breathe", "Even, effortless rhythm"), ("Good", "Grounded and steady"),
                    ("Hold", "Steady in the present moment"), ("Release", "Soften and let tension go")]
        case .sealAndReturn:
            return ("Return", "Take your time · gently return")
        }
        let seconds = elapsed.isFinite ? max(0, elapsed) : 0
        let phase = seconds.truncatingRemainder(dividingBy: Double(cues.count) * 6)
        let c = cues[min(cues.count - 1, Int(phase / 6))]
        return (c.0, c.1)
    }
}

/// Render-queue only: a monotonic, pause-aware session clock; independent of frame rate.
public struct FacadeClock {
    private var previous: FacadeSettings?
    private var last: Double?
    private var accumulated: Double = 0
    public init() {}
    public mutating func elapsed(_ settings: FacadeSettings, now: Double) -> Double {
        guard settings.enabled, now.isFinite else {
            previous = nil; last = nil; accumulated = 0
            return 0
        }
        if let earlier = previous, earlier.enabled, earlier.stage == settings.stage,
           let last, now >= last {
            if !earlier.paused && !settings.paused { accumulated += now - last }
        } else { accumulated = 0 }
        previous = settings; last = now
        return accumulated
    }
}

public extension MixScene {
    /// Never restore an active Facade session from a saved scene or app launch.
    func forFacadePersistence() -> MixScene {
        var result = self
        if result.overlays?.facade != nil {
            result.overlays?.facade?.enabled = false
            result.overlays?.facade?.paused = false
            result.overlays?.facade?.stage = .ready
            result.overlays?.facade?.manualCue = nil
        }
        return result
    }
}
