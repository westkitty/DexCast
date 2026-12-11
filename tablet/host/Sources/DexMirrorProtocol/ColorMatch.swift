import Foundation

public struct FrameColorStats: Equatable {
    public var meanLuma: Double
    public var stdLuma: Double
    public var rGain: Double
    public var bGain: Double

    public init(meanLuma: Double, stdLuma: Double, rGain: Double, bGain: Double) {
        self.meanLuma = meanLuma
        self.stdLuma = stdLuma
        self.rGain = rGain
        self.bGain = bGain
    }
}

public enum ColorMatch {
    /// Contrast scales the signal around mid-gray. Brightness then aligns the mean.
    /// A nearly flat picture has too little detail for a reliable contrast estimate.
    public static func solve(target: FrameColorStats, reference: FrameColorStats, look: TileLook = TileLook()) -> TileLook {
        let values = [target.meanLuma, target.stdLuma, target.rGain, target.bGain,
                      reference.meanLuma, reference.stdLuma, reference.rGain, reference.bGain]
        guard values.allSatisfy(\.isFinite) else { return look }
        var result = look
        let contrast = target.stdLuma > 0.025 ? reference.stdLuma / target.stdLuma : 1
        result.contrast = min(1.8, max(0.55, contrast))
        let correctedMean = (target.meanLuma - 0.5) * result.contrast + 0.5
        result.brightness = min(0.4, max(-0.4, reference.meanLuma - correctedMean))
        let temperatureDifference = (reference.rGain - reference.bGain) - (target.rGain - target.bGain)
        result.warmth = min(0.75, max(-0.75, temperatureDifference))
        return result
    }
}
