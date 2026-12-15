import Foundation

/// v8.3.1: AppKit may only be touched on the main thread. Network, session and capture callbacks run on
/// other queues, so every UI helper calls `UIGuard.main(_:)` (hops if needed) or `UIGuard.check(_:)`.
enum UIGuard {
    /// Off-main UI calls seen (a self-test asserts this stays 0 when it drives the callback chains).
    private static let lock = NSLock()
    private static var _violations: [String] = []
    static var violations: [String] { lock.lock(); defer { lock.unlock() }; return _violations }

    /// Runs `body` on the main thread: now if already there, otherwise asynchronously (never blocks the caller's queue).
    static func main(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    /// Call at the top of a function that touches AppKit. Off the main thread it records the mistake instead of
    /// letting AppKit raise an exception; DEXCAST_STRICT_UI=1 traps so tests catch it with a stack.
    @discardableResult
    static func check(_ what: String) -> Bool {
        if Thread.isMainThread { return true }
        lock.lock(); _violations.append(what); lock.unlock()
        if ProcessInfo.processInfo.environment["DEXCAST_STRICT_UI"] == "1" { dispatchPrecondition(condition: .onQueue(.main)) }
        return false
    }
}
