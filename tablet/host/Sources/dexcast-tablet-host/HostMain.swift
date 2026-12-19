#if os(macOS)
import Foundation
import CoreGraphics
import CoreMedia
import DexMirrorProtocol

struct HostOptions {
    var managed = false
    var requestsCaptureApproval: Bool { managed }
    var controlPort: UInt16 = 47100
    var tcpVideoPort: UInt16 = 47101
    var udpPort: UInt16 = 47102
    var pairCode: String?
    var codec: VideoCodec = .hevc
    var fps = 60
    var bitrateSingle = 40_000_000
    var bitrateBoth = 20_000_000
    var fecGroup = 8
    var keyframeIntervalSeconds = 2.0
    var warmStandby = true
    var advertise = true
    var listDisplays = false
    /// v4: send Mac audio to tablets that ask for it (hello.audio).
    var audio = true
    /// v4: "Extend" — add a virtual display sized for the tablet and show that instead of mirroring.
    var extend = false
    /// v5: cast one window (CGWindowID) instead of the whole screen.
    var window: UInt32?
    var listWindows = false

    static let usage = """
    dexcast-tablet-host — low-latency mirror of this Mac's displays to the DexCast Tablet app.

    Options:
      --pair-code NNNNNN     pairing code the tablet must enter (default: random, printed at start)
      --port N               control TCP port (default 47100); video uses N+1 (TCP, USB mode) and N+2 (UDP)
      --codec hevc|h264      video codec (default hevc). Try h264 if HEVC low-latency mode is unavailable.
      --fps N                capture/encode rate cap, 30-120 (default 60; the M1 Air's screen refreshes at 60 Hz)
      --bitrate-mbps N       bitrate for one screen (default 40)
      --both-bitrate-mbps N  bitrate per screen in both-screens mode (default 20)
      --fec N                data packets per XOR parity packet on Wi-Fi (default 8, 0 = off)
      --gop-seconds S        max seconds between keyframes (default 2)
      --no-warm              only run the encoder for the screen being shown (saves power, slower switch)
      --no-bonjour           don't advertise on the LAN with mDNS/Bonjour
      --list-displays        print the displays and exit
      --no-audio             never send Mac audio to the tablet
      --extend               make the tablet a second display (virtual display, experimental) instead of a mirror
      --window ID            cast one window (CGWindowID) instead of the whole screen
      --list-windows         print castable windows as JSON and exit
    Managed app mode connects without capture. It requires a local approval for each authenticated tablet session.
    Live commands on stdin (one per line): window ID | display | extend on|off | record on|off | forget | share approve ID | share stop
    The first pairing code makes the tablet trusted; later it reconnects (and wakes the display) with no code.
    Status lines for DexCast are printed to stdout as: DEXSTATUS {json}
    """

    static func parse(_ args: [String]) -> HostOptions {
        var o = HostOptions()
        var i = 0
        func next() -> String {
            i += 1
            guard i < args.count else { fail("missing value for \(args[i - 1])") }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--pair-code":
                let c = next()
                guard c.count == 6, c.allSatisfy(\.isNumber) else { fail("pair code must be 6 digits") }
                o.pairCode = c
            case "--port":
                guard let p = UInt16(next()), p < 65000 else { fail("bad port") }
                o.controlPort = p; o.tcpVideoPort = p + 1; o.udpPort = p + 2
            case "--codec":
                guard let c = VideoCodec(rawValue: next()) else { fail("codec must be hevc or h264") }
                o.codec = c
            case "--fps": o.fps = max(30, min(120, Int(next()) ?? 60))
            case "--bitrate-mbps": o.bitrateSingle = max(2, Int(next()) ?? 40) * 1_000_000
            case "--both-bitrate-mbps": o.bitrateBoth = max(2, Int(next()) ?? 20) * 1_000_000
            case "--fec": o.fecGroup = max(0, min(32, Int(next()) ?? 8))
            case "--gop-seconds": o.keyframeIntervalSeconds = max(0.5, Double(next()) ?? 2)
            case "--managed", "--connect-first": o.managed = true
            case "--no-warm": o.warmStandby = false
            case "--no-bonjour": o.advertise = false
            case "--list-displays": o.listDisplays = true
            case "--no-audio": o.audio = false
            case "--extend": o.extend = true
            case "--window":
                guard let id = UInt32(next()) else { fail("window id must be a number") }
                o.window = id == 0 ? nil : id
            case "--list-windows": o.listWindows = true
            case "-h", "--help": print(usage); exit(0)
            default: fail("unknown option \(args[i])\n\n\(usage)")
            }
            i += 1
        }
        return o
    }
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(("error: " + msg + "\n").data(using: .utf8)!)
    Status.emit(["event": "error", "message": msg])
    exit(1)
}

/// Machine-readable status for the DexCast app (one JSON object per line).
enum Status {
    private static let lock = NSLock()
    /// C17: the last 500 status events, redacted, for the local diagnostic report.
    static let recorder = FlightRecorder(capacity: 500)
    static func emit(_ obj: [String: Any]) {
        recorder.record(obj)
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return }
        lock.lock()
        print("DEXSTATUS " + s)
        fflush(stdout)
        lock.unlock()
    }
    static func log(_ msg: String) {
        lock.lock()
        FileHandle.standardError.write(("[dexcast-tablet-host] " + msg + "\n").data(using: .utf8)!)
        lock.unlock()
    }
}

/// Host clock in microseconds (mach host time, the same clock ScreenCaptureKit stamps frames with).
enum HostClock {
    static func nowUs() -> Int64 {
        Int64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1_000_000)
    }
    private static let timebase: mach_timebase_info_data_t = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return tb
    }()
    static func machToUs(_ t: UInt64) -> Int64 {
        Int64(t * UInt64(timebase.numer) / UInt64(timebase.denom) / 1000)
    }
}

enum HostMain {
    static func run() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let opts = HostOptions.parse(Array(CommandLine.arguments.dropFirst()))
        if opts.listDisplays {
            Task {
                do {
                    for d in try await DisplayCatalog.load() {
                        print("stream \(d.stream): \(d.name) \(d.pixelWidth)x\(d.pixelHeight) builtin=\(d.builtin) id=\(d.displayID)")
                    }
                    exit(0)
                } catch {
                    fail("could not list displays: \(error.localizedDescription). Grant Screen Recording permission.")
                }
            }
            dispatchMain()
        }
        if opts.listWindows {
            Task {
                do {
                    let list = try await DisplayCatalog.castableWindows()
                    let d = try JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])
                    print(String(decoding: d, as: UTF8.self))
                    exit(0)
                } catch {
                    fail("could not list windows: \(error.localizedDescription). Grant Screen Recording permission.")
                }
            }
            dispatchMain()
        }
        if !opts.requestsCaptureApproval && !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
            Status.emit(["event": "needs-permission", "permission": "screen-recording"])
            fail("Screen Recording permission is missing. Allow it in System Settings > Privacy & Security > Screen & System Audio Recording, then start again.")
        }
        if !opts.requestsCaptureApproval && opts.extend {
            if let id = VirtualTabletDisplay.create() {
                DisplayCatalog.preferredID = id
                Status.log("extend mode: virtual display \(id) is shown on the tablet")
            } else {
                Status.emit(["event": "error", "message": "Extend couldn't create a second display on this Mac; mirroring instead."])
            }
        }
        CastSelection.windowID = opts.window
        let server = MirrorServer(options: opts)
        do {
            try server.start()
        } catch {
            fail("could not start: \(error)")
        }
        HostCommands.listen(server: server)
        if !opts.requestsCaptureApproval {
            Status.emit(["event": "mode", "mode": opts.window != nil ? "window" : (VirtualTabletDisplay.displayID != nil ? "extend" : "mirror")])
        }
        Status.emit(["event": "trusted-tablet", "name": HostTrustFile.load()?.name ?? ""])
        if !MacInput.isTrusted(prompt: false) {
            Status.emit(["event": "needs-permission", "permission": "accessibility", "soft": true])
        }
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        for sig in [SIGINT, SIGTERM] {
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                server.stop()
                Status.emit(["event": "stopped"])
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
        if opts.managed {
            let watchParent = DispatchSource.makeTimerSource(queue: .main)
            watchParent.schedule(deadline: .now() + 2, repeating: 2)
            watchParent.setEventHandler {
                if getppid() == 1 { server.stop(); exit(0) }
            }
            watchParent.resume()
            parentWatch = watchParent
        }
        dispatchMain()
    }
    private static var parentWatch: DispatchSourceTimer?
    private static var signalSources: [DispatchSourceSignal] = []
}
#endif
