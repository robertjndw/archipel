import AppKit
import Foundation
import Network
import Observation
import RemoteKit

/// The machines set up in Settings and the connections to them. Only names and destinations are
/// stored. Keys and passwords stay with ssh.
@Observable
final class RemoteMachineStore {
    private(set) var machines: [Machine] {
        didSet { defaults.set(try? JSONEncoder().encode(machines), forKey: Key.machines) }
    }
    /// Only of machines someone connected to since the app started.
    private(set) var connections: [Machine.ID: MachineConnection] = [:]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []

    private enum Key {
        static let machines = "settings.remoteMachines"
    }

    /// Decodes to nothing instead of failing, so one damaged entry does not take the others along.
    private struct Entry: Decodable {
        let machine: Machine?
        init(from decoder: any Decoder) { machine = try? Machine(from: decoder) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let entries = defaults.data(forKey: Key.machines).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        var ids: Set<Machine.ID> = []
        machines = entries.compactMap(\.machine).filter { ids.insert($0.id).inserted }
    }

    // MARK: The list

    /// Takes over the connection the machine was tried out with.
    func add(_ machine: Machine, connection: MachineConnection) {
        machines.append(machine)
        connections[machine.id] = connection
        watch()
    }

    func rename(_ id: Machine.ID, to name: String) {
        guard let index = machines.firstIndex(where: { $0.id == id }), machines[index].name != name else { return }
        machines[index].name = name
    }

    /// A connection to the old destination ends. The next one goes to the new.
    func setDestination(_ destination: SSHDestination, for id: Machine.ID) {
        guard let index = machines.firstIndex(where: { $0.id == id }), machines[index].destination != destination else { return }
        dropConnection(id)
        machines[index].destination = destination
    }

    /// Only takes it out of the list. The helper is removed through its connection before this.
    func remove(_ id: Machine.ID) {
        dropConnection(id)
        machines.removeAll { $0.id == id }
    }

    func machine(at destination: SSHDestination, besides id: Machine.ID? = nil) -> Machine? {
        machines.first { $0.destination == destination && $0.id != id }
    }

    // MARK: Connections

    func phase(of id: Machine.ID) -> RemoteMachine.Phase { connections[id]?.phase ?? .idle }

    func connection(to machine: Machine) -> MachineConnection {
        if let existing = connections[machine.id] { return existing }
        let connection = MachineConnection(machine)
        connections[machine.id] = connection
        return connection
    }

    func connect(_ machine: Machine) {
        connection(to: machine).connect()
        watch()
    }

    func disconnect(_ id: Machine.ID) {
        connections[id]?.disconnect()
        stopWatchingIfIdle()
    }

    func disconnectAll() {
        for connection in connections.values { connection.disconnect() }
        stopWatchingIfIdle()
    }

    private func dropConnection(_ id: Machine.ID) {
        // An open connection keeps itself alive, so letting go of it is not enough.
        connections.removeValue(forKey: id)?.disconnect()
        stopWatchingIfIdle()
    }

    // MARK: Network and sleep

    /// Without this a dead connection is only noticed once ssh gives up on it, and one that waits
    /// for its next try sits out the delay although the network is back.
    private func watch() {
        guard watchers.isEmpty else { return }
        watchers = [
            Task { [weak self] in
                // The first path is the one there already was.
                for await path in NWPathMonitor().dropFirst() where path.status == .satisfied {
                    self?.connections.values.forEach { $0.networkChanged() }
                }
            },
            Task { [weak self] in
                for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                    self?.connections.values.forEach { $0.wake() }
                }
            },
            Task { [weak self] in
                for await _ in Self.screenUnlocks() {
                    self?.connections.values.forEach { $0.screenUnlocked() }
                }
            },
        ]
    }

    /// macOS only tells this under a name it doesn't document. Should that ever go away, the network
    /// and waking up remain.
    private static func screenUnlocks() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let observer = UnlockObserver { continuation.yield() }
            // The app is rarely the active one at that moment, and would only hear of it once it is.
            DistributedNotificationCenter.default().addObserver(
                observer, selector: #selector(UnlockObserver.unlocked), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil,
                suspensionBehavior: .deliverImmediately
            )
            continuation.onTermination = { _ in DistributedNotificationCenter.default().removeObserver(observer) }
        }
    }

    private nonisolated final class UnlockObserver: NSObject, Sendable {
        private let action: @Sendable () -> Void
        init(_ action: @escaping @Sendable () -> Void) { self.action = action }
        @objc func unlocked() { action() }
    }

    private func stopWatchingIfIdle() {
        guard connections.values.allSatisfy({ $0.phase == .idle }) else { return }
        watchers.forEach { $0.cancel() }
        watchers = []
    }

    // MARK: Suggestions

    /// The names in the user's ssh config, for the field that asks for a host.
    @concurrent
    nonisolated static func configuredHosts() async -> [String] {
        #if UITESTS
        // Foundation goes by the user database as well, and the tests must not see a real config.
        guard let home = ProcessInfo.processInfo.environment["HOME"].map({ URL(filePath: $0, directoryHint: .isDirectory) }) else { return [] }
        #else
        let home = FileManager.default.homeDirectoryForCurrentUser
        #endif
        return SSHConfigHosts.aliases(in: home.appending(path: ".ssh/config"))
    }

    #if DEBUG
    /// For previews: lists the machines of `connections` in that state.
    init(preview connections: [MachineConnection]) {
        let defaults = UserDefaults(suiteName: "ArchipelPreviewRemoteMachines")!
        defaults.removePersistentDomain(forName: "ArchipelPreviewRemoteMachines")
        self.defaults = defaults
        machines = connections.map(\.machine)
        self.connections = Dictionary(uniqueKeysWithValues: connections.map { ($0.machine.id, $0) })
    }
    #endif
}
