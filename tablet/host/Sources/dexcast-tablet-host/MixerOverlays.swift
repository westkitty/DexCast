#if os(macOS)
import CoreImage
import CoreText
import DexMirrorProtocol
import ImageIO
import UniformTypeIdentifiers

/// Renders static overlays once per scene edit. The mixer composites the result over camera tiles.
final class MixerOverlays {
    private let canvas: CGRect
    private var settings: MixOverlays?
    private var image: CIImage?

    init(width: Int, height: Int) {
        canvas = CGRect(x: 0, y: 0, width: width, height: height)
    }

    func composite(_ overlays: MixOverlays?, over base: CIImage) -> CIImage {
        if settings != overlays {
            settings = overlays
            image = overlays.flatMap(makeImage)
        }
        return image?.composited(over: base).cropped(to: canvas) ?? base
    }

    private func makeImage(_ overlays: MixOverlays) -> CIImage? {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let secondary = CGColor(red: 0.84, green: 0.89, blue: 0.96, alpha: 1)
        if let card = overlays.brbCard, card.enabled == true {
            ctx.setFillColor(CGColor(red: 0.07, green: 0.11, blue: 0.17, alpha: 1))
            ctx.fill(canvas)
            centeredLine(text(card.headline, default: "Be right back"), in: ctx, y: canvas.midY + 16,
                         size: 78, color: white)
            centeredLine(text(card.subtext, default: " "), in: ctx, y: canvas.midY - 52,
                         size: 34, color: secondary)
        } else {
            if let watermark = overlays.watermark, let png = Self.png(watermark.path) {
                let fraction = clamp(watermark.scale, min: 0.04, max: 0.4, fallback: 0.16)
                let ratio = min(canvas.width * fraction / CGFloat(png.width), canvas.height * 0.35 / CGFloat(png.height))
                let frame = corner(watermark.corner ?? .topRight,
                                   size: CGSize(width: CGFloat(png.width) * ratio, height: CGFloat(png.height) * ratio))
                ctx.setAlpha(clamp(watermark.opacity, min: 0, max: 1, fallback: 0.8))
                ctx.draw(png, in: frame)
                ctx.setAlpha(1)
            }
            if let lower = overlays.lowerThird {
                let title = text(lower.title, default: "")
                let subtitle = text(lower.subtitle, default: "")
                if !title.isEmpty || !subtitle.isEmpty {
                    let frame = corner(lower.corner ?? .bottomLeft, size: CGSize(width: 640, height: 132))
                    ctx.setFillColor(CGColor(red: 0.07, green: 0.11, blue: 0.17, alpha: 0.93))
                    ctx.fill(frame)
                    let x = frame.minX + 28
                    drawLine(title, in: ctx, x: x, y: frame.minY + (subtitle.isEmpty ? 50 : 75), maxWidth: 584,
                             size: 41, color: white)
                    drawLine(subtitle, in: ctx, x: x, y: frame.minY + 30, maxWidth: 584, size: 26, color: secondary)
                }
            }
        }
        return ctx.makeImage().map { CIImage(cgImage: $0) }
    }

    static func png(_ path: String?) -> CGImage? {
        guard let path, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let bytes = values.fileSize, bytes <= 16 * 1_024 * 1_024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source), type as String == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int, (1...4_096).contains(w),
              let h = properties[kCGImagePropertyPixelHeight] as? Int, (1...4_096).contains(h)
        else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1_200,
        ] as CFDictionary)
    }

    private func corner(_ corner: PipCorner, size: CGSize) -> CGRect {
        let x = corner == .bottomLeft || corner == .topLeft ? 44 : canvas.width - size.width - 44
        let y = corner == .bottomLeft || corner == .bottomRight ? 44 : canvas.height - size.height - 44
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    private func text(_ input: String?, default fallback: String) -> String {
        let line = input?.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return String((line?.isEmpty == false ? line! : fallback).prefix(240))
    }

    private func clamp(_ number: Double?, min: Double, max: Double, fallback: Double) -> CGFloat {
        let value = number ?? fallback
        return CGFloat(value.isFinite ? Swift.min(max, Swift.max(min, value)) : fallback)
    }

    private func centeredLine(_ text: String, in ctx: CGContext, y: CGFloat, size: CGFloat, color: CGColor) {
        drawLine(text, in: ctx, x: 0, y: y, maxWidth: canvas.width - 180, size: size, color: color, centered: true)
    }

    private func drawLine(_ text: String, in ctx: CGContext, x: CGFloat, y: CGFloat, maxWidth: Double,
                          size: CGFloat, color: CGColor, centered: Bool = false) {
        guard !text.isEmpty else { return }
        let font = CTFontCreateUIFontForLanguage(.system, size, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]
        func line(_ value: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attributes))
        }
        let full = line(text)
        let fitted = CTLineCreateTruncatedLine(full, maxWidth, .end, line("…")) ?? full
        let width = CTLineGetTypographicBounds(fitted, nil, nil, nil)
        ctx.textPosition = CGPoint(x: centered ? (canvas.width - width) / 2 : x, y: y)
        CTLineDraw(fitted, ctx)
    }
}
#endif
