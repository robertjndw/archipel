import Foundation
import Synchronization

/// Marks output in which the program asked its terminal something, such as where the cursor is.
///
/// The session waits for the answer, because the real terminal knows best. It answers itself when
/// the connection drops first, so an answer that comes too late is dropped here.
public struct TerminalQuestion: Sendable, Hashable {
    let attachment: UInt64
    /// How much output the terminal has seen when it is able to answer.
    let position: UInt64
}

/// Why nothing more comes from a session.
public enum RemoteSessionEnd: Sendable, Equatable {
    case exited(RemoteExit)
    /// Another window attached to it, maybe on another Mac. It runs on there.
    case takenOver
    /// We let go of it. It runs on.
    case detached
    /// It disappeared, or it broke the protocol.
    case lost(RemoteError)
}

/// An attached session of either kind. Outlives its connections: it keeps its place in both
/// directions and goes on from there on the next link. `RemoteTerminal` and `RemoteStdio` are what
/// the app sees of it.
///
/// Every method may be called from any thread. Everything is under one lock, and it is held while
/// frames are queued, because their order on the wire has to be the order of the numbers in them.
final class SessionChannel: LinkChannel {
    struct Chunk: Sendable {
        var bytes: Data
        var question: TerminalQuestion?
        /// Number of the byte after the last one. Stdio only.
        var end: UInt64 = 0
    }

    private struct State {
        var link: Link?
        var channel: UInt32 = 0
        /// The far side has accepted us on this link.
        var isAttached = false
        var attachment: UInt64 = 0
        var end: RemoteSessionEnd?
        /// It answered an attach once, so it exists.
        var wasAttached = false
        var busyRetry = Duration.seconds(5)
        /// We are ending the session, so its hanging up is no surprise.
        var isEnding = false

        // From the session.
        var inbox = FIFO<Chunk>()
        /// Bytes in the inbox plus those the consumer has right now.
        var held = 0
        var taken: Chunk?
        var window: ReceiveWindow
        var wake: Promise<Void>?
        /// Terminal: bytes since the attach. Stdio: number of the next byte.
        var position: UInt64
        /// Terminal: number of the next byte in all the program wrote. Zero while it isn't known.
        var place: UInt64 = 0
        /// Terminal: what is still to come of the screen before the output goes on.
        var screenLeft: UInt64 = 0
        /// Stdio: everything below this was taken by the consumer.
        var consumed: UInt64

        var reports = ReportInbox()
        var reportWake: Promise<Void>?
        /// Where to confirm reports after the exit. The session waits for that until it is forgotten,
        /// or the next window would get them once more.
        weak var exitLink: Link?

        // To the session.
        var outbox: Outbox
        var credit = Credit()
        var answers = FIFO<(question: TerminalQuestion, bytes: Data)>()
        var lastAnswered: UInt64 = 0
        var wantsEOF = false
        var sentEOF = false
        var roomWaiter: Promise<Void>?
        var size: TerminalSize?
        var theme: TerminalTheme?
        var stderrWaiter: Promise<Data>?
    }

    let id: String
    private let kind: RemoteSession.Kind
    private let windowSize: Int
    private let state: Mutex<State>
    /// Whether we know all input the session ever got, so any other count means it isn't in the
    /// state we take it to be in.
    private let knowsInput: Bool
    /// Settled by the first attach.
    private let ready = Promise<Void>()

    /// A terminal answers questions with a few dozen bytes. More than this is not an answer.
    static let answerLimit = 4096
    private static let openAnswersLimit = 4096

    init(id: String, kind: RemoteSession.Kind, window: Int, inputLimit: Int, size: TerminalSize? = nil, theme: TerminalTheme? = nil, from start: UInt64 = 0, knownInput: (at: UInt64, bytes: Data)? = nil) {
        self.id = id
        self.kind = kind
        knowsInput = knownInput != nil
        // Below one chunk the peer could never send a full frame, above the helper's limit it refuses.
        windowSize = min(max(window, Frame.dataChunk), Credit.limit)
        state = Mutex(State(
            window: ReceiveWindow(size: windowSize), position: start, consumed: start,
            outbox: Outbox(limit: inputLimit, known: knownInput), size: size, theme: theme
        ))
    }

    var end: RemoteSessionEnd? { state.withLock { $0.end } }
    /// Output in our hands: received and not yet dealt with by the consumer.
    var heldBytes: Int { state.withLock { $0.held } }

    // MARK: Connections

    /// Moves over to `link`. Called again for every new one, and after `busyRetry` when the session was
    /// there before and doesn't answer now.
    func attach(to link: Link, busyRetry: Duration = .seconds(5)) {
        do {
            try state.withLock { state throws(RemoteError) in
                guard state.end == nil else { return }
                state.link = link
                state.busyRetry = busyRetry
                state.isAttached = false
                state.attachment += 1
                state.answers.removeAll()
                state.lastAnswered = 0
                state.reports.restart()
                state.credit = Credit()
                if kind == .terminal {
                    state.position = 0
                    // Half a screen is no place to go on from.
                    if state.screenLeft > 0 { (state.place, state.screenLeft) = (0, 0) }
                    if state.place == 0 { dropUnshown(&state) }
                }
                state.window = ReceiveWindow(size: windowSize, held: state.held)
                var request = AttachRequest(id: id, window: UInt32(state.window.open))
                if kind == .terminal {
                    request.size = state.size
                    request.theme = state.theme
                    request.resume_from = state.place
                } else {
                    request.resume_from = state.position
                }
                state.channel = try link.open(self, .attach, try Wording.encode(request))
            }
        } catch .notConnected {
            // The link closed in the meantime. The next one will do.
            ready.settle(.failure(RemoteError.notConnected))
        } catch {
            finish(.lost(error))
        }
    }

    /// Waits for the outcome of the first attach.
    func attached() async throws {
        try await ready.value()
    }

    func closed(_ link: Link, _ reason: RemoteError) {
        let stderr: Promise<Data>? = state.withLock { state in
            guard state.link === link || state.exitLink === link else { return nil }
            state.link = nil
            state.isAttached = false
            defer { state.stderrWaiter = nil }
            return state.stderrWaiter
        }
        stderr?.settle(.failure(reason))
        ready.settle(.failure(reason))
    }

    func detach() {
        state.withLock { state in
            guard state.end == nil, let link = state.link else { return }
            link.send(.detach, channel: state.channel)
        }
        finish(.detached)
    }

    /// Call before asking the machine to end the session, and `finish` with the outcome after.
    func expectEnd() {
        state.withLock { $0.isEnding = true }
    }

    /// The first end counts.
    func finish(_ end: RemoteSessionEnd) {
        let waiting: (wakes: [Promise<Void>?], stderr: Promise<Data>?)? = state.withLock { state in
            guard state.end == nil else { return nil }
            state.end = end
            // After an exit the program's last words can still be asked for.
            if case .exited = end, kind == .stdio {} else { state.link?.forget(state.channel) }
            switch end {
            case .exited: state.exitLink = state.link
            case .takenOver, .detached: state.reports.drop()
            case .lost: break
            }
            state.link = nil
            state.isAttached = false
            defer { (state.wake, state.reportWake, state.roomWaiter, state.stderrWaiter) = (nil, nil, nil, nil) }
            return ([state.wake, state.reportWake, state.roomWaiter], state.stderrWaiter)
        }
        guard let waiting else { return }
        waiting.wakes.forEach { $0?.settle() }
        waiting.stderr?.settle(.failure(RemoteError.sessionEnded))
        if case let .lost(error) = end { ready.settle(.failure(error)) } else { ready.settle(.failure(RemoteError.sessionEnded)) }
    }

    /// Whether an exited program's last words can still be asked for, until `release()`.
    var isHeldAfterExit: Bool {
        kind == .stdio && state.withLock { $0.exitLink.map { !$0.isClosed } ?? false }
    }

    /// Call when the machine has forgotten the session. An exited one stays known to its link until
    /// then, and would for as long as the connection lasts.
    func release() {
        let stderr: Promise<Data>? = state.withLock { state in
            guard state.end != nil else { return nil }
            state.exitLink?.forget(state.channel)
            state.exitLink = nil
            defer { state.stderrWaiter = nil }
            return state.stderrWaiter
        }
        stderr?.settle(.failure(RemoteError.sessionEnded))
    }

    // MARK: From the session

    func received(_ frame: Frame, on link: Link) throws(RemoteError) {
        var ended: RemoteSessionEnd?
        var settled: [Promise<Void>] = []
        var stderr: Promise<Data>?
        var isReady = false
        var retry: Duration?
        try state.withLock { state throws(RemoteError) in
            if frame.type == .stderrTail, state.exitLink === link {
                stderr = state.stderrWaiter
                state.stderrWaiter = nil
                return
            }
            guard state.link === link, state.channel == frame.channel, state.end == nil else { return }
            switch frame.type {
            case .attachOK:
                guard !state.isAttached else { throw .brokenProtocol("attached twice") }
                let reply = try Wording.decode(AttachReply.self, from: frame.payload)
                guard reply.kind == kind else {
                    ended = .lost(.brokenProtocol("another kind of session"))
                    return
                }
                guard !knowsInput || state.outbox.reaches(reply.in_next) else {
                    ended = .lost(.refused(code: "OutOfStep", message: ""))
                    return
                }
                try state.outbox.resume(at: reply.in_next)
                state.credit.grant(reply.window)
                if kind == .terminal, reply.screen != 0 {
                    grant(dropUnshown(&state), &state)
                    // Without a number it never becomes known.
                    (state.screenLeft, state.place) = (reply.screen ?? .max, reply.out_end ?? 0)
                }
                state.isAttached = true
                state.wasAttached = true
                state.sentEOF = false
                isReady = true
                // The last confirmation may have been lost with the old connection, and the
                // session holds on to everything until it gets one.
                if kind == .stdio { confirm(state) }
                if state.reports.taken > 0 { confirmReports(state) }
                pump(&state)
                state.roomWaiter.map { settled.append($0) }
                state.roomWaiter = nil
            case .data where kind == .terminal && state.isAttached:
                try state.window.receive(frame.payload.count)
                state.position &+= UInt64(frame.payload.count)
                let drawn = min(state.screenLeft, UInt64(frame.payload.count))
                state.screenLeft -= drawn
                state.place &+= UInt64(frame.payload.count) - drawn
                let asks = frame.flags & 1 != 0
                let question = asks ? TerminalQuestion(attachment: state.attachment, position: state.position) : nil
                deliver(Chunk(bytes: frame.payload, question: question), &state)
            case .dataAt where kind == .stdio && state.isAttached:
                guard let at = frame.payload.littleEndian(UInt64.self) else { throw .brokenProtocol("data without a number") }
                let bytes = frame.payload.dropFirst(8)
                try state.window.receive(bytes.count)
                guard at <= state.position else { throw .brokenProtocol("output is missing") }
                let known = Int(min(state.position - at, UInt64(bytes.count)))
                if known > 0 { grant(known, &state) }
                let fresh = Data(bytes.dropFirst(known))
                let (next, isOverflow) = state.position.addingReportingOverflow(UInt64(fresh.count))
                guard !isOverflow else { throw .brokenProtocol("output number") }
                state.position = next
                deliver(Chunk(bytes: fresh, end: next), &state)
            case .ack:
                guard let next = frame.payload.littleEndian(UInt64.self) else { throw .brokenProtocol("confirmation") }
                try state.outbox.acknowledge(next)
                state.roomWaiter.map { settled.append($0) }
                state.roomWaiter = nil
            case .window:
                guard let bytes = frame.payload.littleEndian(UInt32.self) else { throw .brokenProtocol("window") }
                state.credit.grant(bytes)
                pump(&state)
            case .report where state.isAttached:
                try state.reports.receive(frame.payload, hasMore: frame.flags & 1 != 0)
                if !state.reports.isEmpty, let wake = state.reportWake {
                    settled.append(wake)
                    state.reportWake = nil
                }
            case .stderrTail:
                stderr = state.stderrWaiter
                state.stderrWaiter = nil
            case .exit:
                let message = try Wording.decode(ExitMessage.self, from: frame.payload)
                guard kind == .terminal || message.outEnd == state.position else { throw .brokenProtocol("output is missing at the end") }
                ended = .exited(message.exit)
            case .detached:
                let reason = (try? Wording.decode(DetachedMessage.self, from: frame.payload))?.reason
                ended = reason == "taken" ? .takenOver : .detached
            case .err where state.isEnding:
                break
            case .err:
                let error = FailureMessage.error(from: frame.payload)
                if state.wasAttached, error.isBusySession {
                    // Only stuck. Taken for gone, its program would be started again beside it.
                    link.forget(state.channel)
                    retry = state.busyRetry
                } else {
                    ended = .lost(error)
                }
            default:
                break
            }
            if !state.inbox.isEmpty, let wake = state.wake {
                settled.append(wake)
                state.wake = nil
            }
        }
        settled.forEach { $0.settle() }
        stderr?.settle(.success(frame.payload))
        if isReady { ready.settle() }
        if let ended { finish(ended) }
        if let retry { attachAgain(to: link, after: retry) }
    }

    /// The whole screen comes again, so what was not shown yet has no use any more. Returns how much
    /// that was.
    @discardableResult
    private func dropUnshown(_ state: inout State) -> Int {
        let taken = state.taken?.bytes.count ?? 0
        defer {
            state.inbox.removeAll()
            state.held = taken
        }
        return state.held - taken
    }

    private func attachAgain(to link: Link, after pause: Duration) {
        Task { [weak self] in
            try? await Task.sleep(for: pause)
            // Another connection attaches by itself.
            guard let self, state.withLock({ $0.end == nil && !$0.isEnding && $0.link === link }) else { return }
            attach(to: link, busyRetry: pause)
        }
    }

    private func deliver(_ chunk: Chunk, _ state: inout State) {
        // Nothing to show, and free of charge, so a peer could queue any number of them.
        guard !chunk.bytes.isEmpty else { return }
        state.inbox.append(chunk)
        state.held += chunk.bytes.count
    }

    /// The next output, or nil when there is none left and the session is over, or when the calling
    /// task is cancelled. One caller at a time.
    ///
    /// Asking for more says that the last chunk is dealt with. Only then may the session send as
    /// much again, so a consumer that is slow slows down the program and nothing piles up.
    func next() async -> Chunk? {
        while true {
            let step: (chunk: Chunk?, wait: Promise<Void>?) = state.withLock { state in
                settle(&state)
                if let chunk = state.inbox.popFirst() {
                    state.taken = chunk
                    return (chunk, nil)
                }
                guard state.end == nil else { return (nil, nil) }
                let wake = Promise<Void>()
                state.wake = wake
                return (nil, wake)
            }
            guard let wait = step.wait else { return step.chunk }
            guard (try? await wait.value()) != nil else { return nil }
        }
    }

    /// The next report, or nil under the same conditions as `next`. Handing it over confirms it. One
    /// caller at a time, next to the one that reads the output.
    func nextReport() async -> RemoteReport? {
        while true {
            let step: (blob: Data?, wait: Promise<Void>?) = state.withLock { state in
                if let blob = state.reports.next() {
                    confirmReports(state)
                    return (blob, nil)
                }
                guard state.end == nil else { return (nil, nil) }
                let wake = Promise<Void>()
                state.reportWake = wake
                return (nil, wake)
            }
            if let blob = step.blob {
                if let report = RemoteReport(blob) { return report }
            } else {
                guard let wait = step.wait, (try? await wait.value()) != nil else { return nil }
            }
        }
    }

    private func confirmReports(_ state: State) {
        guard let link = state.isAttached ? state.link : state.exitLink else { return }
        var payload = Data()
        payload.append(littleEndian: state.reports.taken)
        link.send(.reportAck, channel: state.channel, payload)
    }

    private func settle(_ state: inout State) {
        guard let taken = state.taken else { return }
        state.taken = nil
        state.held -= taken.bytes.count
        if kind == .stdio {
            state.consumed = taken.end
            confirm(state)
        }
        grant(taken.bytes.count, &state)
    }

    private func grant(_ bytes: Int, _ state: inout State) {
        guard let grant = state.window.consume(bytes), let link = state.link else { return }
        var payload = Data()
        payload.append(littleEndian: grant)
        link.send(.window, channel: state.channel, payload)
    }

    private func confirm(_ state: State) {
        guard state.isAttached, let link = state.link else { return }
        var payload = Data()
        payload.append(littleEndian: state.consumed)
        link.send(.ack, channel: state.channel, payload)
    }

    // MARK: To the session

    /// Queues input or throws. Works while disconnected too: it goes out with the next connection.
    func send(_ bytes: Data) throws(RemoteError) {
        try state.withLock { state throws(RemoteError) in
            guard state.end == nil else { throw .sessionEnded }
            guard !state.wantsEOF else { throw .sessionEnded }
            guard bytes.count <= state.outbox.room else { throw .inputFull }
            state.outbox.append(bytes)
            pump(&state)
        }
    }

    /// Like `send`, but waits for room.
    func sendWhenPossible(_ bytes: Data) async throws {
        while true {
            let wait: Promise<Void>? = try state.withLock { state throws(RemoteError) in
                guard state.end == nil, !state.wantsEOF else { throw .sessionEnded }
                guard bytes.count <= state.outbox.limit else { throw .tooLarge }
                guard bytes.count > state.outbox.room else {
                    state.outbox.append(bytes)
                    pump(&state)
                    return nil
                }
                let waiter = state.roomWaiter ?? Promise<Void>()
                state.roomWaiter = waiter
                return waiter
            }
            guard let wait else { return }
            try await wait.value()
        }
    }

    /// Waits until the session has confirmed all input so far. False when it ends before that.
    func delivered() async -> Bool {
        let target = state.withLock { $0.outbox.appended }
        while true {
            let (isDelivered, wait): (Bool, Promise<Void>?) = state.withLock { state in
                if state.outbox.confirmed >= target { return (true, nil) }
                guard state.end == nil else { return (false, nil) }
                let waiter = state.roomWaiter ?? Promise<Void>()
                state.roomWaiter = waiter
                return (false, waiter)
            }
            guard let wait else { return isDelivered }
            guard (try? await wait.value()) != nil else { return false }
        }
    }

    func closeInput() {
        state.withLock { state in
            state.wantsEOF = true
            pump(&state)
        }
    }

    func answer(_ question: TerminalQuestion, with bytes: Data) throws(RemoteError) {
        try state.withLock { state throws(RemoteError) in
            guard state.isAttached, question.attachment == state.attachment, question.position > state.lastAnswered else { return }
            guard state.answers.count < Self.openAnswersLimit else { throw .inputFull }
            state.lastAnswered = question.position
            state.answers.append((question, bytes.count <= Self.answerLimit ? bytes : Data()))
            pump(&state)
        }
    }

    func resize(to size: TerminalSize) {
        state.withLock { state in
            state.size = size
            guard state.isAttached, let link = state.link else { return }
            link.send(.resize, channel: state.channel, size.payload)
        }
    }

    func setTheme(_ theme: TerminalTheme?) {
        state.withLock { $0.theme = theme }
    }

    func signal(_ number: UInt8) throws(RemoteError) {
        try state.withLock { state throws(RemoteError) in
            guard state.isAttached, let link = state.link else { throw .notConnected }
            link.send(.signal, channel: state.channel, Data([number]))
        }
    }

    func stderrTail() async throws -> Data {
        let answer: Promise<Data> = try state.withLock { state throws(RemoteError) in
            guard let link = state.isAttached ? state.link : kind == .stdio ? state.exitLink : nil else { throw .notConnected }
            if let waiting = state.stderrWaiter { return waiting }
            let answer = Promise<Data>()
            state.stderrWaiter = answer
            link.send(.stderrTail, channel: state.channel)
            return answer
        }
        return try await within(.seconds(10)) { try await answer.value() }
    }

    /// Sends what the session allows. An answer goes first and never in parts, because position
    /// and answer have to arrive together or not at all.
    private func pump(_ state: inout State) {
        guard state.isAttached, let link = state.link else { return }
        while let answer = state.answers.first {
            guard answer.bytes.count <= state.credit.available else { return }
            var payload = Data()
            payload.append(littleEndian: answer.question.position)
            payload.append(answer.bytes)
            link.send(.data, channel: state.channel, payload, flags: 1)
            state.credit.spend(answer.bytes.count)
            state.answers.dropFirst(1)
        }
        while let piece = state.outbox.next(atMost: min(state.credit.available, Frame.dataChunk)) {
            var payload = Data()
            payload.append(littleEndian: piece.at)
            payload.append(piece.bytes)
            link.send(.dataAt, channel: state.channel, payload)
            state.credit.spend(piece.bytes.count)
        }
        if state.wantsEOF, !state.sentEOF, state.outbox.isAllSent {
            state.sentEOF = true
            link.send(.eof, channel: state.channel)
        }
    }
}
