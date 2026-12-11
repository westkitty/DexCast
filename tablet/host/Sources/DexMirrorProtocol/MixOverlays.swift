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

    public init(lowerThird: LowerThird? = nil, watermark: Watermark? = nil, brbCard: BRBCard? = nil) {
        self.lowerThird = lowerThird
        self.watermark = watermark
        self.brbCard = brbCard
    }
}
