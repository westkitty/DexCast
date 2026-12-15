#if os(macOS)
import AVFoundation
import CoreVideo
import QuartzCore
import DexMirrorProtocol

/// M09: encodes mixer pixel buffers (the program, or one camera) to an H.264 .mov.
/// The writer is created at the first frame so each file keeps its source's own size (capped at 1920 wide).
final class PixelRecorder {
    let url: URL
    private let q: DispatchQueue
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var last = CMTime.invalid
    private(set) var frames = 0
    private(set) var dropped = 0
    private var failed: String?

    init(url: URL, queue: DispatchQueue) { self.url = url; q = queue }

    private func begin(_ pb: CVPixelBuffer) -> Bool {
        var w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if w > 1920 { h = h * 1920 / w; w = 1920 }
        w -= w % 2; h -= h % 2
        guard w > 0, h > 0 else { return false }
        do {
            let wr = try AVAssetWriter(outputURL: url, fileType: .mov)
            let bitrate = min(12_000_000, max(2_000_000, w * h * 4))
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: 30,
                                                  AVVideoMaxKeyFrameIntervalKey: 60],
            ])
            i.expectsMediaDataInRealTime = true
            guard wr.canAdd(i) else { return false }
            wr.add(i)
            let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: nil)
            guard wr.startWriting() else { failed = wr.error?.localizedDescription; return false }
            wr.startSession(atSourceTime: .zero)
            writer = wr; input = i; adaptor = a
            return true
        } catch { failed = error.localizedDescription; return false }
    }

    /// `t` is seconds since the session's first frame. Must be called on the session's queue.
    func append(_ pb: CVPixelBuffer, t: Double) {
        guard failed == nil else { return }
        if writer == nil, !begin(pb) { return }
        let pts = CMTime(seconds: max(0, t), preferredTimescale: 600)
        if last.isValid && CMTimeCompare(pts, last) <= 0 { return }
        guard let i = input, i.isReadyForMoreMediaData, let a = adaptor else { dropped += 1; return }
        if a.append(pb, withPresentationTime: pts) { last = pts; frames += 1 } else { dropped += 1 }
    }

    func finish(_ done: @escaping (_ ok: Bool, _ error: String?) -> Void) {
        guard let w = writer, w.status == .writing else {
            if writer == nil { try? FileManager.default.removeItem(at: url) }
            done(false, failed ?? (writer == nil ? "no frames arrived" : w0Error())); return
        }
        input?.markAsFinished()
        if last.isValid { w.endSession(atSourceTime: last) }
        w.finishWriting { done(w.status == .completed, w.error?.localizedDescription) }
    }
    private func w0Error() -> String { writer?.error?.localizedDescription ?? "the writer stopped" }
}

/// M09: one studio session = a folder with the program, any chosen camera feeds and session.dexcast.json.
/// Feeds are written only when they deliver a new frame; nothing here touches what the call receives.
final class StudioRecording {
    let folder: URL
    private(set) var manifest: RecordingManifest
    private var recorders: [String: PixelRecorder] = [:]
    private var lastFeed: [String: CFTimeInterval] = [:]
    private var t0: CFTimeInterval?
    let q = DispatchQueue(label: "dexcast.studio-recording", qos: .utility)
    private(set) var finished = false
    let feeds: [String]
    var startedHost: CFTimeInterval? { q.sync { t0 } }

    /// feeds: (source id, label) of the cameras to record individually.
    init(name: String, program: Bool, feeds: [(String, String)]) throws {
        let base = ClipRecorder.folder
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let clean = FileTransfer.sanitizeName(name.isEmpty ? "Studio" : name)
        let dirName = FileTransfer.uniqueName(RecordingName.make(source: clean, date: Date(), ext: "session")) {
            FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path)
        }
        folder = base.appendingPathComponent(dirName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var files: [RecordingManifest.File] = []
        if program { files.append(.init(name: "Program.mov", role: "program", label: "Program (what the call sees)")) }
        for (k, f) in feeds.enumerated() {
            let fname = FileTransfer.sanitizeName("Camera \(k + 1) - \(f.1).mov")
            files.append(.init(name: fname, role: "camera", label: f.1))
        }
        self.feeds = feeds.map(\.0)
        manifest = RecordingManifest(session: name.isEmpty ? dirName : name, source: "Webcam Mixer", files: files, startedAt: Date(), audio: false)
        manifest.note = "Video only: the mixer does not record sound."
        if program { recorders["program"] = PixelRecorder(url: folder.appendingPathComponent("Program.mov"), queue: q) }
        for (k, f) in feeds.enumerated() {
            recorders[f.0] = PixelRecorder(url: folder.appendingPathComponent(files[k + (program ? 1 : 0)].name), queue: q)
        }
        writeManifest()
    }

    private var manifestURL: URL { folder.appendingPathComponent(RecordingManifest.sessionFileName) }
    private func writeManifest() { if let d = manifest.encoded() { try? d.write(to: manifestURL, options: .atomic) } }

    /// Called from the mixer's render queue; the encoding work happens on this session's queue.
    func program(_ pb: CVPixelBuffer, now: CFTimeInterval) {
        q.async { [self] in
            guard !finished, let r = recorders["program"] else { return }
            if t0 == nil { t0 = now; manifest.startedAt = Date(); writeManifest() }
            r.append(pb, t: now - t0!)
        }
    }
    func feed(_ id: String, _ pb: CVPixelBuffer, frameTime: CFTimeInterval, now: CFTimeInterval) {
        q.async { [self] in
            guard !finished, let r = recorders[id], lastFeed[id] != frameTime else { return }
            lastFeed[id] = frameTime
            if t0 == nil { t0 = now; manifest.startedAt = Date(); writeManifest() }
            r.append(pb, t: now - t0!)
        }
    }

    func mark(_ name: String?) -> RecordingMarker? {
        q.sync {
            guard !finished, let t = t0 else { return nil }
            let m = manifest.addMarker(at: CACurrentMediaTime() - t, name: name)
            writeManifest()
            return m
        }
    }

    var elapsed: Double { q.sync { t0.map { CACurrentMediaTime() - $0 } ?? 0 } }

    func finish(_ done: @escaping (_ ok: Bool, _ message: String) -> Void) {
        q.async { [self] in
            guard !finished else { return }
            finished = true
            let duration = t0.map { CACurrentMediaTime() - $0 }
            let group = DispatchGroup()
            var problems: [String] = []
            let lock = NSLock()
            for (id, r) in recorders {
                group.enter()
                r.finish { ok, err in
                    if !ok { lock.lock(); problems.append("\(id == "program" ? "Program" : id): \(err ?? "failed")"); lock.unlock() }
                    group.leave()
                }
            }
            group.notify(queue: q) { [self] in
                // Files with no frames were removed; list only what exists.
                manifest.files = manifest.files.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.name).path) }
                if problems.isEmpty && !manifest.files.isEmpty { manifest.finish(at: Date(), duration: duration) }
                else { manifest.note = ([manifest.note ?? ""] + problems).filter { !$0.isEmpty }.joined(separator: " · ") }
                writeManifest()
                let ok = !manifest.files.isEmpty
                done(ok, ok ? "Saved \(manifest.files.count) file\(manifest.files.count == 1 ? "" : "s") in Movies/DexCast/\(folder.lastPathComponent)"
                         + (problems.isEmpty ? "" : " (some files had problems)")
                     : "Nothing was recorded: \(problems.first ?? "no frames arrived")")
            }
        }
    }
}
#endif
