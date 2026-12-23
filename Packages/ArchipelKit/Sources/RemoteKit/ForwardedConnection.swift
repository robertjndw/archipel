import Darwin
import Foundation
import Synchronization

/// One connection to a forwarded port, from the socket here to a socket on the machine.
///
/// Both directions end separately, as TCP's do. Nothing here waits: what can't be passed on stays
/// within the window its sender has, so a page that stops reading only ever holds up itself.
final class ForwardedConnection: LinkChannel {
    static let window = 256 * 1024

    private enum Stage {
        /// Not on a link yet.
        case waiting
        case dialing
        case open
        /// Gone here. The helper has yet to say that it is gone there, too, and what it sent until
        /// then still counts.
        case dropped
        case over
    }

    private struct State: ~Copyable, Sendable {
        var stage = Stage.waiting
        var link: Link?
        var arrivals: ForwardingWindow?
        var channel: UInt32 = 0
        var socket: LoopbackSocket?
        var reader: SocketWatcher
        var writer: SocketWatcher
        var window = ReceiveWindow(size: ForwardedConnection.window)
        var inbox = FIFO<Data>()
        /// How much of the first piece is written.
        var written = 0
        var theirsEnded = false
        /// The browser knows that, too.
        var isShut = false
        var credit = Credit()
        var oursEnded = false
    }

    /// The port over there.
    let port: Int
    private let host: LoopbackHost
    private let queue: DispatchQueue
    private let state: Mutex<State>
    private let onOver: @Sendable (ForwardedConnection) -> Void

    /// `onOver` is called once, when neither side has anything left of it.
    init(_ socket: LoopbackSocket, to port: Int, host: LoopbackHost, on queue: DispatchQueue, onOver: @escaping @Sendable (ForwardedConnection) -> Void) {
        self.port = port
        self.host = host
        self.queue = queue
        self.onOver = onOver
        let owner = Weak()
        state = Mutex(State(
            socket: socket,
            reader: SocketWatcher(socket, .readable, on: queue) { owner.connection?.canRead() },
            writer: SocketWatcher(socket, .writable, on: queue) { owner.connection?.canWrite() }
        ))
        owner.set(self)
    }

    /// The handlers exist before the connection does.
    private final class Weak: Sendable {
        private struct Reference { weak var connection: ForwardedConnection? }
        private let reference = Mutex(Reference())
        var connection: ForwardedConnection? { reference.withLock { $0.connection } }
        func set(_ connection: ForwardedConnection) { reference.withLock { $0.connection = connection } }
    }

    deinit {
        state.withLock { state in
            state.reader.cancel()
            state.writer.cancel()
        }
    }

    /// Connects on the machine. False when the link is closed, and then it can be tried on another.
    func start(on link: Link, counting arrivals: ForwardingWindow) -> Bool {
        change { state in
            guard case .waiting = state.stage else { return true }
            let request = DialRequest(port: port, host: host.rawValue, window: UInt32(Self.window))
            guard let body = try? Wording.encode(request), let channel = try? link.open(self, .dial, body) else { return false }
            (state.link, state.arrivals, state.channel, state.stage) = (link, arrivals, channel, .dialing)
            return true
        }
    }

    /// Ends it at once. The browser sees a connection that broke.
    func drop() {
        change { drop(&$0) }
    }

    private func drop(_ state: inout State) {
        switch state.stage {
        case .waiting: state.stage = .over
        case .dialing, .open:
            state.link?.send(.close, channel: state.channel)
            // Both ends were announced, and after that the helper has nothing to answer.
            state.stage = state.oursEnded && state.theirsEnded ? .over : .dropped
        case .dropped, .over: return
        }
        closeSocket(&state, isFailure: true)
    }

    private func closeSocket(_ state: inout State, isFailure: Bool) {
        if isFailure { state.socket?.breakOff(on: queue) }
        state.reader.cancel()
        state.writer.cancel()
        state.socket = nil
        state.inbox.removeAll()
    }

    /// Every change goes through here, so that the end is noticed whatever brought it.
    private func change<T, Failure: Error>(_ body: (inout State) throws(Failure) -> T) throws(Failure) -> T {
        let (result, ended): (T, Bool) = try state.withLock { state throws(Failure) in
            let wasOver = if case .over = state.stage { true } else { false }
            let result = try body(&state)
            guard !wasOver, case .over = state.stage else { return (result, false) }
            state.link?.forget(state.channel)
            state.link = nil
            return (result, true)
        }
        if ended { onOver(self) }
        return result
    }

    // MARK: From the browser

    private func canRead() {
        change { state in
            guard case .open = state.stage, let socket = state.socket, let link = state.link else { return state.reader.watch(false) }
            // A few pieces, and then the other connections get their turn.
            for _ in 0..<4 where !state.oursEnded && state.credit.available > 0 {
                var bytes = Data(count: min(state.credit.available, Frame.dataChunk))
                let count = bytes.withUnsafeMutableBytes { read(socket.descriptor, $0.baseAddress, $0.count) }
                guard count >= 0 else {
                    if errno == EAGAIN || errno == EINTR { break }
                    return drop(&state)
                }
                if count == 0 {
                    state.oursEnded = true
                    link.send(.eof, channel: state.channel)
                } else {
                    state.credit.spend(count)
                    link.send(.data, channel: state.channel, bytes.prefix(count))
                }
            }
            // Asked again only once something can be done with the answer, or it would be asked without end.
            state.reader.watch(!state.oursEnded && state.credit.available > 0)
            endIfDone(&state)
        }
    }

    // MARK: From the machine

    func received(_ frame: Frame, on link: Link) throws(RemoteError) {
        try change { state throws(RemoteError) in
            guard state.link === link else { return }
            switch (frame.type, state.stage) {
            case (.data, .open), (.data, .dropped):
                try state.window.receive(frame.payload.count)
                try state.arrivals?.arrived(frame.payload.count, on: link)
                guard case .open = state.stage, !frame.payload.isEmpty else { return }
                guard !state.theirsEnded else { throw .brokenProtocol("data after its end") }
                state.inbox.append(frame.payload)
                write(&state)
            case (.data, _):
                throw .brokenProtocol("data before a connection")
            case (.dialOK, .dialing):
                state.credit.grant(try Wording.decode(DialReply.self, from: frame.payload).window)
                state.stage = .open
                state.reader.watch(state.credit.available > 0)
            case (.window, .open):
                guard let bytes = frame.payload.littleEndian(UInt32.self) else { throw .brokenProtocol("window") }
                state.credit.grant(bytes)
                state.reader.watch(!state.oursEnded && state.credit.available > 0)
            case (.eof, .open):
                state.theirsEnded = true
                write(&state)
            case (.eof, .dropped) where state.oursEnded:
                state.stage = .over
            case (.err, _), (.close, _):
                closeSocket(&state, isFailure: true)
                state.stage = .over
            default:
                break
            }
        }
    }

    func closed(_: Link, _: RemoteError) {
        change { state in
            closeSocket(&state, isFailure: true)
            state.stage = .over
        }
    }

    private func canWrite() {
        change { write(&$0) }
    }

    private func write(_ state: inout State) {
        guard case .open = state.stage, let socket = state.socket else { return state.writer.watch(false) }
        var isFull = false
        while !isFull, let piece = state.inbox.first {
            let count = piece.dropFirst(state.written).withUnsafeBytes { Darwin.write(socket.descriptor, $0.baseAddress, $0.count) }
            guard count >= 0 else {
                if errno == EINTR { continue }
                guard errno == EAGAIN else { return drop(&state) }
                isFull = true
                continue
            }
            state.written += count
            guard state.written == piece.count else { continue }
            state.written = 0
            state.inbox.dropFirst(1)
            // After the end nothing more comes that could need the room.
            if let grant = state.window.consume(piece.count), !state.theirsEnded { state.link?.send(.window, channel: state.channel, .count(grant)) }
        }
        state.writer.watch(isFull)
        if !isFull, state.theirsEnded, !state.isShut {
            state.isShut = true
            shutdown(socket.descriptor, SHUT_WR)
        }
        endIfDone(&state)
    }

    private func endIfDone(_ state: inout State) {
        guard state.oursEnded, state.isShut, case .open = state.stage else { return }
        closeSocket(&state, isFailure: false)
        state.stage = .over
    }
}

/// What all connections of a link together may have on their way here. Each has a window of its own,
/// but a page opens dozens, and all that they have in flight is ahead of what a terminal shows next.
///
/// Returned as soon as it arrives. Going by when it could be passed on, a few pages that stopped
/// reading would hold all of it, and with it every other connection.
final class ForwardingWindow: Sendable {
    static let size = 512 * 1024

    private let window = Mutex(ReceiveWindow(size: size))

    init(on link: Link) {
        link.send(.window, channel: 0, .count(UInt32(Self.size)))
    }

    func arrived(_ count: Int, on link: Link) throws(RemoteError) {
        let grant = try window.withLock { window throws(RemoteError) in
            try window.receive(count)
            return window.consume(count)
        }
        if let grant { link.send(.window, channel: 0, .count(grant)) }
    }
}

private extension Data {
    static func count(_ value: UInt32) -> Data {
        var data = Data()
        data.append(littleEndian: value)
        return data
    }
}
