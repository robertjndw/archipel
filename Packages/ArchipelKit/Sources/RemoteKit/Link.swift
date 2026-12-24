import Foundation
import Synchronization

/// Something that talks over one channel of a link.
protocol LinkChannel: AnyObject, Sendable {
    /// Called on the link's queue, in order. An error means the far side broke its promises, and ends the link.
    func received(_ frame: Frame, on link: Link) throws(RemoteError)
    func closed(_ link: Link, _ reason: RemoteError)
}

/// One live connection to a helper, and everything multiplexed over it. Does not come back: a
/// reconnect makes a new one, and sessions move over to it.
///
/// Locks are taken in the order channel, then link. The link never calls a channel with its own lock held.
final class Link: Sendable {
    private enum Stage {
        /// The setup script talks in lines. See HelperSetup.
        case setup(MarkerScanner?, Data)
        case greeting(MarkerScanner)
        case frames(FrameDecoder)
        case closed(RemoteError)
    }

    private struct State {
        var stage: Stage
        var setupLines = FIFO<String>()
        var setupWaiter: Promise<Void>?
        var isUp = false
        var channels: [UInt32: any LinkChannel] = [:]
        var nextChannel: UInt32 = 1
        var unsent = 0
        /// Stands still while the Mac sleeps, or waking up would look like a dead connection.
        var heard = SuspendingClock.now
        var pongs: [UInt64: Promise<Void>] = [:]
        var nextPing: UInt64 = 1
    }

    /// Everything we may have queued is bounded by the windows of its channel. This is for a
    /// helper that keeps us answering and never reads the answers.
    private static let unsentLimit = 32 << 20
    private static let setupLineLimit = 4096

    /// What forwarded connections may send. The helper grants it with its greeting.
    let forwarding = ForwardingCredit()
    private let wire: any Wire
    private let idle: Duration
    private let state: Mutex<State>
    private let hello = Promise<RemoteSystem>()
    private let end = Promise<RemoteError>()

    /// `idle` is how long either side waits for a sign of life. We send one four times as often.
    init(_ wire: any Wire, hasSetup: Bool, idle: Duration = .seconds(20)) {
        self.wire = wire
        self.idle = idle
        state = Mutex(State(stage: hasSetup ? .setup(MarkerScanner(HelperSetup.marker), Data()) : .greeting(MarkerScanner(MarkerScanner.preamble))))
    }

    deinit { wire.stop() }

    func start() throws {
        try wire.start(
            onBytes: { [weak self] in self?.receive($0) },
            onEnd: { [weak self] in self?.wireEnded($0) }
        )
    }

    /// Says hello and waits for the answer. After this, channels can be opened.
    func greet() async throws -> RemoteSystem {
        let request = HelloRequest(idle_timeout_ms: UInt32(clamping: Int64(idle / .milliseconds(1))))
        send(.hello, channel: 0, try Wording.encode(request))
        let system = try await hello.value()
        guard system.proto == Wording.version else {
            let error = RemoteError.protocolMismatch(system.helperVersion)
            close(error)
            throw error
        }
        Task { [weak self, idle] in
            while (try? await Task.sleep(for: idle / 4, tolerance: idle / 20)) != nil {
                guard let self, self.keepAlive() else { return }
            }
        }
        return system
    }

    /// Why the link ended, once it has.
    func ended() async throws -> RemoteError { try await end.value() }

    var isClosed: Bool {
        state.withLock { if case .closed = $0.stage { true } else { false } }
    }

    func close(_ reason: RemoteError) {
        let left: (channels: [any LinkChannel], pongs: [Promise<Void>], setup: Promise<Void>?)? = state.withLock { state in
            if case .closed = state.stage { return nil }
            state.stage = .closed(reason)
            defer {
                state.channels = [:]
                state.pongs = [:]
            }
            return (Array(state.channels.values), Array(state.pongs.values), state.setupWaiter)
        }
        guard let left else { return }
        wire.stop()
        hello.settle(.failure(reason))
        left.setup?.settle()
        left.pongs.forEach { $0.settle(.failure(reason)) }
        left.channels.forEach { $0.closed(self, reason) }
        end.settle(.success(reason))
    }

    // MARK: Sending

    func send(_ type: FrameType, channel: UInt32, _ payload: Data = Data(), flags: UInt8 = 0) {
        // Only what a caller gave us can be too large, and `open` and `ask` check that before.
        guard let data = try? Frame(type: type, flags: flags, channel: channel, payload: payload).encoded() else { return }
        sendRaw(data)
    }

    func sendRaw(_ data: Data) {
        let fits = state.withLock { state in
            state.unsent += data.count
            return state.unsent <= Self.unsentLimit
        }
        guard fits else {
            // Not from here: the caller may hold its channel's lock, which closing needs.
            Task { self.close(.brokenProtocol("nothing is being read")) }
            return
        }
        wire.send(data) { [weak self] in
            self?.state.withLock { $0.unsent -= data.count }
        }
    }

    /// Opens a channel with `request`. Nil when the link is closed.
    func open(_ channel: any LinkChannel, _ type: FrameType, _ request: Data) throws(RemoteError) -> UInt32 {
        guard request.count <= Frame.maxPayload else { throw .tooLarge }
        let number: Result<UInt32, RemoteError> = state.withLock { state in
            guard case .frames = state.stage else { return .failure(.notConnected) }
            // Zero is the connection itself. Wrapping takes four billion channels, but not trapping is free.
            while state.nextChannel == 0 || state.channels[state.nextChannel] != nil { state.nextChannel &+= 1 }
            defer { state.nextChannel &+= 1 }
            state.channels[state.nextChannel] = channel
            return .success(state.nextChannel)
        }
        let opened = try number.get()
        send(type, channel: opened, request)
        return opened
    }

    /// Frames for it that are still on their way are ignored from now on.
    func forget(_ channel: UInt32) {
        state.withLock { _ = $0.channels.removeValue(forKey: channel) }
    }

    /// Asks one question on a channel of its own.
    func ask(_ type: FrameType, _ request: Data = Data(), expecting: FrameType, limit: Duration = .seconds(30)) async throws -> Data {
        let question = Question()
        let channel = try open(question, type, request)
        defer { forget(channel) }
        let answer = try await within(limit) { try await question.answer.value() }
        if answer.type == .err { throw FailureMessage.error(from: answer.payload) }
        guard answer.type == expecting else { throw RemoteError.brokenProtocol("unexpected answer") }
        return answer.payload
    }

    private final class Question: LinkChannel {
        let answer = Promise<Frame>()
        func received(_ frame: Frame, on _: Link) { answer.settle(.success(frame)) }
        func closed(_: Link, _ reason: RemoteError) { answer.settle(.failure(reason)) }
    }

    // MARK: Signs of life

    private func keepAlive() -> Bool {
        let silent: Duration? = state.withLock { state in
            if case .closed = state.stage { return nil }
            return SuspendingClock.now - state.heard
        }
        guard let silent else { return false }
        guard silent < idle else {
            close(.disconnected(""))
            return false
        }
        send(.ping, channel: 0)
        return true
    }

    /// Whether the far side answers within `limit`. A connection from before the Mac slept or
    /// changed networks looks alive for a long time otherwise.
    func isAnswering(within limit: Duration) async -> Bool {
        let answer = Promise<Void>()
        let number: UInt64? = state.withLock { state in
            guard case .frames = state.stage else { return nil }
            defer { state.nextPing &+= 1 }
            state.pongs[state.nextPing] = answer
            return state.nextPing
        }
        guard let number else { return false }
        var payload = Data()
        payload.append(littleEndian: number)
        send(.ping, channel: 0, payload)
        defer { state.withLock { _ = $0.pongs.removeValue(forKey: number) } }
        return (try? await within(limit) { try await answer.value() }) != nil
    }

    // MARK: Setup lines

    /// The next line the setup script printed. Throws once the connection is gone.
    func setupLine() async throws -> String {
        while true {
            let next: Result<String, RemoteError>?
            let waiter = Promise<Void>()
            next = state.withLock { state in
                if let line = state.setupLines.popFirst() { return .success(line) }
                if case let .closed(reason) = state.stage { return .failure(reason) }
                state.setupWaiter = waiter
                return nil
            }
            if let next { return try next.get() }
            try await waiter.value()
        }
    }

    // MARK: Receiving

    /// On the wire's queue, one call at a time.
    private func receive(_ bytes: Data) {
        do {
            var waiter: Promise<Void>?
            try state.withLock { state throws(RemoteError) in
                state.heard = .now
                try Self.advance(&state, bytes)
                if !state.setupLines.isEmpty {
                    waiter = state.setupWaiter
                    state.setupWaiter = nil
                }
            }
            waiter?.settle()
            while let (frame, channel) = try nextFrame() {
                if let channel { try channel.received(frame, on: self) } else { try receivedOnConnection(frame) }
            }
        } catch {
            close(error)
        }
    }

    private static func advance(_ state: inout State, _ bytes: Data) throws(RemoteError) {
        var bytes = bytes
        while true {
            switch state.stage {
            case .closed:
                return
            case .setup(var scanner?, _):
                guard let rest = try scanner.feed(bytes) else {
                    state.stage = .setup(scanner, Data())
                    return
                }
                state.stage = .setup(nil, Data())
                bytes = rest
            case let .setup(nil, partial):
                let text = partial + bytes
                guard let newline = text.firstIndex(of: UInt8(ascii: "\n")) else {
                    guard text.count <= setupLineLimit else { throw .brokenProtocol("setup line too long") }
                    state.stage = .setup(nil, text)
                    return
                }
                let line = String(decoding: text[..<newline], as: UTF8.self).plain
                guard state.setupLines.count < 16 else { throw .brokenProtocol("too many setup lines") }
                state.setupLines.append(line)
                bytes = Data(text[text.index(after: newline)...])
                state.stage = line == HelperSetup.running ? .greeting(MarkerScanner(MarkerScanner.preamble)) : .setup(nil, Data())
            case var .greeting(scanner):
                guard let rest = try scanner.feed(bytes) else {
                    state.stage = .greeting(scanner)
                    return
                }
                state.stage = .frames(FrameDecoder())
                bytes = rest
            case var .frames(decoder):
                // Out of the state while it changes, or its buffer would be copied on every read.
                state.stage = .frames(FrameDecoder())
                decoder.feed(bytes)
                state.stage = .frames(decoder)
                return
            }
        }
    }

    /// Nil when there is no whole frame. Frames for a channel that isn't open are dropped here.
    private func nextFrame() throws(RemoteError) -> (Frame, (any LinkChannel)?)? {
        try state.withLock { state throws(RemoteError) in
            guard case var .frames(decoder) = state.stage else { return nil }
            state.stage = .frames(FrameDecoder())
            defer { state.stage = .frames(decoder) }
            while let frame = try decoder.next() {
                if frame.channel == 0 { return (frame, nil) }
                if let channel = state.channels[frame.channel] { return (frame, channel) }
            }
            return nil
        }
    }

    private func receivedOnConnection(_ frame: Frame) throws(RemoteError) {
        switch frame.type {
        case .helloOK:
            let system = try Wording.decode(RemoteSystem.self, from: frame.payload)
            state.withLock { $0.isUp = true }
            hello.settle(.success(system))
        case .err:
            guard case let .refused(code, message) = FailureMessage.error(from: frame.payload) else { return }
            throw code == "ProtocolMismatch" ? .protocolMismatch(message) : .brokenProtocol("\(code) \(message)")
        case .pong:
            guard let number = frame.payload.littleEndian(UInt64.self) else { return }
            state.withLock { $0.pongs.removeValue(forKey: number) }?.settle()
        case .window:
            guard let bytes = frame.payload.littleEndian(UInt32.self) else { return }
            forwarding.grant(Int(bytes), on: self)
        default:
            break
        }
    }

    private func wireEnded(_ end: WireEnd) {
        let reason: RemoteError = state.withLock { state in
            switch state.stage {
            case .setup(.some, _): return SSH.failure(end)
            case .closed: return .disconnected("")
            case .setup(nil, _), .greeting, .frames:
                // ssh itself exits with 255. Anything else is the exit status of what ran over there.
                if state.isUp || end.status == nil || end.status == 255 { return .disconnected(end.reason) }
                return .helperFailed(end.reason)
            }
        }
        close(reason)
    }
}
