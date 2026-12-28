import Darwin
import Foundation
import Synchronization

/// Something ssh needs from the user before it can go on.
public enum SSHQuestion: Sendable, Equatable {
    /// This Mac has not seen the machine before. Answer `.accept` once the user has compared the
    /// fingerprint, after which ssh remembers the key.
    case hostKey(HostKey)
    /// A password, a key's passphrase or a one-time code. The text comes from ssh, and for some
    /// sign-in methods partly from the machine.
    case secret(prompt: String)
    /// Nothing to answer: ssh waits for something else, such as a touch on a security key. What the
    /// handler returns is ignored. Its task is cancelled once ssh has what it waited for.
    case notice(String)

    public struct HostKey: Sendable, Equatable {
        /// The name and address as ssh shows them. With a jump host this can be another machine
        /// than the one the user picked.
        public let host: String
        public let algorithm: String
        public let fingerprint: String

        public init(host: String, algorithm: String, fingerprint: String) {
            self.host = host
            self.algorithm = algorithm
            self.fingerprint = fingerprint
        }
    }
}

public enum SSHAnswer: Sendable, CustomStringConvertible, CustomReflectable {
    case accept
    case secret(String)

    // An answer that ends up in a log by accident must not show the secret.
    public var description: String { "SSHAnswer" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Asks the user. Nil means no: the connection attempt ends. Its task is cancelled when ssh gives
/// up in the meantime, so that a sheet can go away.
public typealias SSHQuestionHandler = @MainActor @Sendable (SSHQuestion) async -> SSHAnswer?

/// The app's side of `archipel-askpass`, for one connection attempt.
///
/// ssh runs that program with the question as its argument and reads the answer from its output. The
/// program passes both through a socket only this user can open, and names a token only ssh got, so
/// another program cannot make the app ask for a password on its behalf.
final class Askpass: Sendable {
    static let socketVariable = "ARCHIPEL_ASKPASS_SOCKET"
    static let tokenVariable = "ARCHIPEL_ASKPASS_TOKEN"
    private static let requestLimit = 64 * 1024

    private struct State {
        var tasks: [UUID: Task<Void, Never>] = [:]
        var failure: RemoteError?
        var isStopped = false
    }

    private let folder: String
    private let token: String
    private let source: any DispatchSourceRead
    // Concurrent, because each connection blocks a thread while it reads its one line.
    private let queue = DispatchQueue(label: "archipel.askpass", attributes: .concurrent)
    private let handler: SSHQuestionHandler?
    private let limit: Duration
    private let onFailure: @Sendable (RemoteError) -> Void
    private let state = Mutex(State())

    /// Without a `handler` every question fails the attempt. `onFailure` has to end ssh: told
    /// nothing, it would go on with an empty password.
    init(handler: SSHQuestionHandler?, limit: Duration = .seconds(120), onFailure: @escaping @Sendable (RemoteError) -> Void) throws {
        self.handler = handler
        self.limit = limit
        self.onFailure = onFailure
        token = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 16) }.joined(separator: "-")

        // mkdtemp makes it 0700, so other users can't reach the socket.
        var template = Array((NSTemporaryDirectory() + "archipel-ask-XXXXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        folder = String(decoding: template.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        let listener: Int32
        do {
            listener = try Self.listen(at: folder + "/s")
        } catch {
            Darwin.rmdir(folder)
            throw error
        }
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: queue)
        source.setCancelHandler { Darwin.close(listener) }
        source.setEventHandler { [weak self] in
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return }
            guard let self else { return _ = Darwin.close(fd) }
            queue.async { self.serve(fd) }
        }
        source.resume()
    }

    deinit { stop() }

    /// What the ssh process needs to find its way here.
    func environment(program: URL) -> [String: String] {
        [
            "SSH_ASKPASS": program.path(percentEncoded: false),
            // Without this ssh looks for a terminal first, and only asks us if there is a display.
            "SSH_ASKPASS_REQUIRE": "force",
            Self.socketVariable: folder + "/s",
            Self.tokenVariable: token,
        ]
    }

    /// Set when the attempt failed because of a question, which ssh itself reports as something else.
    var failure: RemoteError? { state.withLock { $0.failure } }
    /// Time spent in front of the user does not count against the machine.
    var isWaiting: Bool { state.withLock { !$0.tasks.isEmpty } }

    func stop() {
        let tasks: [Task<Void, Never>]? = state.withLock { state in
            guard !state.isStopped else { return nil }
            state.isStopped = true
            return Array(state.tasks.values)
        }
        guard let tasks else { return }
        tasks.forEach { $0.cancel() }
        source.cancel()
        Darwin.unlink(folder + "/s")
        Darwin.rmdir(folder)
    }

    private static func listen(at path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Several events can be queued for one connection, and a second accept must not hang.
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        return fd
    }

    // MARK: One question

    private struct Request: Decodable {
        let token: String
        let prompt: String
        let kind: String?
    }

    /// On the queue. Takes over `fd`.
    private func serve(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Accepted sockets inherit it from the listener.
        _ = fcntl(fd, F_SETFL, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              let line = Self.readLine(fd),
              let request = try? JSONDecoder().decode(Request.self, from: line), request.token == token
        else { return _ = Darwin.close(fd) }

        switch Self.question(prompt: request.prompt, kind: request.kind) {
        case let .notice(text):
            show(text, fd)
        case .unknown:
            // Closing without an answer is a no.
            Darwin.close(fd)
        case let .question(question):
            ask(question, fd)
        }
    }

    private func ask(_ question: SSHQuestion, _ fd: Int32) {
        guard let handler else { return refuse(fd, .needsAnswer) }
        let id = UUID()
        // Registered under the lock, so `stop` either sees the task or keeps it from starting.
        let isStarted = state.withLock { state in
            guard !state.isStopped else { return false }
            state.tasks[id] = Task { [self, limit] in
                // Through a promise, so that a handler which ignores being cancelled is left behind
                // instead of holding everything up.
                let answer = Promise<SSHAnswer?>()
                let asking = Task { answer.settle(.success(await handler(question))) }
                let given = try? await within(limit) { try await answer.value() }
                asking.cancel()
                answered(question, given ?? nil, fd, id)
            }
            return true
        }
        if !isStarted { Darwin.close(fd) }
    }

    /// ssh does not read an answer here. It goes on by itself and then ends the program, which is how
    /// we know that the notice can go.
    private func show(_ text: String, _ fd: Int32) {
        guard let handler else { return refuse(fd, .needsAnswer) }
        let id = UUID()
        let over = Promise<Void>()
        let hangup = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        hangup.setEventHandler {
            over.settle()
            // Or it would be called over and over.
            hangup.cancel()
        }
        hangup.setCancelHandler { Darwin.close(fd) }
        hangup.activate()
        let isStarted = state.withLock { state in
            guard !state.isStopped else { return false }
            state.tasks[id] = Task { [self, limit] in
                let showing = Task { _ = await handler(.notice(text)) }
                do {
                    try await within(limit) { try await over.value() }
                } catch {
                    if !Task.isCancelled { fail(.questionUnanswered) }
                }
                showing.cancel()
                self.state.withLock { _ = $0.tasks.removeValue(forKey: id) }
                hangup.cancel()
            }
            return true
        }
        if !isStarted { hangup.cancel() }
    }

    private func answered(_ question: SSHQuestion, _ answer: SSHAnswer?, _ fd: Int32, _ id: UUID) {
        state.withLock { _ = $0.tasks.removeValue(forKey: id) }
        switch (question, answer) {
        case (.hostKey, .accept):
            queue.async { Self.reply("yes", to: fd) }
        case let (.secret, .secret(text)) where !text.contains(where: \.isNewline):
            queue.async { Self.reply(text, to: fd) }
        case (.hostKey, _):
            refuse(fd, .hostKeyNotAccepted)
        case (.secret, _), (.notice, _):
            refuse(fd, .questionUnanswered)
        }
    }

    /// Closes last: that lets ssh go on, and by then the reason has to be known and ssh told to end.
    private func refuse(_ fd: Int32, _ error: RemoteError) {
        fail(error)
        Darwin.close(fd)
    }

    private func fail(_ error: RemoteError) {
        let isFirst = state.withLock { state in
            guard !state.isStopped, state.failure == nil else { return false }
            state.failure = error
            return true
        }
        if isFirst { onFailure(error) }
    }

    enum Reading: Equatable {
        case question(SSHQuestion)
        /// "Touch your security key": ssh wants it shown, not answered.
        case notice(String)
        case unknown
    }

    /// `kind` is what ssh puts in SSH_ASKPASS_PROMPT.
    static func question(prompt: String, kind: String?) -> Reading {
        if kind == "none" { return .notice(prompt.plain) }
        if prompt.contains("(yes/no") || prompt.contains("'yes'") || kind == "confirm" {
            guard let host = prompt.firstMatch(of: /The authenticity of host '([^'\n]+)' can't be established/),
                  let key = prompt.firstMatch(of: /(\S+) key fingerprint is:?\s+(\S+?)\.?(?:\s|$)/)
            else { return .unknown }
            return .question(.hostKey(.init(host: String(host.1).plain, algorithm: String(key.1).plain, fingerprint: String(key.2).plain)))
        }
        return .question(.secret(prompt: prompt.plain))
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while line.count <= requestLimit {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            line.append(contentsOf: buffer[..<count])
            if let newline = line.firstIndex(of: UInt8(ascii: "\n")) { return line[..<newline] }
        }
        return nil
    }

    /// A plus sign first, so that an empty answer differs from none.
    private static func reply(_ text: String, to fd: Int32) {
        var rest = Data(("+" + text).utf8)[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            rest = rest.dropFirst(count)
        }
        Darwin.close(fd)
    }
}
