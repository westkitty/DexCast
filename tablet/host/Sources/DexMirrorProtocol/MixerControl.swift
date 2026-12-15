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

    public init(available: Bool? = nil, layout: String? = nil, program: Int? = nil,
                slots: [Slot]? = nil, zoomOutput: Bool? = nil, preview: Bool? = nil,
                privacy: Bool? = nil, output: String? = nil, outputKind: String? = nil) {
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

    public init(action: String? = nil, layout: String? = nil, slot: Int? = nil, enabled: Bool? = nil) {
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
