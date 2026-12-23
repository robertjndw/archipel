import Foundation
import Network
import Synchronization

/// The part of a request that is there before its body.
struct HTTPHead: Sendable, Equatable {
    var method: String
    var target: String
    /// By lowercased name. A repeated header has its values joined, so one that is checked for a
    /// single value fails that check when it is sent twice.
    var headers: [String: String]

    init?(_ bytes: Data) {
        guard let text = String(data: bytes, encoding: .utf8) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        let request = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard request.count == 3, request[2] == "HTTP/1.1", request[1].hasPrefix("/") else { return nil }
        method = String(request[0])
        target = String(request[1])
        headers = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return nil }
            let name = line[..<colon].lowercased()
            guard name.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F }) else { return nil }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
    }
}

struct HTTPReply: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body = Data()

    static func json(_ body: Data, status: Int = 200) -> HTTPReply {
        HTTPReply(status: status, headers: ["Content-Type": "application/json"], body: body)
    }

    fileprivate var encoded: Data {
        // The reason after the status may be left out, and nobody reads it.
        var text = "HTTP/1.1 \(status) \r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
        return Data((text + "Content-Length: \(body.count)\r\n\r\n").utf8) + body
    }
}

/// Lets a handler send its answer in pieces, for one that takes long.
final class HTTPStream: Sendable {
    private let connection: NWConnection
    private let hasEnded = Mutex(false)

    fileprivate init(_ connection: NWConnection) {
        self.connection = connection
    }

    func begin(_ headers: [String: String]) async throws {
        var text = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
        try await write(Data((text + "\r\n").utf8))
    }

    func send(_ bytes: Data) async throws {
        guard !bytes.isEmpty else { return }
        try await write(Data((String(bytes.count, radix: 16) + "\r\n").utf8) + bytes + Data("\r\n".utf8))
    }

    fileprivate func end() async throws {
        try await write(Data("0\r\n\r\n".utf8), isLast: true)
    }

    /// Nothing goes out after the end: a late piece would land in the answer to the next request.
    private func write(_ bytes: Data, isLast: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            hasEnded.withLock { hasEnded in
                guard !hasEnded else { return continuation.resume(throwing: CancellationError()) }
                hasEnded = isLast
                connection.send(content: bytes, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }
    }
}

/// A small HTTP server that only programs on this Mac can reach. One request at a time per connection.
final class LoopbackServer: Sendable {
    struct Limits: Sendable {
        var head = 16 << 10
        var body = 12 << 20
        /// Also bounds how many requests are worked on at once.
        var connections = 32
        /// How long a connection may take to bring a request that passes the check, or a body. One that
        /// has shown who it is may be idle for longer.
        var patience: Duration = .seconds(15)
    }

    enum Verdict: Sendable {
        /// From a client that may keep its connection.
        case known
        /// Anyone could have sent it. It is answered, and that ends the connection, or strangers would
        /// use them up.
        case anyone
        case refused(HTTPReply)
    }

    /// Looks at a request before its body is read.
    typealias Check = @Sendable (HTTPHead, _ port: UInt16) -> Verdict
    /// Cancelled when the client goes away. Nil when the answer went through the stream.
    typealias Handler = @Sendable (HTTPHead, Data, HTTPStream) async -> HTTPReply?

    private struct State {
        var listener: NWListener?
        var isStopped = false
        var connections: [ObjectIdentifier: (NWConnection, Task<Void, Never>)] = [:]
    }

    private let limits: Limits
    private let check: Check
    private let handler: Handler
    private let queue = DispatchQueue(label: "remote-claude.loopback")
    private let state = Mutex(State())

    init(limits: Limits = Limits(), check: @escaping Check, handler: @escaping Handler) {
        self.limits = limits
        self.check = check
        self.handler = handler
    }

    deinit { stop() }

    /// Listens on a port the system picks and returns it.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let ready = AsyncThrowingStream<UInt16, any Error> { continuation in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    continuation.yield(listener?.port?.rawValue ?? 0)
                    continuation.finish()
                case let .failed(error), let .waiting(error): continuation.finish(throwing: error)
                case .cancelled: continuation.finish(throwing: CancellationError())
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let port = listener?.port?.rawValue else { return connection.cancel() }
                accept(connection, port: port)
            }
        }
        try state.withLock { state in
            guard !state.isStopped, state.listener == nil else { throw CancellationError() }
            state.listener = listener
        }
        listener.start(queue: queue)
        for try await port in ready where port != 0 { return port }
        throw CancellationError()
    }

    /// Ends every connection, which cancels what is being worked on.
    func stop() {
        let (listener, connections) = state.withLock { state in
            state.isStopped = true
            defer { (state.listener, state.connections) = (nil, [:]) }
            return (state.listener, state.connections.values)
        }
        listener?.cancel()
        for (connection, task) in connections {
            task.cancel()
            connection.cancel()
        }
    }

    private func accept(_ connection: NWConnection, port: UInt16) {
        let id = ObjectIdentifier(connection)
        let isAccepted = state.withLock { state in
            guard !state.isStopped, state.connections.count < limits.connections else { return false }
            let task = Task { [weak self, limits, check, handler] in
                await Self.serve(connection, port: port, limits: limits, check: check, handler: handler)
                connection.cancel()
                self?.state.withLock { _ = $0.connections.removeValue(forKey: id) }
            }
            state.connections[id] = (connection, task)
            return true
        }
        guard isAccepted else { return connection.cancel() }
        connection.start(queue: queue)
    }

    private static func serve(_ connection: NWConnection, port: UInt16, limits: Limits, check: Check, handler: @escaping Handler) async {
        var buffer = Data()
        var isKnown = false
        while !Task.isCancelled {
            let patience = isKnown && buffer.isEmpty ? nil : limits.patience
            guard let bytes = await within(patience, on: connection, { await Self.head(from: connection, &buffer, limit: limits.head) }) else { return }
            guard let head = HTTPHead(bytes) else { return await end(connection, with: HTTPReply(status: 400)) }
            switch check(head, port) {
            case .known: isKnown = true
            case .anyone: isKnown = false
            case let .refused(reply): return await end(connection, with: reply)
            }

            guard head.headers["transfer-encoding"] == nil else { return await end(connection, with: HTTPReply(status: 411)) }
            let length: Int
            switch head.headers["content-length"] {
            case nil: length = 0
            case let text?:
                guard text.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = Int(text) else {
                    return await end(connection, with: HTTPReply(status: 400))
                }
                length = number
            }
            guard length <= limits.body else { return await end(connection, with: HTTPReply(status: 413)) }
            let isComplete: Bool? = await within(limits.patience, on: connection) {
                while buffer.count < length {
                    guard let more = await connection.receiveSome() else { return nil }
                    buffer.append(more)
                }
                return true
            }
            guard isComplete != nil else { return }
            let body = Data(buffer.prefix(length))
            buffer = Data(buffer.dropFirst(length))

            let stream = HTTPStream(connection)
            let work = Task { await handler(head, body, stream) }
            // Reading on is the only way to notice that the client hung up.
            let next = Task {
                let more = await connection.receiveSome()
                if more == nil { work.cancel() }
                return more
            }
            let reply = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !isKnown, let reply { return await end(connection, with: reply) }
            do {
                if let reply { try await connection.sendAll(reply.encoded) } else { try await stream.end() }
            } catch { return }
            guard isKnown, let more = await next.value else { return }
            buffer.append(more)
        }
    }

    private static func head(from connection: NWConnection, _ buffer: inout Data, limit: Int) async -> Data? {
        let end = Data("\r\n\r\n".utf8)
        while true {
            if let range = buffer.range(of: end) {
                defer { buffer = Data(buffer[range.upperBound...]) }
                return Data(buffer[..<range.lowerBound])
            }
            guard buffer.count <= limit, let more = await connection.receiveSome() else { return nil }
            buffer.append(more)
        }
    }

    /// Ends the connection when `work` takes longer, which makes it return nil.
    private static func within<T>(_ limit: Duration?, on connection: NWConnection, _ work: () async -> T?) async -> T? {
        guard let limit else { return await work() }
        let timer = Task {
            try await Task.sleep(for: limit)
            connection.cancel()
        }
        defer { timer.cancel() }
        return await work()
    }

    private static func end(_ connection: NWConnection, with reply: HTTPReply) async {
        var reply = reply
        reply.headers["Connection"] = "close"
        try? await connection.sendAll(reply.encoded)
    }
}

private extension NWConnection {
    /// Nil once the other side is done or the connection has ended.
    func receiveSome() async -> Data? {
        await withCheckedContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 256 << 10) { data, _, _, _ in
                continuation.resume(returning: data.flatMap { $0.isEmpty ? nil : $0 })
            }
        }
    }

    func sendAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
