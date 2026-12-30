import Darwin
import Foundation
import Synchronization

/// Shows a `RemoteTerminal` in a Ghostty surface, which can only show the output of a program on a
/// pty. That program is `archipel-relay`: start the surface with `command` and `environment`, ask
/// for the `size` to attach the terminal with, and then `show` it.
///
/// The surface can be closed at any time. The relay then lets go of the terminal, and the session on
/// the machine goes on. When the session ends, the program in the surface exits with its status.
///
/// Stays alive while the program in the surface runs, until `stop()`.
public final class RemoteTerminalRelay: Sendable {
    /// Exit statuses of the program in the surface when it is not the session's own. A session can
    /// end with the same numbers, so ask the terminal's `end` to be sure.
    public static let takenOverStatus: Int32 = 253
    public static let lostStatus: Int32 = 254
    /// The relay lost this app, or was stopped.
    public static let stoppedStatus: Int32 = 255

    static let socketVariable = "ARCHIPEL_RELAY_SOCKET"
    static let tokenVariable = "ARCHIPEL_RELAY_TOKEN"
    /// Input that may be here at once. More waits in the pty.
    private static let inputWindow = 256 * 1024
    private static let messageLimit = 64 * 1024

    private struct State {
        var fd: Int32?
        var reader: (any DispatchSourceRead)?
        var received = Data()
        var isStopped = false
        var size: TerminalSize?
        var terminal: RemoteTerminal?
        var tasks: [Task<Void, Never>] = []
        var sorter: AnswerSorter
        var alarm: ContinuousClock.Instant?
        /// Set while the relay has output it did not write yet.
        var writing: Promise<Void>?
        /// Settled once no question is open.
        var quiet: Promise<Void>?
        /// Typed text, and how much of the window it gives back. That is more than the text when
        /// there were answers in between.
        var typed = FIFO<(bytes: Data, credit: Int)>()
        var wake: Promise<Void>?
    }

    /// Run by a shell, as `TerminalSession.Configuration` expects it.
    public let command: String
    public let environment: [String: String]

    private let folder: String
    private let token: String
    private let listener: any DispatchSourceRead
    private let accepting = DispatchQueue(label: "archipel.relay.accept", attributes: .concurrent)
    private let reading = DispatchQueue(label: "archipel.relay.read")
    /// Blocks while the relay is busy, which it is as long as Ghostty is.
    private let writer = DispatchQueue(label: "archipel.relay.write")
    private let firstSize = Promise<TerminalSize>()
    private let state: Mutex<State>

    /// `program` is `archipel-relay`.
    public convenience init(program: URL) throws {
        try self.init(program: program, patience: AnswerSorter.patience)
    }

    /// `patience` is how long the terminal has to answer a question.
    init(program: URL, patience: Duration) throws {
        state = Mutex(State(sorter: AnswerSorter(patience: patience)))
        token = (0..<4).map { _ in String(UInt64.random(in: .min ... .max), radix: 16) }.joined(separator: "-")
        // mkdtemp makes it 0700, so other users can't reach the socket.
        var template = Array((NSTemporaryDirectory() + "archipel-term-XXXXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        folder = String(decoding: template.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        command = Shell.quoted(program.path(percentEncoded: false))
        environment = [Self.socketVariable: folder + "/s", Self.tokenVariable: token]
        let fd: Int32
        do {
            fd = try Askpass.listen(at: folder + "/s")
        } catch {
            Darwin.rmdir(folder)
            throw error
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: accepting)
        listener.setCancelHandler { Darwin.close(fd) }
        listener.setEventHandler { [weak self] in
            let connection = accept(fd, nil, nil)
            guard connection >= 0 else { return }
            guard let self else { return _ = Darwin.close(connection) }
            accepting.async { self.greet(connection) }
        }
        listener.resume()
    }

    deinit { stop() }

    /// The surface's size, once its program runs. Throws `sessionEnded` when it is closed before.
    public func size() async throws -> TerminalSize { try await firstSize.value() }

    /// Starts passing output and input back and forth. What was typed until now goes first. Once
    /// only: another terminal needs another surface.
    public func show(_ terminal: RemoteTerminal) {
        let isShown = state.withLock { state in
            guard !state.isStopped, state.terminal == nil else { return false }
            state.terminal = terminal
            // It may have changed while the terminal was attached with the first one.
            if let size = state.size { terminal.resize(to: size) }
            state.tasks = [Task { await self.passOutput(of: terminal) }, Task { await self.passInput(to: terminal) }]
            return true
        }
        if !isShown { terminal.detach() }
    }

    /// Ends the program in the surface with `stoppedStatus` and lets go of the terminal. The session
    /// goes on.
    public func stop() {
        let old: State? = state.withLock { state in
            guard !state.isStopped else { return nil }
            defer {
                state.isStopped = true
                (state.fd, state.reader, state.writing, state.quiet, state.wake) = (nil, nil, nil, nil, nil)
                state.tasks = []
                state.typed.removeAll()
            }
            return state
        }
        guard let old else { return }
        listener.cancel()
        Darwin.unlink(folder + "/s")
        Darwin.rmdir(folder)
        if let fd = old.fd {
            // Wakes up a write that waits for the relay. Closing comes after the last one.
            Darwin.shutdown(fd, SHUT_RDWR)
            old.reader?.setCancelHandler { [writer] in writer.async { Darwin.close(fd) } }
            old.reader?.cancel()
        }
        old.tasks.forEach { $0.cancel() }
        old.terminal?.detach()
        firstSize.settle(.failure(RemoteError.sessionEnded))
        [old.writing, old.quiet, old.wake].forEach { $0?.settle() }
    }

    // MARK: The relay

    /// On the accepting queue. Takes over `fd`. The first with the right token is the relay.
    private func greet(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        // Accepted sockets inherit it from the listener.
        _ = fcntl(fd, F_SETFL, 0)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var uid: uid_t = 0
        var gid: gid_t = 0
        let hello = Self.message("H", Data(token.utf8))
        var received = Data(count: hello.count)
        let count = received.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(), count == hello.count, received == hello else { return _ = Darwin.close(fd) }

        let isFirst = state.withLock { state in
            guard !state.isStopped, state.fd == nil else { return false }
            state.fd = fd
            let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: reading)
            reader.setEventHandler { [weak self] in self?.readRelay(fd) }
            state.reader = reader
            reader.resume()
            send("G", Self.number(Self.inputWindow), state)
            return true
        }
        guard isFirst else { return _ = Darwin.close(fd) }
        listener.cancel()
        Darwin.unlink(folder + "/s")
    }

    private static func number(_ value: Int) -> Data {
        var data = Data()
        data.append(littleEndian: UInt32(value))
        return data
    }

    private static func message(_ type: Unicode.Scalar, _ payload: Data) -> Data {
        Data([UInt8(ascii: type)]) + number(payload.count) + payload
    }

    /// Under the lock, so that nothing is queued behind the closing of the socket.
    private func send(_ type: Unicode.Scalar, _ payload: Data, _ state: borrowing State) {
        guard let fd = state.fd else { return }
        writer.async {
            var rest = Self.message(type, payload)[...]
            while !rest.isEmpty {
                let count = rest.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                // The reader notices as well and cleans up.
                guard count > 0 else { return }
                rest = rest.dropFirst(count)
            }
        }
    }

    /// On the reading queue.
    private func readRelay(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        if count < 0, [EAGAIN, EINTR].contains(errno) { return }
        guard count > 0 else { return stop() }
        let isFine = state.withLock { state in
            guard !state.isStopped else { return true }
            state.received.append(contentsOf: buffer[..<count])
            while state.received.count >= 5 {
                let length = Int(state.received.dropFirst().littleEndian(UInt32.self) ?? .max)
                guard length <= Self.messageLimit else { return false }
                guard state.received.count >= 5 + length else { break }
                let type = state.received[state.received.startIndex]
                let payload = Data(state.received.dropFirst(5).prefix(length))
                state.received = Data(state.received.dropFirst(5 + length))
                handle(type, payload, &state)
            }
            return true
        }
        if !isFine { stop() }
    }

    private func handle(_ type: UInt8, _ payload: Data, _ state: inout State) {
        switch type {
        case UInt8(ascii: "S"):
            let parts = stride(from: 0, to: 8, by: 2).compactMap { payload.dropFirst($0).littleEndian(UInt16.self) }
            // A surface that was not laid out yet has none.
            guard parts.count == 4, parts[0] > 0, parts[1] > 0 else { return }
            let size = TerminalSize(columns: parts[0], rows: parts[1], pixelWidth: parts[2], pixelHeight: parts[3])
            state.size = size
            state.terminal?.resize(to: size)
            firstSize.settle(.success(size))
        case UInt8(ascii: "I"):
            perform(state.sorter.read(payload, now: .now), credit: payload.count, &state)
        case UInt8(ascii: "W"):
            state.writing?.settle()
            state.writing = nil
        default:
            break
        }
    }

    // MARK: Output

    private func passOutput(of terminal: RemoteTerminal) async {
        while let output = await terminal.next() {
            let written = Promise<Void>()
            let isSent = state.withLock { state in
                guard !state.isStopped else { return false }
                state.writing = written
                let (bytes, actions) = state.sorter.write(output.bytes, question: output.question, now: .now)
                send("O", bytes, state)
                perform(actions, &state)
                return true
            }
            guard isSent, (try? await written.value()) != nil else { return }
        }
        guard !Task.isCancelled, let end = terminal.end else { return }
        // Answers that are still to come would be shown as text once the pty is back to normal.
        let quiet: Promise<Void>? = state.withLock { state in
            guard state.sorter.hasOpenQuestions, !state.isStopped else { return nil }
            let quiet = Promise<Void>()
            state.quiet = quiet
            return quiet
        }
        _ = try? await quiet?.value()
        let status = switch end {
        case let .exited(exit): exit.status
        case .takenOver: Self.takenOverStatus
        case .lost: Self.lostStatus
        case .detached: Self.stoppedStatus
        }
        state.withLock { send("X", Data([UInt8(truncatingIfNeeded: status)]), $0) }
    }

    // MARK: Input

    private func perform(_ actions: [AnswerSorter.Action], credit: Int = 0, _ state: inout State) {
        var typed = Data()
        for action in actions {
            switch action {
            case let .typed(bytes): typed += bytes
            // Fails only when far too many wait, and then this one is not missed.
            case let .answer(question, bytes): try? state.terminal?.answer(question, with: bytes)
            }
        }
        if !typed.isEmpty || credit > 0 {
            state.typed.append((typed, credit))
            state.wake?.settle()
            state.wake = nil
        }
        if !state.sorter.hasOpenQuestions {
            state.quiet?.settle()
            state.quiet = nil
        }
        setAlarm(&state)
    }

    private func setAlarm(_ state: inout State) {
        guard let deadline = state.sorter.deadline, state.alarm.map({ deadline < $0 }) ?? true else { return }
        state.alarm = deadline
        let delay = max(ContinuousClock.now.duration(to: deadline), .zero) / .seconds(1)
        reading.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.state.withLock { state in
                if state.alarm == deadline { state.alarm = nil }
                guard !state.isStopped else { return }
                self?.perform(state.sorter.tick(.now), &state)
            }
        }
    }

    /// Text goes in as fast as the session takes it. Until then its share of the window is not given
    /// back, so a large paste waits in the pty, and what the relay says about output is not behind it.
    private func passInput(to terminal: RemoteTerminal) async {
        while !Task.isCancelled {
            let step: (next: (bytes: Data, credit: Int)?, wait: Promise<Void>?) = state.withLock { state in
                if let next = state.typed.popFirst() { return (next, nil) }
                guard !state.isStopped else { return (nil, nil) }
                let wake = Promise<Void>()
                state.wake = wake
                return (nil, wake)
            }
            if let wait = step.wait {
                _ = try? await wait.value()
                continue
            }
            guard let next = step.next else { return }
            // Fails when the session is over. Nobody is there to read it then.
            if !next.bytes.isEmpty { try? await terminal.channel.sendWhenPossible(next.bytes) }
            if next.credit > 0 { state.withLock { send("G", Self.number(next.credit), $0) } }
        }
    }
}
