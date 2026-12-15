public struct MixerState: Codable, Equatable {
    public struct Slot: Codable, Equatable {
        public var index: Int?
        public var name: String?
        public var hidden: Bool?

        public init(index: Int? = nil, name: String? = nil, hidden: Bool? = nil) {
            self.index = index
            self.name = name
            self.hidden = hidden
        }
    }

    public var available: Bool?
    public var layout: String?
    public var program: Int?
    public var slots: [Slot]?
    public var zoomOutput: Bool?
    public var preview: Bool?
    /// Confidence release: privacy card on air (Q19), and the output truth (C04) for remote displays.
    public var privacy: Bool?
    public var output: String?
    public var outputKind: String?
    /// M06: saved scenes the deck can recall (pinned first, at most `maxScenes`), the one on air, and recording.
    public var scenes: [SceneRef]?
    public var liveScene: String?
    public var recording: Bool?
    /// The id of the last command this state answers (the deck shows it as confirmed).
    public var ack: String?
    public static let maxScenes = 12

    public struct SceneRef: Codable, Equatable {
        public var id: String
        public var name: String
        public init(id: String, name: String) { self.id = id; self.name = name }
    }

    public init(available: Bool? = nil, layout: String? = nil, program: Int? = nil,
                slots: [Slot]? = nil, zoomOutput: Bool? = nil, preview: Bool? = nil,
                privacy: Bool? = nil, output: String? = nil, outputKind: String? = nil,
                scenes: [SceneRef]? = nil, liveScene: String? = nil, recording: Bool? = nil, ack: String? = nil) {
        self.scenes = scenes; self.liveScene = liveScene; self.recording = recording; self.ack = ack
        self.available = available
        self.layout = layout
        self.program = program
        self.slots = slots
        self.zoomOutput = zoomOutput
        self.preview = preview
        self.privacy = privacy
        self.output = output
        self.outputKind = outputKind
    }
}

public struct MixerCommand: Codable, Equatable {
    public static let feature = "mixer-controls"
    public var action: String?
    public var layout: String?
    public var slot: Int?
    public var enabled: Bool?
    /// M06: a saved scene's id for "recallScene"; a marker name for "addMarker" (optional).
    public var scene: String?
    public var name: String?
    /// Echoed back as MixerState.ack once the mixer has handled the command.
    public var id: String?

    public init(action: String? = nil, layout: String? = nil, slot: Int? = nil, enabled: Bool? = nil,
                scene: String? = nil, name: String? = nil, id: String? = nil) {
        self.scene = scene; self.name = name; self.id = id
        self.action = action
        self.layout = layout
        self.slot = slot
        self.enabled = enabled
    }

    public var isValid: Bool {
        switch action {
        case "setLayout": return layout.flatMap(MixLayout.init(rawValue:)) != nil
        case "makeMain", "toggleHide": return slot.map { (0..<MixScene.slotCount).contains($0) } ?? false
        case "setZoomOutput", "setPrivacy": return enabled != nil
        case "recallScene": return !(scene ?? "").isEmpty && (scene ?? "").count <= 64
        case "addMarker": return (name ?? "").count <= 80
        default: return false
        }
    }

    @discardableResult
    public func apply(to scene: inout MixScene) -> Bool {
        guard isValid else { return false }
        switch action {
        case "setLayout":
            guard let layout, let value = MixLayout(rawValue: layout), value != scene.layout else { return false }
            scene.layout = value
        case "makeMain":
            guard let slot, scene.layout.hasMain, scene.slots.indices.contains(slot), scene.slots[slot] != nil else { return false }
            TileAssign.makeMain(&scene, slot: slot)
        case "toggleHide":
            guard let slot, scene.slots.indices.contains(slot), scene.slots[slot] != nil else { return false }
            var look = scene.look(slot)
            look.hidden.toggle()
            scene.setLook(slot, look)
        default: return false
        }
        return true
    }
}
