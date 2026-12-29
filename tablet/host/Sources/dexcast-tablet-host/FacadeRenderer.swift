#if os(macOS)
import Foundation
import CoreGraphics
import CoreImage
import CoreText
import DexMirrorProtocol

/// Native adaptation of Dex-Facade's transparent, low-motion composition.
/// Renders at half resolution and at most eight distinct images per second.
/// No WebView, network, scripts, timers, camera access, or external dependencies.
final class FacadeRenderer {
    private let width: Int
    private let height: Int
    private var clock = FacadeClock()
    private var lastSettings: FacadeSettings?
    private var lastBucket: Double?
    private var cached: CIImage?
    private var asset: CGImage?

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func image(_ settings: FacadeSettings?, now: Double, covered: Bool) -> CIImage? {
        guard let settings, settings.enabled, !covered else {
            clock = FacadeClock()
            cached = nil; lastSettings = nil; lastBucket = nil; asset = nil
            return nil
        }
        let elapsed = clock.elapsed(settings, now: now)
        let bucket = floor(elapsed * 8) / 8
        if settings == lastSettings, bucket == lastBucket { return cached }
        if settings.imagePath != lastSettings?.imagePath {
            asset = MixerOverlays.png(settings.imagePath)
        }
        lastSettings = settings; lastBucket = bucket
        let w = max(1, width / 2), h = max(1, height / 2)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            cached = nil; return nil
        }
        let W = CGFloat(w), H = CGFloat(h)
        let green = CGColor(red: 0.49, green: 1, blue: 0.70, alpha: 1)
        let pale = CGColor(red: 0.87, green: 1, blue: 0.91, alpha: 1)
        let glass = CGColor(red: 0.025, green: 0.07, blue: 0.05, alpha: 0.73)
        let line = CGColor(red: 0.49, green: 1, blue: 0.70, alpha: 0.32)
        let bounds = CGRect(x: 0, y: 0, width: W, height: H)
        ctx.clear(bounds)
        if let gradient = CGGradient(colorsSpace: cs, colors: [
            CGColor(red: 0.015, green: 0.06, blue: 0.04, alpha: settings.faceSafe ? 0 : 0.10),
            CGColor(red: 0.015, green: 0.06, blue: 0.04, alpha: 0.46)
        ] as CFArray, locations: [0, 1]) {
            // The inner disk covers the center in face-safe mode with exact zero alpha.
            let center = CGPoint(x: W / 2, y: H / 2)
            ctx.drawRadialGradient(gradient, startCenter: center, startRadius: min(W, H) * 0.34,
                                   endCenter: center, endRadius: (W * W + H * H).squareRoot() * 0.51,
                                   options: [.drawsAfterEndLocation, .drawsBeforeStartLocation])
        }
        let rw = W * 0.22, rh = rw * 0.56
        let margin = W * 0.022
        for x in [margin, W - margin - rw] {
            let r = CGRect(x: x, y: H - margin - rh, width: rw, height: rh)
            panel(r, ctx, glass: glass, border: line)
            let inner = r.insetBy(dx: 3, dy: 3)
            ctx.saveGState()
            ctx.clip(to: inner)
            if let asset {
                let scale = min(inner.width / CGFloat(asset.width), inner.height / CGFloat(asset.height))
                let size = CGSize(width: CGFloat(asset.width) * scale, height: CGFloat(asset.height) * scale)
                ctx.setAlpha(0.9)
                ctx.draw(asset, in: CGRect(x: inner.midX - size.width / 2, y: inner.midY - size.height / 2,
                                           width: size.width, height: size.height))
                ctx.setAlpha(1)
            }
            ctx.setFillColor(CGColor(red: 0.49, green: 1, blue: 0.70, alpha: 0.10))
            stride(from: inner.minY, through: inner.maxY, by: 3).forEach {
                ctx.fill(CGRect(x: inner.minX, y: $0, width: inner.width, height: 1))
            }
            // Subtle continuous sweep; no flashes or sudden full-frame brightness changes.
            let phase = CGFloat(bucket.truncatingRemainder(dividingBy: 8) / 8)
            ctx.setFillColor(CGColor(red: 0.49, green: 1, blue: 0.70, alpha: 0.18))
            ctx.fill(CGRect(x: inner.minX, y: inner.minY + phase * max(0, inner.height - 4),
                            width: inner.width, height: 4))
            ctx.restoreGState()
        }

        let c = settings.cue(at: bucket)
        let top = CGRect(x: W * 0.28, y: H - margin - H * 0.115, width: W * 0.44, height: H * 0.115)
        panel(top, ctx, glass: glass, border: line)
        text(c.title.uppercased(), in: ctx, rect: top, y: top.minY + top.height * 0.50,
             size: H * 0.038, color: green)
        text(c.subtitle, in: ctx, rect: top, y: top.minY + top.height * 0.16,
             size: H * 0.022, color: pale)

        let bottom = CGRect(x: W * 0.32, y: H * 0.045, width: W * 0.36, height: max(6, H * 0.018))
        panel(bottom, ctx, glass: glass, border: line)
        let breath = 0.20 + 0.75 * (0.5 - 0.5 * cos(bucket * .pi / 4))
        ctx.setFillColor(green)
        ctx.fill(CGRect(x: bottom.minX + 2, y: bottom.minY + 2,
                        width: max(1, (bottom.width - 4) * CGFloat(breath)), height: bottom.height - 4))
        text(settings.stage.title + (settings.paused ? " · Paused" : ""), in: ctx,
             rect: CGRect(x: margin, y: 0, width: W * 0.25, height: H * 0.06),
             y: H * 0.035, size: H * 0.020, color: pale)

        cached = ctx.makeImage().map {
            CIImage(cgImage: $0).transformed(by: CGAffineTransform(scaleX: CGFloat(width) / W,
                                                                  y: CGFloat(height) / H))
                .cropped(to: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
        }
        return cached
    }

    private func panel(_ r: CGRect, _ ctx: CGContext, glass: CGColor, border: CGColor) {
        let path = CGPath(roundedRect: r, cornerWidth: 7, cornerHeight: 7, transform: nil)
        ctx.addPath(path); ctx.setFillColor(glass); ctx.fillPath()
        ctx.addPath(path); ctx.setStrokeColor(border); ctx.setLineWidth(1); ctx.strokePath()
    }

    private func text(_ value: String, in ctx: CGContext, rect: CGRect, y: CGFloat,
                      size: CGFloat, color: CGColor) {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        let full = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attrs))
        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attrs))
        let line = CTLineCreateTruncatedLine(full, Double(max(4, rect.width - 10)), .end, ellipsis) ?? full
        let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        ctx.textPosition = CGPoint(x: rect.midX - tw / 2, y: y)
        CTLineDraw(line, ctx)
    }
}
#endif
