#if os(macOS)
import Foundation
import CoreGraphics
import DexMirrorProtocol

// DexCast v7 (protocol 1.5 B): the phone as a touchpad and keyboard for the Mac.
// Called on the server queue. The pointer math is in DexMirrorProtocol (RemotePad, MacKeys) and unit-tested.

enum RemoteInput {
    /// Where we last put the pointer. Used for 0.5 s so quick moves don't read a stale location
    /// while earlier events are still queued on MacInput's queue.
    private static var last: (point: CGPoint, at: TimeInterval)?

    static func displayUnion() -> InputMath.Rect {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        if CGGetActiveDisplayList(16, &ids, &count) == .success, count > 0,
           let u = RemotePad.union(ids.prefix(Int(count)).map { InputTargets.bounds(display: $0) }) {
            return u
        }
        return InputTargets.bounds(display: CGMainDisplayID())
    }

    private static func current() -> CGPoint {
        let now = ProcessInfo.processInfo.systemUptime
        if let l = last, now - l.at < 0.5 { return l.point }
        return CGEvent(source: nil)?.location ?? .zero
    }

    private static func remember(_ p: CGPoint) { last = (p, ProcessInfo.processInfo.systemUptime) }

    static func pad(dx: Double, dy: Double) {
        let p = current()
        let n = RemotePad.move(x: Double(p.x), y: Double(p.y), dx: dx, dy: dy, bounds: displayUnion())
        let np = CGPoint(x: n.x, y: n.y)
        remember(np)
        MacInput.shared.mouse(phase: "move", at: np, button: "left")   // a drag while a button is held
    }

    static func click(button: String, phase: String) {
        let p = current()
        let b = button == "right" ? "right" : "left"
        switch phase {
        case "down": MacInput.shared.mouse(phase: "down", at: p, button: b)
        case "up": MacInput.shared.mouse(phase: "up", at: p, button: b)
        default:
            MacInput.shared.mouse(phase: "down", at: p, button: b)
            MacInput.shared.mouse(phase: "up", at: p, button: b)
        }
    }

    static func wheel(dx: Double, dy: Double) {
        let px = InputMath.wheelPixels(dx: dx, dy: dy, bounds: InputTargets.bounds(display: CGMainDisplayID()))
        MacInput.shared.wheel(dx: px.dx, dy: px.dy, at: current())
    }

    static func text(_ s: String) { MacInput.shared.typeText(s) }

    static func key(_ name: String) {
        guard let p = MacKeys.press(for: name) else { return }
        MacInput.shared.keyPress(p)
    }

    static func forget() { last = nil }
}
#endif
