#if os(macOS)
import Foundation
import CoreImage
import CoreMedia
import CoreVideo
import Metal
import QuartzCore
import DexMirrorProtocol

/// v8 Webcam Mixer: composes up to four inputs into one 1920×1080 BGRA frame with CoreImage on the GPU
/// (Apple's own framework: no third-party mixing code), with cut or fade between scenes.
final class MixerEngine {
    let width = MixGeometry.outputWidth
    let height = MixGeometry.outputHeight
    private let ctx: CIContext
    private lazy var overlays = MixerOverlays(width: width, height: height)
    private lazy var facade = FacadeRenderer(width: width, height: height)
    private var pool: CVPixelBufferPool?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private(set) var scene = MixScene()
    /// M03: per-slot framing from the tracker (render queue only).
    private var hueStarted: [Int: CFTimeInterval] = [:]
    var autoFraming: [Int: FramingTracker] = [:]
    /// The last frame we sent, held while a fade plays (retaining it keeps the pool from reusing it).
    private var lastRendered: CVPixelBuffer?
    private var fadeFrom: CVPixelBuffer?
    private var fadeStart: CFTimeInterval = 0
    let usesGPU: Bool

    init() {
        if let dev = MTLCreateSystemDefaultDevice() {
            ctx = CIContext(mtlDevice: dev, options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
            usesGPU = true
        } else {
            ctx = CIContext(options: [.cacheIntermediates: false])
            usesGPU = false
        }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]() as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
    }

    /// New layout/slots/program. Fades from the frame on air when the scene's transition is Fade.
    func setScene(_ next: MixScene, now: CFTimeInterval, take: Bool = false) {
        let facadeHidden = scene.overlays?.facade?.enabled == true &&
            (next.overlays?.facade?.enabled != true || next.overlays?.brbCard?.enabled == true)
        let fade = !facadeHidden && (take ? next.transition == .fade && scene != next : scene.shouldFade(to: next))
        if fade, let last = lastRendered {
            fadeFrom = last
            fadeStart = now
        } else if next.transition == .cut || facadeHidden {
            fadeFrom = nil
        }
        for slot in next.slots.indices {
            if next.look(slot).hueMotion == nil { hueStarted.removeValue(forKey: slot) }
            else if take || !scene.slots.indices.contains(slot) || scene.slots[slot] != next.slots[slot] ||
                        scene.look(slot).hueMotion != next.look(slot).hueMotion || hueStarted[slot] == nil {
                hueStarted[slot] = now
            }
        }
        scene = next
    }

    var fading: Bool { fadeFrom != nil }

    /// One output picture from whatever each input has right now. `frames(id)` = newest pixels and fill/fit.
    func compose(now: CFTimeInterval, holding: Set<String> = [], frames: (String) -> (CVPixelBuffer, Bool)?) -> CIImage {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var img = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: canvas)
        let order = scene.visibleSlots()
        let tiles = scene.tiles(width: Double(width), height: Double(height))
        for (i, slot) in order.enumerated() where i < tiles.count {
            guard let id = scene.slots[slot], let entry = frames(id) else { continue }
            let tile = tiles[i]
            // M03: auto framing (opt-in, on-device) adds zoom/pan on top of the user's own look. Never saved to the scene.
            var look = autoFraming[slot].map { $0.applied(to: scene.look(slot)) } ?? scene.look(slot)
            if look.hidden { continue }                                   // v8.8: hidden feed = black tile
            var placed = placeLook(CIImage(cvPixelBuffer: entry.0), look: look,
                                   mode: LookGeometry.mode(look, framing: scene.framing[slot], sourcePrefersFill: entry.1), in: tile.rect)
            if let motion = look.hueMotion, let began = hueStarted[slot] {
                look.hue = min(180, max(-180, look.hue + motion.offset(at: now - began)))
            }
            placed = grade(placed, look)
            if holding.contains(id) {
                let extent = placed.extent
                placed = placed.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 5])
                    .cropped(to: extent)
                    .applyingFilter("CIColorControls", parameters: [kCIInputBrightnessKey: -0.13, kCIInputSaturationKey: 0.7])
            }
            switch tile.clip {
            case .rect: img = placed.composited(over: img)
            case .diagonalA, .diagonalB: img = blendDiagonal(placed, over: img, sideA: tile.clip == .diagonalA)
            }
        }
        if let effect = facade.image(scene.overlays?.facade, now: now, covered: scene.overlays?.brbCard?.enabled == true) {
            img = effect.composited(over: img).cropped(to: canvas)
        }
        img = overlays.composite(scene.overlays, over: img)
        if let from = fadeFrom {
            let p = MixGeometry.fadeProgress(elapsed: now - fadeStart)
            if p >= 1 {
                fadeFrom = nil
            } else if let f = CIFilter(name: "CIDissolveTransition") {
                f.setValue(CIImage(cvPixelBuffer: from), forKey: kCIInputImageKey)
                f.setValue(img, forKey: kCIInputTargetImageKey)
                f.setValue(p, forKey: kCIInputTimeKey)
                if let out = f.outputImage { img = out.cropped(to: canvas) }
            }
        }
        return img
    }

    /// v8.4: keeps `image` only on one side of the slanted split line (a hard-edged gradient mask).
    /// v8.5: the line can be dragged/flipped, so the mask is rebuilt when it moves.
    private var maskCache: (top: Double, bottom: Double, image: CIImage)?
    private var diagonalMask: CIImage {
        let p = scene.currentParams
        let top = p.diagTop ?? MixGeometry.diagonalTop, bottom = p.diagBottom ?? MixGeometry.diagonalBottom
        if let c = maskCache, c.top == top, c.bottom == bottom { return c.image }
        let W = Double(width), H = Double(height)
        // Line from (top·W, top edge) to (bottom·W, bottom edge) in top-left coords = CI (top·W, H) -> (bottom·W, 0).
        let dx = (bottom - top) * W, dy = -H
        let len = (dx * dx + dy * dy).squareRoot()
        let nx = -dy / len, ny = dx / len          // normal pointing to the right side
        let cx = W * (top + bottom) / 2, cy = H / 2
        let f = CIFilter(name: "CILinearGradient")!
        f.setValue(CIVector(x: cx - nx * 0.75, y: cy - ny * 0.75), forKey: "inputPoint0")
        f.setValue(CIVector(x: cx + nx * 0.75, y: cy + ny * 0.75), forKey: "inputPoint1")
        f.setValue(CIColor(red: 1, green: 1, blue: 1), forKey: "inputColor0")   // left = side A
        f.setValue(CIColor(red: 0, green: 0, blue: 0), forKey: "inputColor1")
        let img = f.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        maskCache = (top, bottom, img)
        return img
    }

    private func blendDiagonal(_ image: CIImage, over base: CIImage, sideA: Bool) -> CIImage {
        let mask = sideA ? diagonalMask : diagonalMask.applyingFilter("CIColorInvert")
        let f = CIFilter(name: "CIBlendWithMask")!
        f.setValue(image, forKey: kCIInputImageKey)
        f.setValue(base, forKey: kCIInputBackgroundImageKey)
        f.setValue(mask, forKey: kCIInputMaskImageKey)
        return (f.outputImage ?? base).cropped(to: base.extent)
    }

    /// Scales `image` into `r` (top-left coordinates) and crops to it. CoreImage's origin is bottom-left.
    func place(_ image: CIImage, fills: Bool, in r: MixRect) -> CIImage {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return image }
        let t = fills ? MixGeometry.fill(sourceW: e.width, sourceH: e.height, in: r)
                      : MixGeometry.fit(sourceW: e.width, sourceH: e.height, in: r)
        let H = Double(height)
        let transform = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: t.w / e.width, y: t.h / e.height))
            .concatenating(CGAffineTransform(translationX: t.x, y: H - t.y - t.h))
        let clip = CGRect(x: r.x, y: H - r.y - r.h, width: r.w, height: r.h)
        return image.transformed(by: transform).cropped(to: clip)
    }

    /// v8.8: crop → rotate / flip → fit / fill / stretch → zoom → pan, then clip to the tile.
    /// With a default look this draws exactly what 0.8.7 drew (same fill/fit math, same clip).
    func placeLook(_ image: CIImage, look: TileLook, mode: LookFit, in r: MixRect) -> CIImage {
        let H = Double(height)
        let clip = CGRect(x: r.x, y: H - r.y - r.h, width: r.w, height: r.h)
        var img = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let sw = Double(img.extent.width), sh = Double(img.extent.height)
        guard sw > 0, sh > 0 else { return image }
        if look.rotation == 0, !look.flipH, !look.flipV, !look.hasCrop {
            // Unchanged path apart from zoom / pan (identical numbers to 0.8.7 when zoom = 1, pan = 0).
        } else {
            // Crop in source pixels (top-left fractions → CI bottom-left).
            let cx = look.cropLeft * sw, cyTop = look.cropTop * sh
            let cw = sw * max(0.1, 1 - look.cropLeft - look.cropRight), ch = sh * max(0.1, 1 - look.cropTop - look.cropBottom)
            img = img.cropped(to: CGRect(x: cx, y: sh - cyTop - ch, width: cw, height: ch))
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            // Rotate clockwise on screen = negative angle in CI (y up), then flips.
            var t = CGAffineTransform.identity
            if look.rotation != 0 { t = t.concatenating(CGAffineTransform(rotationAngle: -CGFloat(look.rotation) * .pi / 180)) }
            if look.flipH { t = t.concatenating(CGAffineTransform(scaleX: -1, y: 1)) }
            if look.flipV { t = t.concatenating(CGAffineTransform(scaleX: 1, y: -1)) }
            img = img.transformed(by: t)
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
        }
        let p = LookGeometry.placement(sourceW: sw, sourceH: sh, in: r, look: look, mode: mode)
        let drawn = img.transformed(by: CGAffineTransform(scaleX: p.scaleX, y: p.scaleY))
            .transformed(by: CGAffineTransform(translationX: p.x, y: H - p.y - p.drawnH))
        return drawn.cropped(to: clip)
    }

    /// v8.8: colour grading for one feed (brightness, contrast, saturation, gamma, hue, warmth, opacity).
    func grade(_ image: CIImage, _ look: TileLook) -> CIImage {
        var img = image
        let ext = image.extent
        if look.brightness != 0 || look.contrast != 1 || look.saturation != 1 {
            img = img.applyingFilter("CIColorControls", parameters: [
                kCIInputBrightnessKey: look.brightness, kCIInputContrastKey: look.contrast, kCIInputSaturationKey: look.saturation])
        }
        if look.gamma != 1 {
            // Slider up = lighter mid-tones, like a photo editor: output = input ^ (1 / gamma).
            img = img.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / look.gamma])
        }
        if look.hue != 0 {
            img = img.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: look.hue * .pi / 180])
        }
        if look.warmth != 0, let f = CIFilter(name: "CITemperatureAndTint") {
            f.setValue(img, forKey: kCIInputImageKey)
            f.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
            f.setValue(CIVector(x: 6500 - look.warmth * 2500, y: 0), forKey: "inputTargetNeutral")
            if let o = f.outputImage { img = o }
        }
        if look.opacity < 1 {
            let a = look.opacity
            img = img.applyingFilter("CIColorMatrix", parameters: [
                // CIColorMatrix works on un-premultiplied colour: scale only alpha (scaling RGB too darkened twice).
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a)])
        }
        return img.cropped(to: ext)
    }

    func matchColor(target: CVPixelBuffer, look: TileLook, reference: CVPixelBuffer, referenceLook: TileLook) -> TileLook? {
        let targetImage = CIImage(cvPixelBuffer: target)
        var baseline = look
        baseline.brightness = 0
        baseline.contrast = 1
        baseline.warmth = 0
        baseline.opacity = 1
        var referenceGrade = referenceLook
        referenceGrade.opacity = 1
        guard let targetStats = colorStats(grade(targetImage, baseline)),
              let referenceStats = colorStats(grade(CIImage(cvPixelBuffer: reference), referenceGrade)) else { return nil }
        return ColorMatch.solve(target: targetStats, reference: referenceStats, look: look)
    }

    private func colorStats(_ image: CIImage) -> FrameColorStats? {
        let edge = image.extent
        guard !edge.isEmpty else { return nil }
        let w = 32, h = 18
        let scaled = image.transformed(by: CGAffineTransform(translationX: -edge.minX, y: -edge.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / edge.width, y: CGFloat(h) / edge.height))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBytes { bytes in
            guard let address = bytes.baseAddress else { return }
            ctx.render(scaled, toBitmap: address, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
                       format: .RGBA8, colorSpace: colorSpace)
        }
        var luma = 0.0, squares = 0.0, red = 0.0, blue = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            luma += y; squares += y * y; red += r; blue += b
        }
        let count = Double(w * h), mean = luma / count
        let divisor = max(0.1, mean) * count
        return FrameColorStats(meanLuma: mean, stdLuma: sqrt(max(0, squares / count - mean * mean)),
                               rGain: red / divisor, bGain: blue / divisor)
    }

    /// Renders into a fresh IOSurface-backed buffer from the pool (what the virtual camera and preview get).
    func render(_ img: CIImage) -> CVPixelBuffer? {
        guard let pool = pool else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb) == kCVReturnSuccess, let out = pb else { return nil }
        ctx.render(img, to: out, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: colorSpace)
        lastRendered = out
        return out
    }
}
#endif
