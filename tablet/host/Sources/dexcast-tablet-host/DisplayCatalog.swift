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
    /// v5 window casting: when set, this stream shows one window instead of the whole display.
    var scWindow: SCWindow? = nil

    var windowID: CGWindowID? { scWindow?.windowID }

    /// Where tablet input for this stream lands, in global points.
    var inputBounds: InputMath.Rect {
        if let id = windowID, let r = InputTargets.bounds(window: id) { return r }
        return InputTargets.bounds(display: displayID)
    }

    var wire: ControlMessage.Display {
        let b = CGDisplayBounds(displayID)      // v8.11: arrangement, for directional swipes on the tablet
        return .init(stream: stream, name: name, width: pixelWidth, height: pixelHeight, builtin: builtin,
                     frameX: Double(b.origin.x), frameY: Double(b.origin.y), frameW: Double(b.size.width), frameH: Double(b.size.height))
    }
}

enum DisplayCatalog {
    /// v4 Extend: this display (the virtual tablet display) becomes stream 0.
    static var preferredID: CGDirectDisplayID?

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
        let preferred = preferredID
        let sorted = content.displays.sorted { a, b in
            if let p = preferred, a.displayID == p || b.displayID == p { return a.displayID == p }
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
        // v5: cast one window as stream 0 (picked in the DexCast app).
        if let wid = CastSelection.windowID {
            if let w = content.windows.first(where: { $0.windowID == wid }), let base = out.first {
                let scale = await MainActor.run { () -> CGFloat in
                    NSScreen.screens.first { $0.frame.intersects(w.frame) }?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
                }
                let pw = max(64, Int(w.frame.width * scale)) & ~1, ph = max(64, Int(w.frame.height * scale)) & ~1
                let app = w.owningApplication?.applicationName ?? "Window"
                let title = (w.title ?? "").isEmpty ? app : "\(app) — \(w.title!)"
                out[0] = DisplayInfo(stream: 0, displayID: base.displayID, name: String(title.prefix(60)),
                                     pixelWidth: pw, pixelHeight: ph, builtin: false, scDisplay: base.scDisplay, scWindow: w)
            } else {
                CastSelection.windowID = nil
                Status.emit(["event": "cast-target", "window": 0, "message": "That window is gone; showing the screen again."])
            }
        }
        return out
    }

    /// Windows worth casting (normal layer, on screen, a reasonable size), for `--list-windows`.
    static func castableWindows() async throws -> [[String: Any]] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let me = ProcessInfo.processInfo.processIdentifier
        return content.windows.filter { w in
            w.windowLayer == 0 && w.frame.width >= 120 && w.frame.height >= 90 && w.owningApplication?.processID != me
        }.map { w in
            ["id": Int(w.windowID), "app": w.owningApplication?.applicationName ?? "", "title": w.title ?? "",
             "width": Int(w.frame.width), "height": Int(w.frame.height)]
        }
    }
}
#endif
