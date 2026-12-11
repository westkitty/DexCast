#if os(macOS)
import Darwin
import DexMirrorProtocol
import Foundation
import Network

/// The paired tablet host can ask the running mixer for state or pass it a command.
/// The Unix socket is reachable only by processes with access to this user's private folder.
final class MixerBridge {
    private let listener: NWListener
    private let lockFile: Int32
    private let socket: String

    static var folder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("dexcast-mixer", isDirectory: true)
    }

    init(folder: URL = MixerBridge.folder, handler: @escaping (MixerCommand?) -> MixerState) throws {
        let path = folder.path
        if mkdir(path, 0o700) != 0 && errno != EEXIST { throw Self.posixError() }
        guard Self.privateDirectory(path) else { throw POSIXError(.EACCES) }
        let fd = open(folder.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        let socket = folder.appendingPathComponent("control").path
        do {
            var details = stat()
            if lstat(socket, &details) == 0 {
                guard details.st_uid == getuid(), details.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EACCES) }
                guard unlink(socket) == 0 else { throw Self.posixError() }
            }
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .unix(path: socket)
            listener = try NWListener(using: params)
            lockFile = fd
            self.socket = socket
        } catch {
            close(fd)
            throw error
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { connection.cancel() }
            Self.receive(on: connection) { request in
                let command: MixerCommand?
                switch request {
                case .mixerCommand(let value) where value.isValid: command = value
                case .mixerState: command = nil
                default: connection.cancel(); return
                }
                let answer = try? ControlMessage.mixerState(handler(command)).framed()
                connection.send(content: answer, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { Status.log("Mixer controls unavailable: \(error)") }
        }
        listener.start(queue: .main)
    }

    deinit {
        listener.cancel()
        var details = stat()
        if lstat(socket, &details) == 0, details.st_uid == getuid(), details.st_mode & S_IFMT == S_IFSOCK {
            unlink(socket)
        }
        close(lockFile)
    }

    static func request(_ command: MixerCommand?, folder: URL = MixerBridge.folder, queue: DispatchQueue,
                        completion: @escaping (MixerState?) -> Void) {
        let address = folder.appendingPathComponent("control").path
        var details = stat()
        guard privateDirectory(folder.path), lstat(address, &details) == 0,
              details.st_uid == getuid(), details.st_mode & S_IFMT == S_IFSOCK else {
            completion(nil)
            return
        }
        let message = command.map(ControlMessage.mixerCommand) ?? .mixerState(MixerState())
        let link = NWConnection(to: .unix(path: address), using: .tcp)
        var finished = false
        func finish(_ state: MixerState?) {
            guard !finished else { return }
            finished = true
            link.cancel()
            completion(state)
        }
        link.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 1) { finish(nil) }
        link.send(content: try? message.framed(), completion: .contentProcessed { error in
            if error != nil { finish(nil) }
        })
        receive(on: link) { response in
            if case .mixerState(let value) = response { finish(value) }
            else { finish(nil) }
        }
    }

    private static func receive(on link: NWConnection, completion: @escaping (ControlMessage?) -> Void) {
        var deframer = StreamDeframer(width: .u32, maxMessage: 8_192)
        func read() {
            link.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { data, _, done, error in
                do {
                    if let data, let first = try deframer.push(data).first {
                        completion(try ControlMessage.parse(first))
                    } else if done || error != nil {
                        completion(nil)
                    } else {
                        read()
                    }
                } catch { completion(nil) }
            }
        }
        read()
    }

    private static func privateDirectory(_ path: String) -> Bool {
        var details = stat()
        return lstat(path, &details) == 0 && details.st_uid == getuid() &&
            details.st_mode & S_IFMT == S_IFDIR && details.st_mode & 0o077 == 0
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
#endif
