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
    private var pool: CVPixelBufferPool?
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private(set) var scene = MixScene()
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
    func setScene(_ next: MixScene, now: CFTimeInterval) {
        if scene.shouldFade(to: next), let last = lastRendered {
            fadeFrom = last
            fadeStart = now
        } else if next.transition == .cut {
            fadeFrom = nil
        }
        scene = next
    }

    var fading: Bool { fadeFrom != nil }

    /// One output picture from whatever each input has right now. `frames(id)` = newest pixels and fill/fit.
    func compose(now: CFTimeInterval, frames: (String) -> (CVPixelBuffer, Bool)?) -> CIImage {
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        var img = CIImage(color: CIColor(red: 0, green: 0, blue: 0)).cropped(to: canvas)
        let order = scene.visibleSlots()
        let tiles = scene.tiles(width: Double(width), height: Double(height))
        for (i, slot) in order.enumerated() where i < tiles.count {
            guard let id = scene.slots[slot], let entry = frames(id) else { continue }
            let tile = tiles[i]
            let placed = place(CIImage(cvPixelBuffer: entry.0), fills: scene.fills(slot: slot, sourcePrefersFill: entry.1), in: tile.rect)
            switch tile.clip {
            case .rect: img = placed.composited(over: img)
            case .diagonalA, .diagonalB: img = blendDiagonal(placed, over: img, sideA: tile.clip == .diagonalA)
            }
        }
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
