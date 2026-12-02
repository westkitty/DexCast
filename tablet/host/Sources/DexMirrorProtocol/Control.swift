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

    public enum ViewMode: String, Codable, Equatable { case single, both }
    public enum Transport: String, Codable, Equatable { case udp, tcp }

    public struct Hello: Codable, Equatable {
        public var proto: Int
        public var pairCode: String
        public var name: String
        public var maxWidth: Int
        public var maxHeight: Int
        public var maxFps: Int
        public var transport: Transport
        public init(proto: Int = 1, pairCode: String, name: String, maxWidth: Int, maxHeight: Int,
                    maxFps: Int, transport: Transport) {
            self.proto = proto; self.pairCode = pairCode; self.name = name
            self.maxWidth = maxWidth; self.maxHeight = maxHeight; self.maxFps = maxFps; self.transport = transport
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
        public init(session: String, udpPort: Int, tcpVideoPort: Int, codec: String, fps: Int, displays: [Display]) {
            self.session = session; self.udpPort = udpPort; self.tcpVideoPort = tcpVideoPort
            self.codec = codec; self.fps = fps; self.displays = displays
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
