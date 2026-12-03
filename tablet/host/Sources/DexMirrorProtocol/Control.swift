import Foundation

/// Control-channel messages (TCP, default port 47100). Each message is a
/// 4-byte big-endian length followed by a UTF-8 JSON object with a "type" key.
public enum ControlMessage: Equatable {
    case hello(Hello)
    case welcome(Welcome)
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
        public init(proto: Int = 1, pairCode: String? = nil, deviceToken: String? = nil, name: String, maxWidth: Int, maxHeight: Int,
                    maxFps: Int, transport: Transport, audio: Bool? = nil, quality: String? = nil, features: [String]? = nil) {
            self.proto = proto; self.pairCode = pairCode; self.deviceToken = deviceToken; self.name = name
            self.maxWidth = maxWidth; self.maxHeight = maxHeight; self.maxFps = maxFps; self.transport = transport
            self.audio = audio; self.quality = quality; self.features = features
        }
    }

    public struct Display: Codable, Equatable {
        public var stream: UInt8
        public var name: String
        public var width: Int
        public var height: Int
        public var builtin: Bool
        public init(stream: UInt8, name: String, width: Int, height: Int, builtin: Bool) {
            self.stream = stream; self.name = name; self.width = width; self.height = height; self.builtin = builtin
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
        public init(session: String, udpPort: Int, tcpVideoPort: Int, codec: String, fps: Int, displays: [Display], trust: String? = nil,
                    features: [String]? = nil) {
            self.session = session; self.udpPort = udpPort; self.tcpVideoPort = tcpVideoPort
            self.codec = codec; self.fps = fps; self.displays = displays; self.trust = trust; self.features = features
        }
    }

    private struct Envelope: Codable {
        var type: String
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
    }

    public enum CodecError: Error { case unknownType(String), missingField(String) }

    public func json() throws -> Data {
        var e = Envelope(type: "")
        switch self {
        case .hello(let h): e.type = "hello"; e.hello = h
        case .welcome(let w): e.type = "welcome"; e.welcome = w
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
        case "hello": return .hello(try need(e.hello, "hello"))
        case "welcome": return .welcome(try need(e.welcome, "welcome"))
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
            return .quality(p)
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
