#if os(macOS)
import Foundation
import AppKit
import ScreenCaptureKit
import DexMirrorProtocol

struct DisplayInfo {
    let stream: UInt8
    let displayID: CGDirectDisplayID
    let name: String
    let pixelWidth: Int
    let pixelHeight: Int
    let builtin: Bool
    let scDisplay: SCDisplay

    var wire: ControlMessage.Display {
        .init(stream: stream, name: name, width: pixelWidth, height: pixelHeight, builtin: builtin)
    }
}

enum DisplayCatalog {
    /// Stream 0 is the built-in screen and stream 1 the first external screen.
    /// With the lid closed (no built-in screen), the first display becomes stream 0.
    static func load() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let names: [CGDirectDisplayID: String] = await MainActor.run {
            var m: [CGDirectDisplayID: String] = [:]
            for s in NSScreen.screens {
                if let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    m[CGDirectDisplayID(n.uint32Value)] = s.localizedName
                }
            }
            return m
        }
        let sorted = content.displays.sorted { a, b in
            let ab = CGDisplayIsBuiltin(a.displayID) != 0, bb = CGDisplayIsBuiltin(b.displayID) != 0
            if ab != bb { return ab }
            return a.displayID < b.displayID
        }
        var out: [DisplayInfo] = []
        for (i, d) in sorted.prefix(2).enumerated() {
            let mode = CGDisplayCopyDisplayMode(d.displayID)
            let w = mode?.pixelWidth ?? d.width
            let h = mode?.pixelHeight ?? d.height
            let builtin = CGDisplayIsBuiltin(d.displayID) != 0
            out.append(DisplayInfo(stream: UInt8(i), displayID: d.displayID,
                                   name: names[d.displayID] ?? (builtin ? "Built-in Display" : "External Display"),
                                   pixelWidth: w, pixelHeight: h, builtin: builtin, scDisplay: d))
        }
        return out
    }
}
#endif
