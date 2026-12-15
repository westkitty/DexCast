#if os(macOS)
import AppKit
import AVFoundation
import DexMirrorProtocol

/// Q35: a local microphone check. Listens only while this window is open, shows the real level and peak,
/// and can record five seconds into memory and play them back. Nothing is sent to a call or written to disk;
/// the clip is discarded when the window closes. It cannot tell whether a call app hears you: it says so.
final class AudioTestWindow: NSObject, NSWindowDelegate {
    static let shared = AudioTestWindow()
    private var window: NSWindow?
    private let engine = AVAudioEngine()
    private var player: AVAudioPlayerNode?
    private let meter = NSLevelIndicator()
    private let peakLabel = NSTextField(labelWithString: "")
    private let deviceLabel = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let recordButton = NSButton(title: "Record 5 Seconds and Play Back", target: nil, action: nil)
    private var peak: Float = 0
    /// Guards clip and capturing: the tap runs on an audio thread.
    private let clipLock = NSLock()
    private var clip: [AVAudioPCMBuffer] = []
    private var capturing = false
    private var format: AVAudioFormat?

    func show() {
        if window == nil { build() }
        window?.makeKeyAndOrderFront(nil)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { ok in DispatchQueue.main.async { ok ? self.start() : self.denied() } }
        default: denied()
        }
    }

    private func build() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 260), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        w.title = "Test Microphone"; w.isReleasedWhenClosed = false; w.delegate = self
        meter.levelIndicatorStyle = .continuousCapacity
        meter.minValue = 0; meter.maxValue = 1; meter.warningValue = 0.7; meter.criticalValue = 0.9
        meter.setAccessibilityLabel("Microphone level")
        peakLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        deviceLabel.font = .systemFont(ofSize: 12)
        note.font = .systemFont(ofSize: 12); note.textColor = .secondaryLabelColor
        note.stringValue = "Use headphones for playback so the speakers don't feed back into the microphone. " +
            "This checks your microphone on this Mac only — it can't show whether a call app is hearing you; check the call app's own audio settings."
        recordButton.target = self; recordButton.action = #selector(recordClip)
        let col = NSStackView(views: [deviceLabel, meter, peakLabel, recordButton, note])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 10
        col.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        meter.widthAnchor.constraint(equalToConstant: 420).isActive = true
        note.widthAnchor.constraint(equalToConstant: 420).isActive = true
        deviceLabel.widthAnchor.constraint(equalToConstant: 420).isActive = true
        w.contentView = col
        w.center()
        window = w
    }

    private func denied() {
        deviceLabel.stringValue = "DexCast isn't allowed to use the microphone. Allow it in System Settings ▸ Privacy & Security ▸ Microphone, then open this test again."
        recordButton.isEnabled = false
    }

    private func start() {
        guard !engine.isRunning else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        guard fmt.channelCount > 0, fmt.sampleRate > 0 else { deviceLabel.stringValue = "No microphone input is available."; recordButton.isEnabled = false; return }
        format = fmt
        let name = AVCaptureDevice.default(for: .audio)?.localizedName ?? "the default input"
        deviceLabel.stringValue = "Listening to: \(name) (macOS default input). Playback uses the Mac's current sound output."
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in self?.process(buf) }
        do { try engine.start(); recordButton.isEnabled = true }
        catch { deviceLabel.stringValue = "Couldn't start the microphone: \(error.localizedDescription)"; recordButton.isEnabled = false }
    }

    private func process(_ buf: AVAudioPCMBuffer) {
        guard let ch = buf.floatChannelData?[0] else { return }
        let n = Int(buf.frameLength)
        var sum: Float = 0, mx: Float = 0
        for i in 0..<n { let v = abs(ch[i]); sum += v * v; mx = max(mx, v) }
        let rms = n > 0 ? (sum / Float(n)).squareRoot() : 0
        clipLock.lock()
        if capturing, let copy = Self.copy(buf) { clip.append(copy) }
        clipLock.unlock()
        DispatchQueue.main.async {
            // dBFS mapped to 0…1 over -60…0 dB, which matches how loud it sounds.
            let db = 20 * log10(max(rms, 1e-6))
            self.meter.doubleValue = Double(max(0, min(1, (db + 60) / 60)))
            self.peak = max(self.peak * 0.97, mx)
            let pdb = 20 * log10(max(self.peak, 1e-6))
            self.peakLabel.stringValue = String(format: "Level %.0f dBFS · peak %.0f dBFS%@", db, pdb, pdb > -1 ? " · too loud (clipping)" : db < -50 ? " · very quiet" : "")
        }
    }

    private static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let chans = Int(b.format.channelCount)
        if let s = b.floatChannelData, let d = c.floatChannelData {
            for k in 0..<chans { d[k].update(from: s[k], count: Int(b.frameLength)) }
        }
        return c
    }

    @objc private func recordClip() {
        guard engine.isRunning else { return }
        clipLock.lock()
        let busy = capturing
        if !busy { clip = []; capturing = true }
        clipLock.unlock()
        guard !busy else { return }
        recordButton.isEnabled = false; recordButton.title = "Recording… speak now"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.playBack() }
    }

    private func playBack() {
        clipLock.lock()
        capturing = false
        let clip = self.clip
        self.clip = []
        clipLock.unlock()
        recordButton.title = "Playing back…"
        // The window may have closed during the 5 s; never start a player on a stopped engine.
        guard engine.isRunning, let fmt = format, !clip.isEmpty else { recordButton.title = "Record 5 Seconds and Play Back"; recordButton.isEnabled = true; return }
        let p = player ?? AVAudioPlayerNode()
        if player == nil { engine.attach(p); engine.connect(p, to: engine.mainMixerNode, format: fmt); player = p }
        let last = clip.count - 1
        for (k, b) in clip.enumerated() {
            if k == last {
                p.scheduleBuffer(b) { [weak self] in
                    DispatchQueue.main.async { self?.recordButton.title = "Record 5 Seconds and Play Back"; self?.recordButton.isEnabled = true }
                }
            } else {
                p.scheduleBuffer(b)
            }
        }
        p.play()
    }

    func windowWillClose(_ notification: Notification) {
        // Stop listening at once and drop the test clip.
        clipLock.lock(); capturing = false; clip = []; clipLock.unlock()
        player?.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        peak = 0
    }
}
#endif
