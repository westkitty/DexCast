#if os(macOS)
import AppKit

/// v8.10: native SF Symbols in status lines (instead of emoji), tinted, with a plain-text fallback.
enum Symbols {
    static func image(_ name: String, _ color: NSColor, pointSize: CGFloat, label: String? = nil) -> NSImage? {
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: label) else { return nil }
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return base.withSymbolConfiguration(config) ?? base
    }

    /// "[symbol] text" as one attributed string; the symbol sits on the text's baseline. No symbol → just the text.
    static func line(_ symbol: String, _ color: NSColor, _ text: String, font: NSFont,
                     textColor: NSColor = .labelColor, symbolScale: CGFloat = 1) -> NSAttributedString {
        let out = NSMutableAttributedString()
        if let img = image(symbol, color, pointSize: font.pointSize * symbolScale) {
            let a = NSTextAttachment()
            a.image = img
            let h = img.size.height, w = img.size.width
            a.bounds = NSRect(x: 0, y: (font.capHeight - h) / 2, width: w, height: h)
            out.append(NSAttributedString(attachment: a))
            out.append(NSAttributedString(string: " "))
        }
        out.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: textColor]))
        return out
    }
}
#endif
