import Foundation

public enum CameraLens: String, Codable, CaseIterable { case front, back }
public enum CameraPreset: String, Codable, CaseIterable {
    case hd30 = "720p30"
    case fullHD30 = "1080p30"
    case fullHD60 = "1080p60"
}

/// A patch: omitted settings keep the current value.
public struct CameraSettings: Codable, Equatable {
    public var lens: CameraLens?
    public var aeAfLock: Bool?
    public var torch: Bool?
    public var preset: CameraPreset?
    /// State only: clockwise degrees (0, 90, 180, 270) that turn the camera's picture upright for how the device is held.
    public var rotation: Int?
    public init(lens: CameraLens? = nil, aeAfLock: Bool? = nil, torch: Bool? = nil, preset: CameraPreset? = nil, rotation: Int? = nil) {
        self.lens = lens
        self.aeAfLock = aeAfLock
        self.torch = torch
        self.preset = preset
        self.rotation = rotation
    }
}

public struct CameraCapabilities: Codable, Equatable {
    public var lenses: [CameraLens]?
    public var aeAfLock: Bool?
    public var torch: Bool?
    public var presets: [CameraPreset]?
}

/// Control-channel messages (TCP, default port 47100). Each message is a
/// 4-byte big-endian length followed by a UTF-8 JSON object with a "type" key.
public enum ControlMessage: Equatable {
    case mixerState(MixerState)
    case mixerCommand(MixerCommand)
    case cameraControl(CameraSettings)
    case cameraState(CameraSettings)
    case cameraCapabilities(CameraCapabilities)
    case deviceHealth(DeviceHealth)
    case hello(Hello)
    case welcome(Welcome)
    /// Mac → viewer: pairing accepted, but desktop capture has not been approved. Never carries media endpoints.
    case sharePending
    case reject(reason: String)
    case select(mode: ViewMode, stream: UInt8)
    case keyframe(stream: UInt8)
    case ping(clientUs: Int64)
    case pong(clientUs: Int64, hostUs: Int64)
    case state(mode: ViewMode, stream: UInt8)
    // Protocol 1.1, reverse direction (Mac views the tablet, Mac -> tablet input).
    case pointer(action: PointerAction, x: Double, y: Double)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    case text(String)
    case key(String)
    // Protocol 1.2: lasting trust after the first pairing code.
    case revoke
    // Protocol 1.3 (v4). Unknown types are ignored by v4 peers; see PROTOCOL.md.
    case quality(QualityPreset)
    case clipboard(String)
    case size(width: Int, height: Int)
    case stats(fps: Double, latencyMs: Double?, lossPct: Double)
    case fileBegin(id: String, name: String, size: Int64, sha256: String)
    case fileChunk(id: String, offset: Int64, data: Data)
    case fileEnd(id: String)
    case fileResult(id: String, ok: Bool, reason: String?)
    case audio(Bool)
    // Protocol 1.4 (v5). Sent only to peers whose welcome.features lists the matching feature,
    // because v4 Mac hosts close the connection on unknown types.
    /// Tablet viewer -> Mac host: mouse from a finger (phase down|move|up|cancel|hover), `button` left|right.
    case mouse(phase: String, x: Double, y: Double, stream: UInt8, button: String)
    /// Tablet viewer -> Mac host: S Pen sample (phase enter|hover|down|move|up|leave). pressure 0...1, tilt -1...1.
    case pen(PenSample)
    /// Tablet viewer -> Mac host: two-finger scroll in screen fractions (positive dy = content moves down).
    case wheel(x: Double, y: Double, stream: UInt8, dx: Double, dy: Double)
    /// Tablet viewer -> Mac host: `zoom` (scale = cumulative pinch factor since the gesture began, `phase` begin|change|end)
    /// or `swipe` (dir left|right|up|down, three fingers).
    case gesture(kind: String, phase: String?, scale: Double?, dir: String?)
    /// Tablet -> Mac host: wake the display now (trusted devices only).
    case wake
    /// Tablet -> Mac host: switch Mirror (false) / Extend (true). The host answers `restart` and reconnects.
    case displayMode(extend: Bool)
    /// Mac host -> tablet: reconnect now (displays changed: Extend toggled or a window is being cast).
    case restart(reason: String)
    /// Viewer -> sender: let the sender pick bitrate/fps/size from `stats` (preset is the fallback for 1.3 peers).
    case autoQuality(fallback: QualityPreset)
    // Protocol 1.5 B (v7): phone as a remote. Sent only by a client whose hello had `remote: true`
    // and proto 5, and only after the welcome listed the `remote` feature.
    /// Remote -> host: move the pointer by (dx, dy) points from where it is now.
    case pad(dx: Double, dy: Double)
    /// Remote -> host: button `left` | `right`, phase `down` | `up` | `click`, at the current pointer.
    case padClick(button: String, phase: String)

    /// Touch phases. Coordinates are 0...1 of the shared screen, origin top-left.
    public enum PointerAction: String, Codable, Equatable { case down, move, up, cancel }
    /// Keys the tablet understands in `key` messages.
    public static let knownKeys: Set<String> = KeyMap.keys

    public enum ViewMode: String, Codable, Equatable { case single, both }
    public enum Transport: String, Codable, Equatable { case udp, tcp }

    public struct Hello: Codable, Equatable {
        public var proto: Int
        public var pairCode: String?
        /// 64-char hex device token (protocol 1.2). Sent instead of the pairing code after the first pairing.
        public var deviceToken: String?
        public var name: String
        public var maxWidth: Int
        public var maxHeight: Int
        public var maxFps: Int
        public var transport: Transport
        /// 1.3: ask the other side to send audio too.
        public var audio: Bool?
        /// 1.3: starting quality preset ("sharp" | "balanced" | "fast").
        public var quality: String?
        /// 1.3: capabilities of the sender (see Proto13.features).
        public var features: [String]?
        /// 1.4: wake the Mac display (honoured for trusted devices).
        public var wake: Bool?
        /// 1.5 B: an input-only phone remote (no video). Kept in its own trust slot; never replaces the tablet.
        public var remote: Bool?
        public init(proto: Int = 1, pairCode: String? = nil, deviceToken: String? = nil, name: String, maxWidth: Int, maxHeight: Int,
                    maxFps: Int, transport: Transport, audio: Bool? = nil, quality: String? = nil, features: [String]? = nil,
                    wake: Bool? = nil, remote: Bool? = nil) {
            self.proto = proto; self.pairCode = pairCode; self.deviceToken = deviceToken; self.name = name
            self.maxWidth = maxWidth; self.maxHeight = maxHeight; self.maxFps = maxFps; self.transport = transport
            self.audio = audio; self.quality = quality; self.features = features; self.wake = wake; self.remote = remote
        }
    }

    public struct Display: Codable, Equatable {
        public var stream: UInt8
        public var name: String
        public var width: Int
        public var height: Int
        public var builtin: Bool
        /// v8.11: where the display sits in the Mac's arrangement (global points, top-left origin like CGDisplayBounds).
        /// Optional, so older tablets and hosts keep working; the tablet uses it for "swipe toward the other screen".
        public var frameX: Double?
        public var frameY: Double?
        public var frameW: Double?
        public var frameH: Double?
        public init(stream: UInt8, name: String, width: Int, height: Int, builtin: Bool,
                    frameX: Double? = nil, frameY: Double? = nil, frameW: Double? = nil, frameH: Double? = nil) {
            self.stream = stream; self.name = name; self.width = width; self.height = height; self.builtin = builtin
            self.frameX = frameX; self.frameY = frameY; self.frameW = frameW; self.frameH = frameH
        }
    }

    public struct Welcome: Codable, Equatable {
        /// Session token as a decimal string (JSON numbers can't hold all UInt64 values safely).
        public var session: String
        public var udpPort: Int
        public var tcpVideoPort: Int
        public var codec: String
        public var fps: Int
        public var displays: [Display]
        /// Long-lived device token (protocol 1.2). The Mac stores this and sends it as hello.deviceToken next time.
        public var trust: String?
        /// 1.3: capabilities of the sender (see Proto13.features).
        public var features: [String]?
        /// 1.4: the Mac's Wi-Fi/Ethernet hardware address ("aa:bb:cc:dd:ee:ff") for Wake-on-LAN.
        public var mac: String?
        /// 1.4: "mirror" | "extend" | "window".
        public var mode: String?
        public init(session: String, udpPort: Int, tcpVideoPort: Int, codec: String, fps: Int, displays: [Display], trust: String? = nil,
                    features: [String]? = nil, mac: String? = nil, mode: String? = nil) {
            self.session = session; self.udpPort = udpPort; self.tcpVideoPort = tcpVideoPort
            self.codec = codec; self.fps = fps; self.displays = displays; self.trust = trust; self.features = features
            self.mac = mac; self.mode = mode
        }
    }

    private struct Envelope: Codable {
        var type: String
        var mixerState: MixerState?
        var mixerCommand: MixerCommand?
        var cameraControl: CameraSettings?
        var cameraState: CameraSettings?
        var cameraCapabilities: CameraCapabilities?
        var deviceHealth: DeviceHealth?
        var hello: Hello?
        var welcome: Welcome?
        var reason: String?
        var mode: ViewMode?
        var stream: UInt8?
        var t: Int64?
        var host: Int64?
        var action: PointerAction?
        var x: Double?
        var y: Double?
        var dx: Double?
        var dy: Double?
        var text: String?
        var key: String?
        // 1.3
        var preset: String?
        var width: Int?
        var height: Int?
        var fps: Double?
        var latencyMs: Double?
        var lossPct: Double?
        var id: String?
        var name: String?
        var size: Int64?
        var sha256: String?
        var offset: Int64?
        var data: String?
        var ok: Bool?
        var on: Bool?
        // 1.4
        var phase: String?
        var button: String?
        var pressure: Double?
        var tiltX: Double?
        var tiltY: Double?
        var rotation: Double?
        var barrel: Bool?
        var kind: String?
        var scale: Double?
        var dir: String?
        var extend: Bool?
        var auto: Bool?
    }

    public enum CodecError: Error { case unknownType(String), missingField(String) }

    public func json() throws -> Data {
        var e = Envelope(type: "")
        switch self {
        case .mixerState(let state): e.type = "mixerState"; e.mixerState = state
        case .mixerCommand(let command): e.type = "mixerCommand"; e.mixerCommand = command
        case .cameraControl(let settings): e.type = "cameraControl"; e.cameraControl = settings
        case .cameraState(let settings): e.type = "cameraState"; e.cameraState = settings
        case .cameraCapabilities(let caps): e.type = "cameraCapabilities"; e.cameraCapabilities = caps
        case .deviceHealth(let h): e.type = "deviceHealth"; e.deviceHealth = h
        case .hello(let h): e.type = "hello"; e.hello = h
        case .welcome(let w): e.type = "welcome"; e.welcome = w
        case .sharePending: e.type = "sharePending"
        case .reject(let r): e.type = "reject"; e.reason = r
        case .select(let m, let s): e.type = "select"; e.mode = m; e.stream = s
        case .keyframe(let s): e.type = "keyframe"; e.stream = s
        case .ping(let t): e.type = "ping"; e.t = t
        case .pong(let t, let h): e.type = "pong"; e.t = t; e.host = h
        case .state(let m, let s): e.type = "state"; e.mode = m; e.stream = s
        case .pointer(let a, let x, let y): e.type = "pointer"; e.action = a; e.x = x; e.y = y
        case .scroll(let x, let y, let dx, let dy): e.type = "scroll"; e.x = x; e.y = y; e.dx = dx; e.dy = dy
        case .text(let t): e.type = "text"; e.text = t
        case .key(let k): e.type = "key"; e.key = k
        case .revoke: e.type = "revoke"
        case .quality(let p): e.type = "quality"; e.preset = p.rawValue
        case .clipboard(let t): e.type = "clipboard"; e.text = t
        case .size(let w, let h): e.type = "size"; e.width = w; e.height = h
        case .stats(let f, let l, let loss): e.type = "stats"; e.fps = f; e.latencyMs = l; e.lossPct = loss
        case .fileBegin(let id, let n, let sz, let sha): e.type = "file-begin"; e.id = id; e.name = n; e.size = sz; e.sha256 = sha
        case .fileChunk(let id, let off, let d): e.type = "file-chunk"; e.id = id; e.offset = off; e.data = d.base64EncodedString()
        case .fileEnd(let id): e.type = "file-end"; e.id = id
        case .fileResult(let id, let ok, let r): e.type = "file-result"; e.id = id; e.ok = ok; e.reason = r
        case .audio(let on): e.type = "audio"; e.on = on
        case .mouse(let ph, let x, let y, let st, let b): e.type = "mouse"; e.phase = ph; e.x = x; e.y = y; e.stream = st; e.button = b
        case .pen(let p):
            e.type = "pen"; e.phase = p.phase; e.x = p.x; e.y = p.y; e.stream = p.stream; e.pressure = p.pressure
            e.tiltX = p.tiltX; e.tiltY = p.tiltY; e.rotation = p.rotation; e.barrel = p.barrel
        case .wheel(let x, let y, let st, let dx, let dy): e.type = "wheel"; e.x = x; e.y = y; e.stream = st; e.dx = dx; e.dy = dy
        case .gesture(let k, let ph, let sc, let d): e.type = "gesture"; e.kind = k; e.phase = ph; e.scale = sc; e.dir = d
        case .wake: e.type = "wake"
        case .displayMode(let x): e.type = "display-mode"; e.extend = x
        case .restart(let r): e.type = "restart"; e.reason = r
        case .autoQuality(let p): e.type = "quality"; e.preset = p.rawValue; e.auto = true
        case .pad(let dx, let dy): e.type = "pad"; e.dx = dx; e.dy = dy
        case .padClick(let b, let ph): e.type = "pad-click"; e.button = b; e.phase = ph
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return try enc.encode(e)
    }

    public static func parse(_ data: Data) throws -> ControlMessage {
        let e = try JSONDecoder().decode(Envelope.self, from: data)
        func need<T>(_ v: T?, _ n: String) throws -> T {
            guard let v = v else { throw CodecError.missingField(n) }
            return v
        }
        switch e.type {
        case "mixerState": return .mixerState(e.mixerState ?? MixerState())
        case "mixerCommand": return .mixerCommand(e.mixerCommand ?? MixerCommand())
        case "cameraControl": return .cameraControl(e.cameraControl ?? CameraSettings())
        case "cameraState": return .cameraState(e.cameraState ?? CameraSettings())
        case "cameraCapabilities": return .cameraCapabilities(e.cameraCapabilities ?? CameraCapabilities())
        case "deviceHealth": return .deviceHealth((e.deviceHealth ?? DeviceHealth()).sanitized)
        case "hello": return .hello(try need(e.hello, "hello"))
        case "welcome": return .welcome(try need(e.welcome, "welcome"))
        case "sharePending": return .sharePending
        case "reject": return .reject(reason: e.reason ?? "")
        case "select": return .select(mode: try need(e.mode, "mode"), stream: e.stream ?? 0)
        case "keyframe": return .keyframe(stream: try need(e.stream, "stream"))
        case "ping": return .ping(clientUs: try need(e.t, "t"))
        case "pong": return .pong(clientUs: try need(e.t, "t"), hostUs: try need(e.host, "host"))
        case "state": return .state(mode: try need(e.mode, "mode"), stream: e.stream ?? 0)
        case "pointer": return .pointer(action: try need(e.action, "action"), x: try need(e.x, "x"), y: try need(e.y, "y"))
        case "scroll": return .scroll(x: try need(e.x, "x"), y: try need(e.y, "y"), dx: e.dx ?? 0, dy: e.dy ?? 0)
        case "text": return .text(try need(e.text, "text"))
        case "key": return .key(try need(e.key, "key"))
        case "revoke": return .revoke
        case "quality":
            guard let p = QualityPreset(rawValue: try need(e.preset, "preset")) else { throw CodecError.missingField("preset") }
            return e.auto == true ? .autoQuality(fallback: p) : .quality(p)
        case "clipboard": return .clipboard(try need(e.text, "text"))
        case "size": return .size(width: try need(e.width, "width"), height: try need(e.height, "height"))
        case "stats": return .stats(fps: e.fps ?? 0, latencyMs: e.latencyMs, lossPct: e.lossPct ?? 0)
        case "file-begin":
            return .fileBegin(id: try need(e.id, "id"), name: try need(e.name, "name"), size: try need(e.size, "size"),
                              sha256: try need(e.sha256, "sha256"))
        case "file-chunk":
            guard let d = Data(base64Encoded: try need(e.data, "data")) else { throw CodecError.missingField("data") }
            return .fileChunk(id: try need(e.id, "id"), offset: try need(e.offset, "offset"), data: d)
        case "file-end": return .fileEnd(id: try need(e.id, "id"))
        case "file-result": return .fileResult(id: try need(e.id, "id"), ok: e.ok ?? false, reason: e.reason)
        case "audio": return .audio(e.on ?? true)
        case "mouse":
            return .mouse(phase: try need(e.phase, "phase"), x: try need(e.x, "x"), y: try need(e.y, "y"),
                          stream: e.stream ?? 0, button: e.button ?? "left")
        case "pen":
            return .pen(PenSample(phase: try need(e.phase, "phase"), x: try need(e.x, "x"), y: try need(e.y, "y"), stream: e.stream ?? 0,
                                  pressure: e.pressure ?? 0, tiltX: e.tiltX ?? 0, tiltY: e.tiltY ?? 0,
                                  rotation: e.rotation ?? 0, barrel: e.barrel ?? false))
        case "wheel": return .wheel(x: e.x ?? 0.5, y: e.y ?? 0.5, stream: e.stream ?? 0, dx: e.dx ?? 0, dy: e.dy ?? 0)
        case "gesture": return .gesture(kind: try need(e.kind, "kind"), phase: e.phase, scale: e.scale, dir: e.dir)
        case "wake": return .wake
        case "display-mode": return .displayMode(extend: e.extend ?? false)
        case "restart": return .restart(reason: e.reason ?? "")
        case "pad": return .pad(dx: e.dx ?? 0, dy: e.dy ?? 0)
        case "pad-click": return .padClick(button: e.button ?? "left", phase: e.phase ?? "click")
        default: throw CodecError.unknownType(e.type)
        }
    }

    /// Length-prefixed bytes ready to write to the control socket.
    public func framed() throws -> Data {
        let body = try json()
        var d = Data()
        d.appendBE(UInt32(body.count))
        d.append(body)
        return d
    }
}

/// Incremental de-framer for length-prefixed TCP streams (control: 4-byte
/// lengths; USB video: 2-byte lengths).
public struct StreamDeframer {
    public enum Width { case u16, u32 }
    public let width: Width
    public let maxMessage: Int
    private var buffer = [UInt8]()

    public enum DeframeError: Error, Equatable { case messageTooLarge(Int) }

    public init(width: Width, maxMessage: Int = 1 << 20) {
        self.width = width
        self.maxMessage = maxMessage
    }

    public mutating func push(_ chunk: Data) throws -> [Data] {
        buffer.append(contentsOf: chunk)
        var out: [Data] = []
        let hdr = width == .u16 ? 2 : 4
        var pos = 0
        while buffer.count - pos >= hdr {
            var len = 0
            for i in 0..<hdr { len = len << 8 | Int(buffer[pos + i]) }
            guard len <= maxMessage else { throw DeframeError.messageTooLarge(len) }
            guard buffer.count - pos - hdr >= len else { break }
            out.append(Data(buffer[(pos + hdr)..<(pos + hdr + len)]))
            pos += hdr + len
        }
        if pos > 0 { buffer.removeFirst(pos) }
        return out
    }

    public static func frame16(_ packet: Data) -> Data {
        var d = Data(capacity: packet.count + 2)
        d.appendBE(UInt16(packet.count))
        d.append(packet)
        return d
    }
}
