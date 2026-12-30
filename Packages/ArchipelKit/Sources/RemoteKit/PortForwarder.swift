import Dispatch
import Foundation
import Synchronization

/// Makes servers on a machine's loopback reachable on this Mac's, as if they ran here.
///
/// Nothing listens here until `open` is called, which has to be because the user wanted to see a
/// page. The machine has no way to cause it. What listens is as open to other programs and web pages
/// on this Mac as a server of the user's own would be.
public final class PortForwarder: Sendable {
    /// The helper refuses more. Others wait in the system's queue until one ends.
    static let limit = 128

    /// A dictionary's values have to be copyable.
    private final class WatcherBox: Sendable {
        private let watcher: Mutex<SocketWatcher>
        init(_ watcher: consuming SocketWatcher) { self.watcher = Mutex(watcher) }
        func watch(_ wanted: Bool) { watcher.withLock { $0.watch(wanted) } }
        deinit { watcher.withLock { $0.cancel() } }
    }

    private final class Entry: Sendable {
        let port: Int
        let watchers: [WatcherBox]
        init(port: Int, watchers: [WatcherBox]) { (self.port, self.watchers) = (port, watchers) }
    }

    private struct State {
        var link: (link: Link, arrivals: ForwardingWindow)?
        var isOutdated = false
        var isComingBack = false
        /// By the port over there.
        var listeners: [Int: (entry: Entry, owners: Set<UUID>)] = [:]
        var connections: [ObjectIdentifier: ForwardedConnection] = [:]
        /// Of these, the ones without a link.
        var waiting: Set<ObjectIdentifier> = []
        /// Changes when everything is closed.
        var round = 0
    }

    private let patience: Duration
    private let state = Mutex(State())
    /// Carries all connections, so nothing on it may block.
    private let queue = DispatchQueue(label: "archipel.port-forwarder", qos: .userInitiated)
    /// Looking for a free port can take a moment, and two callers must not look for the same one.
    private let opening = DispatchQueue(label: "archipel.port-forwarder.open", qos: .userInitiated)

    /// `patience` is how long a new connection waits for a machine that is coming back. Long enough
    /// for a change of network, so that a page reloads as if nothing had happened, and short enough
    /// for a browser that should rather say that the page can't be reached.
    init(patience: Duration = .seconds(10)) {
        self.patience = patience
    }

    deinit { closeAll() }

    // MARK: Opening and closing

    /// Makes `port` of the machine reachable here, and returns the port to use. That is the same one
    /// when nothing on this Mac uses it, because pages have it written into their addresses, and
    /// another one otherwise. Stays open until none of its owners is left, also without a connection.
    ///
    /// Does not look whether anything listens over there.
    public func open(_ port: Int, for owner: UUID) async throws -> Int {
        guard (1...65535).contains(port) else { throw RemoteError.noFreePort }
        let round = try state.withLock { state in
            if state.isOutdated { throw RemoteError.helperOutdated }
            return state.round
        }
        return try await withCheckedThrowingContinuation { continuation in
            opening.async { continuation.resume(with: Result { try self.openNow(port, for: owner, round: round) }) }
        }
    }

    /// The ports of this Mac that lead to the machine at the moment.
    public var localPorts: Set<Int> { state.withLock { Set($0.listeners.values.map(\.entry.port)) } }

    private func openNow(_ port: Int, for owner: UUID, round: Int) throws -> Int {
        let known = state.withLock { state in
            state.listeners[port]?.owners.insert(owner)
            return state.listeners[port]?.entry.port
        }
        if let known { return known }
        let listening = try LoopbackSocket.listen(preferring: port)
        let entry = Entry(port: listening.port, watchers: listening.sockets.map { host, socket in
            WatcherBox(SocketWatcher(socket, .readable, on: queue) { [weak self] in self?.accept(from: socket, to: port, host: host) })
        })
        try state.withLock { state in
            guard state.round == round else { throw RemoteError.notConnected }
            state.listeners[port] = (entry, [owner])
            entry.watchers.forEach { $0.watch(state.connections.count < Self.limit) }
        }
        return entry.port
    }

    /// Closes the ports none of `owners` opened, together with their connections.
    public func retain(only owners: Set<UUID>) {
        close { !$0.isDisjoint(with: owners) }
    }

    public func closeAll() {
        state.withLock { $0.round += 1 }
        close { _ in false }
    }

    private func close(unless isWanted: (Set<UUID>) -> Bool) {
        // Let go of outside of the lock.
        let (listeners, connections) = state.withLock { state in
            let unwanted = state.listeners.filter { !isWanted($0.value.owners) }
            for port in unwanted.keys { state.listeners[port] = nil }
            return (unwanted, state.connections.values.filter { unwanted[$0.port] != nil })
        }
        connections.forEach { $0.drop() }
        withExtendedLifetime(listeners) {}
    }

    // MARK: The machine

    func connected(_ link: Link, _ system: RemoteSystem) {
        let waiting: [ForwardedConnection] = state.withLock { state in
            state.isComingBack = true
            state.isOutdated = !system.forwardsPorts
            guard system.forwardsPorts else { return takeWaiting(&state) }
            state.link = (link, ForwardingWindow(on: link))
            return takeWaiting(&state)
        }
        waiting.forEach(start)
    }

    /// `isComingBack` is false when only the user can bring the connection back.
    func disconnected(isComingBack: Bool) {
        let waiting: [ForwardedConnection] = state.withLock { state in
            state.link = nil
            state.isComingBack = isComingBack
            return isComingBack ? [] : takeWaiting(&state)
        }
        waiting.forEach { $0.drop() }
    }

    private func takeWaiting(_ state: inout State) -> [ForwardedConnection] {
        defer { state.waiting = [] }
        return state.waiting.compactMap { state.connections[$0] }
    }

    // MARK: Connections

    /// On the queue.
    private func accept(from listener: LoopbackSocket, to port: Int, host: LoopbackHost) {
        while state.withLock({ $0.connections.count < Self.limit }) {
            guard let socket = listener.accept() else {
                guard errno == EMFILE || errno == ENFILE else { return }
                // It would be readable again at once, and fail again.
                watchListeners(false)
                queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.watchListeners(true) }
                return
            }
            let connection = ForwardedConnection(socket, to: port, host: host, on: queue) { [weak self] in self?.ended($0) }
            let isWanted = state.withLock { state in
                guard state.listeners[port] != nil else { return false }
                state.connections[ObjectIdentifier(connection)] = connection
                return true
            }
            guard isWanted else { return connection.drop() }
            start(connection)
        }
        watchListeners(false)
    }

    private func start(_ connection: ForwardedConnection) {
        let (link, isOutdated) = state.withLock { ($0.link, $0.isOutdated) }
        if let link, connection.start(on: link.link, counting: link.arrivals) { return }
        let id = ObjectIdentifier(connection)
        let canWait = state.withLock { state in
            // The link can have ended without anyone having told us yet.
            guard !isOutdated, state.isComingBack || state.link != nil, state.connections[id] != nil else { return false }
            state.waiting.insert(id)
            return true
        }
        guard canWait else { return connection.drop() }
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(patience / .nanoseconds(1)))) { [weak self, weak connection] in
            guard let self, let connection, state.withLock({ $0.waiting.remove(id) }) != nil else { return }
            connection.drop()
        }
    }

    private func ended(_ connection: ForwardedConnection) {
        let id = ObjectIdentifier(connection)
        let hasRoom = state.withLock { state in
            state.waiting.remove(id)
            let wasFull = state.connections.count >= Self.limit
            state.connections[id] = nil
            return wasFull
        }
        if hasRoom { watchListeners(true) }
    }

    private func watchListeners(_ wanted: Bool) {
        state.withLock { state in
            let hasRoom = state.connections.count < Self.limit
            for listener in state.listeners.values { listener.entry.watchers.forEach { $0.watch(wanted && hasRoom) } }
        }
    }
}

extension RemoteMachine {
    /// The ones of `ports` that something on the machine listens on, where its loopback reaches it.
    /// With `owners`, also the sessions whose programs that are, by the ids of `createSession`. A
    /// server that no session started has none. Costs the machine a look at all its processes, so
    /// only ask for them while it matters. Never contains a port that was not asked for.
    public func listeningPorts(_ ports: Set<Int>, owners: Bool) async throws -> [Int: Set<String>] {
        try await listeningPorts(ports, owners: owners, limit: .seconds(5))
    }

    func listeningPorts(_ ports: Set<Int>, owners: Bool, limit: Duration) async throws -> [Int: Set<String>] {
        guard case let .connected(system) = phase else { throw RemoteError.notConnected }
        guard system.forwardsPorts else { throw RemoteError.helperOutdated }
        let asked = ports.filter { (1...65535).contains($0) }.sorted().prefix(64)
        guard !asked.isEmpty else { return [:] }
        let request = try Wording.encode(PortsRequest(ports: Array(asked), owners: owners))
        let answer = try await liveLink().ask(.ports, request, expecting: .portsOK, limit: limit)
        return try Wording.decode(PortsReply.self, from: answer).ports.reduce(into: [:]) { result, item in
            if asked.contains(item.port) { result[item.port] = Set(item.owners.prefix(8).filter(RemoteSession.isValidID)) }
        }
    }
}
