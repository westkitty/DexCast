import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// v8.3.2: only ONE DexCast process feeds the Mac's virtual camera at a time.
///
/// OBS Virtual Camera's sink takes frames from the most recent client only, and when any client stops
/// it falls back to its placeholder ("OBS background") until a client starts again. Two DexCast windows
/// feeding it at once therefore flicker between pictures, and closing either one blanks Zoom.
/// An advisory file lock (flock, released automatically if the process dies) decides who feeds.
public final class FeedLock {
    public let path: String
    private var fd: Int32 = -1

    public static var defaultPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return home + "/Library/Application Support/DexCast/runtime/vcam-feed.lock"
    }

    public init(path: String = FeedLock.defaultPath) { self.path = path }
    deinit { release() }

    public var held: Bool { fd >= 0 }

    /// True when this object now holds the lock (or already did). `owner` is shown to other processes.
    /// If the lock file can't be created at all, feeding is allowed (never block the camera on a disk problem).
    @discardableResult
    public func acquire(owner: String) -> Bool {
        if fd >= 0 { return true }
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        let f = open(path, O_RDWR | O_CREAT, 0o600)
        guard f >= 0 else { return true }
        if flock(f, LOCK_EX | LOCK_NB) != 0 { close(f); return false }
        _ = ftruncate(f, 0)
        let bytes = Array(owner.utf8)
        _ = bytes.withUnsafeBufferPointer { pwrite(f, $0.baseAddress, $0.count, 0) }
        fd = f
        return true
    }

    public func release() {
        guard fd >= 0 else { return }
        _ = flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    /// Who feeds the camera right now (nil = nobody).
    public static func currentOwner(path: String = FeedLock.defaultPath) -> String? {
        let f = open(path, O_RDONLY)
        guard f >= 0 else { return nil }
        defer { close(f) }
        if flock(f, LOCK_SH | LOCK_NB) == 0 { _ = flock(f, LOCK_UN); return nil }   // free
        var buf = [UInt8](repeating: 0, count: 256)
        let n = buf.withUnsafeMutableBufferPointer { pread(f, $0.baseAddress, $0.count, 0) }
        let s = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
        return s.isEmpty ? "another DexCast window" : s
    }
}
