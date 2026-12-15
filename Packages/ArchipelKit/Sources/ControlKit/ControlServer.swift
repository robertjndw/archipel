import ArchipelCore
import Darwin
import Foundation
import Synchronization

/// Answers the `archipel` command on its own Unix domain socket: one JSON line in, one JSON line
/// out, then the connection is closed.
///
/// Unlike the hook socket, only reading the request has a deadline. A command such as creating a
/// worktree can wait on a fetch for minutes, so the handler runs as long as it needs, and the
/// client keeps the connection open to wait for it. When the client goes away first, ctrl-C
/// included, its handler's task is cancelled.
///
/// The server can be stopped and started again, since the user can turn the command off and on
/// while the app runs. `start` while running does nothing.
public final class ControlServer: Sendable {
    public typealias Handler = @Sendable (ControlRequest) async -> ControlResponse

    public let socketURL: URL

    struct Limits: Sendable {
        /// For the request only. The command writes it at once, so this only ever ends a client that
        /// connected and then went quiet.
        var readDeadline: TimeInterval = 5
        /// How long a reply may sit without the client reading any of it. The command reads as soon
        /// as it has sent, so only a stopped or stuck process comes near this.
        var writeStallTimeout: TimeInterval = 60
        /// Commands are rare and short apart from a fetch, but they share the app's descriptors with
        /// its terminals.
        var maxConnections = 32
    }

    private let handler: Handler
    private let limits: Limits
    private let queue = DispatchQueue(label: "archipel.control-server")
    private let state = Mutex<Run?>(nil)

    public convenience init(socketURL: URL, handler: @escaping Handler) {
        self.init(socketURL: socketURL, limits: Limits(), handler: handler)
    }

    init(socketURL: URL, limits: Limits, handler: @escaping Handler) {
        self.socketURL = socketURL
        self.limits = limits
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// Throws `UnixSocketError` when the path is too long, another app answers on it, or the
    /// socket cannot be made; a folder that cannot be created throws Foundation's error.
    public func start() throws {
        try state.withLock { run in
            guard run == nil else { return }
            let connections = Connections(limits: limits, handler: handler, queue: queue)
            let listener = try UnixSocketListener(path: socketURL.path, queue: queue) { fd in
                connections.accept(fd)
            }
            run = Run(listener: listener, connections: connections)
        }
    }

    /// Stops listening, removes the socket file and cancels the handlers still running. Their
    /// clients are hung up on without a reply. Safe to call twice.
    public func stop() {
        guard let run = state.withLock({ run in
            defer { run = nil }
            return run
        }) else { return }
        run.listener.stop()
        queue.async { run.connections.closeAll() }
    }

    private struct Run: Sendable {
        var listener: UnixSocketListener
        var connections: Connections
    }
}

/// The connections of one run of the server. Only touched on the server's serial queue, hence the
/// unchecked Sendable.
private final class Connections: @unchecked Sendable {
    let limits: ControlServer.Limits
    let handler: ControlServer.Handler
    let queue: DispatchQueue
    var open: [ObjectIdentifier: ControlConnection] = [:]
    var bytes = [UInt8](repeating: 0, count: 64 * 1024)
    private var isClosed = false

    init(limits: ControlServer.Limits, handler: @escaping ControlServer.Handler, queue: DispatchQueue) {
        self.limits = limits
        self.handler = handler
        self.queue = queue
    }

    func accept(_ fd: Int32) {
        // The socket file is 0600 already. This is for the case where its folder's permissions or
        // an inherited descriptor let someone else's process reach it anyway.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard !isClosed, getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else {
            close(fd)
            return
        }
        guard open.count < limits.maxConnections else {
            close(fd)
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connection = ControlConnection(fd: fd, connections: self)
        open[ObjectIdentifier(connection)] = connection
        connection.start()
    }

    func closeAll() {
        isClosed = true
        for connection in open.values {
            connection.close()
        }
    }
}

/// One client, from reading its request to writing the reply. Only touched on the server queue,
/// which is what makes the unchecked Sendable conformance sound.
private final class ControlConnection: @unchecked Sendable {
    private enum Phase {
        case reading
        case handling(Task<Void, Never>)
        case writing
        case closed
    }

    private let fd: Int32
    /// Strong on purpose: the connection takes itself out of `open` when its last source is
    /// cancelled, which is what ends the cycle.
    private let connections: Connections
    private let readSource: any DispatchSourceRead
    private var writeSource: (any DispatchSourceWrite)?
    private var phase = Phase.reading
    private var request = Data()
    private var reply = Data()
    private var replyOffset = 0
    /// Bumped on every write that makes progress, so a stall timer set earlier knows it is stale.
    private var writeProgress = 0
    private var liveSources = 0

    init(fd: Int32, connections: Connections) {
        self.fd = fd
        self.connections = connections
        readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: connections.queue)
    }

    func start() {
        // The handlers keep the connection alive until the sources are cancelled.
        readSource.setEventHandler { self.readAvailable() }
        readSource.setCancelHandler { self.sourceCancelled() }
        liveSources += 1
        readSource.resume()
        // Weak, so a connection that is long done is not kept until the deadline. A request that
        // is still incomplete by then is dropped without an answer: whoever sent half of one is
        // not waiting for it.
        connections.queue.asyncAfter(deadline: .now() + connections.limits.readDeadline) { [weak self] in
            guard let self, case .reading = phase else { return }
            close()
        }
    }

    private func readAvailable() {
        while true {
            let count = connections.bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                // Past the request, the client only waits. Anything more it sends is ignored, and
                // reading it is what notices a hang-up.
                guard case .reading = phase else { continue }
                let chunk = connections.bytes[..<count]
                if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                    request.append(contentsOf: chunk[..<newline])
                    if request.count > ControlProtocol.maxRequestBytes { return refuseOversized() }
                    return received(request)
                }
                request.append(contentsOf: chunk)
                if request.count > ControlProtocol.maxRequestBytes { return refuseOversized() }
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                // End of file or an error: the client is gone, so there is nobody left to answer.
                return close()
            }
        }
    }

    private func refuseOversized() {
        request = Data()
        respond(ControlResponse(error: ControlError(String(
            format: "The request is larger than %d MiB, the most Archipel accepts.",
            ControlProtocol.maxRequestBytes >> 20
        ))))
    }

    private func received(_ line: Data) {
        request = Data()
        let decoded: ControlRequest
        switch ControlRequestDecoding.decode(line) {
        case let .failure(error):
            return respond(ControlResponse(error: error))
        case let .success(value):
            decoded = value
        }
        let handler = connections.handler
        let queue = connections.queue
        let task = Task {
            let response = await handler(decoded)
            queue.async { self.respond(response) }
        }
        phase = .handling(task)
    }

    private func respond(_ response: ControlResponse) {
        switch phase {
        case .reading, .handling: break
        case .writing, .closed: return
        }
        phase = .writing
        do {
            reply = try JSONEncoder().encode(response)
        } catch {
            reply = (try? JSONEncoder().encode(ControlResponse(error: ControlError("Archipel could not encode its answer.")))) ?? Data()
        }
        reply.append(UInt8(ascii: "\n"))
        writePending()
    }

    private func writePending() {
        guard case .writing = phase else { return }
        while replyOffset < reply.count {
            let written = reply.withUnsafeBytes { buffer in
                write(fd, buffer.baseAddress! + replyOffset, buffer.count - replyOffset)
            }
            if written > 0 {
                replyOffset += written
                writeProgress += 1
            } else if written < 0, errno == EINTR {
                continue
            } else if written < 0, errno == EAGAIN {
                return waitUntilWritable()
            } else {
                return close()
            }
        }
        close()
    }

    /// A slow reader fills the socket buffer. The rest goes out as it drains, without holding the
    /// queue the other connections share.
    private func waitUntilWritable() {
        if writeSource == nil {
            let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: connections.queue)
            source.setEventHandler { self.writePending() }
            source.setCancelHandler { self.sourceCancelled() }
            liveSources += 1
            writeSource = source
            source.resume()
        }
        let progress = writeProgress
        connections.queue.asyncAfter(deadline: .now() + connections.limits.writeStallTimeout) { [weak self] in
            guard let self, case .writing = phase, writeProgress == progress else { return }
            close()
        }
    }

    func close() {
        if case .closed = phase { return }
        if case let .handling(task) = phase {
            task.cancel()
        }
        phase = .closed
        readSource.cancel()
        writeSource?.cancel()
    }

    /// The descriptor is closed only once every source on it is cancelled, since a source still
    /// watching a closed descriptor could fire on whatever reuses its number.
    private func sourceCancelled() {
        liveSources -= 1
        guard liveSources == 0 else { return }
        Darwin.close(fd)
        connections.open[ObjectIdentifier(self)] = nil
    }
}

/// Reads a request line and turns what cannot be read into an answer in plain words.
enum ControlRequestDecoding {
    private struct VersionProbe: Decodable {
        var version: Int?
    }

    static func decode(_ line: Data) -> Result<ControlRequest, ControlError> {
        let object = try? JSONSerialization.jsonObject(with: line)
        guard let fields = object as? [String: Any] else {
            return .failure(ControlError("Archipel could not read the request: it is not a JSON object."))
        }
        do {
            return .success(try JSONDecoder().decode(ControlRequest.self, from: line))
        } catch {
            // Keys are only ever added, so an older app reads most of what a newer command sends.
            // What it cannot read from a newer one is a command or option it does not have yet,
            // and the useful answer then is to update, not what went wrong in decoding.
            let probe = try? JSONDecoder().decode(VersionProbe.self, from: line)
            if let version = probe?.version, version > ControlProtocol.version {
                return .failure(ControlError(
                    "This archipel command is newer than the running Archipel. Restart Archipel to finish its update, or update it."
                ))
            }
            if let error = error as? DecodingError, case let .typeMismatch(_, context) = error,
               context.codingPath.map(\.stringValue) == ["command"],
               let command = fields["command"] as? [String: Any], let name = command.keys.first {
                return .failure(ControlError("Archipel does not know the command \"\(name)\". It may be newer than the running Archipel."))
            }
            return .failure(ControlError("Archipel could not read the request: \(describe(error))"))
        }
    }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? DecodingError else { return error.localizedDescription }
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map(\.stringValue).filter { !$0.hasPrefix("_") }.joined(separator: ".")
        }
        switch error {
        case let .keyNotFound(key, context):
            let parent = path(context)
            return parent.isEmpty ? "\(key.stringValue) is missing." : "\(key.stringValue) is missing from \(parent)."
        case let .typeMismatch(_, context), let .valueNotFound(_, context), let .dataCorrupted(context):
            let at = path(context)
            return at.isEmpty ? context.debugDescription : "\(at) has the wrong type."
        @unknown default:
            return error.localizedDescription
        }
    }
}
