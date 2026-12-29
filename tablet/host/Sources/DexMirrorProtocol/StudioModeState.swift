public struct StudioModeState: Equatable {
    public private(set) var enabled = false
    public private(set) var liveScene: MixScene
    public private(set) var draftScene: MixScene

    public init(scene: MixScene = MixScene()) {
        liveScene = scene
        draftScene = scene
    }

    public var hasPendingChanges: Bool { enabled && liveScene != draftScene }

    public mutating func setEnabled(_ enabled: Bool) {
        guard self.enabled != enabled else { return }
        self.enabled = enabled
        draftScene = liveScene
    }

    public mutating func edit(_ scene: MixScene) {
        draftScene = scene
        if !enabled { liveScene = scene }
    }

    @discardableResult
    public mutating func goLive() -> Bool {
        guard hasPendingChanges else { return false }
        liveScene = draftScene
        return true
    }

    public mutating func setBRB(_ enabled: Bool) {
        func update(_ scene: inout MixScene) {
            var overlays = scene.overlays ?? MixOverlays()
            var card = overlays.brbCard ?? MixOverlays.BRBCard()
            card.enabled = enabled ? true : nil
            overlays.brbCard = card
            scene.overlays = overlays
        }
        update(&liveScene)
        update(&draftScene)
    }

    /// Operator safety action: disarm both staged and on-air effects immediately.
    public mutating func hideFacade() {
        liveScene = liveScene.forFacadePersistence()
        draftScene = draftScene.forFacadePersistence()
    }

    public mutating func discardDraft() { draftScene = liveScene }
}
