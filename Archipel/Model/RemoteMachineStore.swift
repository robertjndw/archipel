import AppKit
import ArchipelCore
import Foundation
import GitKit
import Network
import Observation
import RemoteFolderKit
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
    /// The home folders of machines that were connected since the app started, symlinks resolved.
    private(set) var homes: [Machine.ID: URL] = [:]
    /// Nothing connects while this is false, whoever wants it to.
    @ObservationIgnored var isEnabled: () -> Bool = { true }
    /// Whether there are projects on the machine, archived ones included.
    @ObservationIgnored var isInUse: (Machine.ID) -> Bool = { _ in false }
    /// Runs with every new connection, once commands can be run on the machine.
    @ObservationIgnored var onConnected: (Machine.ID) -> Void = { _ in }
    /// Runs when a machine got another address, or is back in the list.
    @ObservationIgnored var onMoved: (Machine.ID) -> Void = { _ in }
    @ObservationIgnored var onRemoved: (Machine.ID) -> Void = { _ in }

    /// Sessions the user closed whose machine has not confirmed it, by machine. Kept on disk, or an
    /// agent closed while offline would work on unseen after the app was quit.
    @ObservationIgnored private var ending: [String: [String]] {
        didSet { defaults.set(ending, forKey: Key.ending) }
    }

    /// Removed machines whose pages may still have cookies and storage here.
    @ObservationIgnored private(set) var machinesWithWebsitesToRemove: Set<Machine.ID> {
        didSet { defaults.set(machinesWithWebsitesToRemove.isEmpty ? nil : machinesWithWebsitesToRemove.map(\.uuidString), forKey: Key.websites) }
    }

    /// Machines that were connected at their present address at some time.
    @ObservationIgnored private var reached: Set<Machine.ID> {
        didSet { if reached != oldValue { defaults.set(reached.map(\.uuidString), forKey: Key.reached) } }
    }

    @ObservationIgnored private var retired: RetiredMachines {
        didSet { defaults.set(try? JSONEncoder().encode(retired), forKey: Key.retired) }
    }

    /// What a session was last known to be doing. It reports each change once, so an agent that
    /// was waiting for the user when the app was quit would look idle after the next launch.
    struct LastSeen: Codable, Equatable {
        var isWorking = false
        var asks: AttentionReason?
        var message: String?
        var background: Background?
    }

    /// What a session has running besides its turn. The ids are a machine's word, so only a few are
    /// kept, and no commands.
    struct Background: Codable, Equatable {
        var tasks: [BackgroundTask]
        var subagents: [String]
        /// The turn is over, and its result waits for these.
        var holdsResult: Bool

        init?(_ activity: SessionActivity) {
            tasks = activity.tasks.filter { $0.id.utf8.count <= 100 }.prefix(20).map { BackgroundTask(id: $0.id, kind: $0.kind) }
            subagents = Array(activity.subagents.ids.filter { $0.utf8.count <= 100 }.sorted().prefix(20))
            holdsResult = activity.completedTurn && activity.isUnfinished
            if tasks.isEmpty, subagents.isEmpty { return nil }
        }
    }

    @ObservationIgnored private var lastSeen: [String: LastSeen] {
        didSet { defaults.set(try? JSONEncoder().encode(lastSeen), forKey: Key.lastSeen) }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private var followers: [Machine.ID: Task<Void, Never>] = [:]

    private enum Key {
        static let machines = "settings.remoteMachines"
        static let retired = "remoteMachines.retired"
        static let reached = "remoteMachines.reached"
        static let ending = "remoteMachines.endingSessions"
        static let lastSeen = "remoteMachines.lastSeen"
        static let websites = "remoteMachines.websitesToRemove"
        static let addresses = "remoteMachines.approvedAddresses"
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
        reached = Set((defaults.stringArray(forKey: Key.reached) ?? []).compactMap(UUID.init))
        retired = defaults.data(forKey: Key.retired).flatMap { try? JSONDecoder().decode(RetiredMachines.self, from: $0) } ?? .init()
        ending = defaults.dictionary(forKey: Key.ending) as? [String: [String]] ?? [:]
        machinesWithWebsitesToRemove = Set((defaults.stringArray(forKey: Key.websites) ?? []).compactMap(UUID.init))
        lastSeen = defaults.data(forKey: Key.lastSeen).flatMap { try? JSONDecoder().decode([String: LastSeen].self, from: $0) } ?? [:]
    }

    // MARK: The list

    /// Takes over the connection the machine was tried out with.
    func add(_ machine: Machine, connection: MachineConnection) {
        machines.append(machine)
        connections[machine.id] = connection
        follow(connection)
        watch()
        // It may have its old id back, and what its pages keep from now on is wanted.
        machinesWithWebsitesToRemove.remove(machine.id)
        guard isInUse(machine.id) else { return }
        retired.returned(machine.id)
        onMoved(machine.id)
    }

    /// The id for a machine that is about to be added: the one it had, if projects are waiting for it.
    func idForNewMachine(at destination: SSHDestination) -> Machine.ID {
        retired.id(at: destination, isInUse: isInUse) ?? UUID()
    }

    func rename(_ id: Machine.ID, to name: String) {
        guard let index = machines.firstIndex(where: { $0.id == id }), machines[index].name != name else { return }
        machines[index].name = name
    }

    /// Counts for conversations that start after this.
    func setClaudeLocation(_ location: Machine.ClaudeLocation, for id: Machine.ID) {
        guard let index = machines.firstIndex(where: { $0.id == id }), machines[index].claudeRunsOn != location else { return }
        machines[index].claudeRunsOn = location
    }

    /// A connection to the old destination ends. The next one goes to the new.
    func setDestination(_ destination: SSHDestination, for id: Machine.ID) {
        guard let index = machines.firstIndex(where: { $0.id == id }), machines[index].destination != destination else { return }
        dropConnection(id)
        reached.remove(id)
        machines[index].destination = destination
        onMoved(id)
    }

    /// Only takes it out of the list. The helper is removed through its connection before this.
    func remove(_ id: Machine.ID) {
        dropConnection(id)
        if let machine = machine(id) { retired.retire(machine, isInUse: isInUse) }
        machines.removeAll { $0.id == id }
        // A machine with projects can be added again under the same id. Its sessions still have to end then,
        // as it may not have been reachable so far.
        ending = ending.filter { key, _ in UUID(uuidString: key).map { machine($0) != nil || isInUse($0) } == true }
        reached.remove(id)
        machinesWithWebsitesToRemove.insert(id)
        onRemoved(id)
    }

    func removedWebsites(of id: Machine.ID) { machinesWithWebsitesToRemove.remove(id) }

    // MARK: Approved addresses

    static func approvedAddresses(in defaults: UserDefaults) -> [GitRelayApproval] {
        defaults.data(forKey: Key.addresses).flatMap { try? JSONDecoder().decode([GitRelayApproval].self, from: $0) } ?? []
    }

    func setApprovedAddresses(_ approvals: [GitRelayApproval]) {
        defaults.set(try? JSONEncoder().encode(approvals), forKey: Key.addresses)
    }

    func machine(at destination: SSHDestination, besides id: Machine.ID? = nil) -> Machine? {
        machines.first { $0.destination == destination && $0.id != id }
    }

    // MARK: Connections

    func phase(of id: Machine.ID) -> RemoteMachine.Phase { connections[id]?.phase ?? .idle }

    /// Of every machine in the list.
    var reaches: [Machine.ID: MachineReach] {
        Dictionary(uniqueKeysWithValues: machines.map { ($0.id, reach(of: $0.id)) })
    }

    func reach(of id: Machine.ID) -> MachineReach { connections[id]?.reach ?? .disconnected(nil) }

    func connection(to machine: Machine) -> MachineConnection {
        if let existing = connections[machine.id] { return existing }
        let connection = MachineConnection(machine, hasConnected: reached.contains(machine.id))
        connections[machine.id] = connection
        follow(connection)
        return connection
    }

    func machine(_ id: Machine.ID) -> Machine? { machines.first { $0.id == id } }

    func connect(_ machine: Machine, asking: Bool = true, from origin: MachineConnection.Origin = .settings) {
        guard isEnabled() else { return }
        connection(to: machine).connect(asking: asking, from: origin)
        watch()
    }

    /// For a sheet that waits for the outcome, also of a machine that isn't in the list yet.
    func connectAndWait(_ connection: MachineConnection) async throws -> RemoteSystem {
        guard isEnabled() else { throw TurnedOff() }
        defer { stopWatchingIfIdle() }
        watch()
        return try await connection.connectAndWait()
    }

    struct TurnedOff: LocalizedError {
        var errorDescription: String? { String(localized: "Remote Machines is turned off in Settings.") }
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
        followers.removeValue(forKey: id)?.cancel()
        homes[id] = nil
        // The runner holds on to the machine.
        RemoteCommandRunners.register(nil, for: id)
        stopWatchingIfIdle()
    }

    /// Lets git and the folder browser reach the machine, anew with each connection, because what is
    /// installed there may have changed in between.
    private func follow(_ connection: MachineConnection) {
        let id = connection.machine.id
        followers[id]?.cancel()
        followers[id] = Task { [weak self] in
            for await system in Observations({ connection.system }) {
                guard !Task.isCancelled else { return }
                guard system != nil, let remote = connection.remote else { continue }
                connection.finishAttempt()
                self?.reached.insert(id)
                RemoteCommandRunners.register(remote.commandRunner, for: id)
                let home = try? await RemoteFolderListing.resolve(on: id)
                guard !Task.isCancelled, let self else { return }
                if let home {
                    if homes[id] != home { homes[id] = home }
                    RemoteHomes.shared.set(home)
                }
                for session in ending[id.uuidString] ?? [] { endSession(session, on: id) }
                onConnected(id)
            }
        }
    }

    // MARK: Sessions

    func lastSeen(_ session: String) -> LastSeen? { lastSeen[session] }

    /// Nil for a session that is over or has nothing to come back to.
    func note(_ state: LastSeen?, for session: String) {
        if lastSeen[session] != state { lastSeen[session] = state }
    }

    func isEnding(_ session: String) -> Bool { ending.values.contains { $0.contains(session) } }

    /// Ends a session on the machine, or as soon as there is a connection again, even if the
    /// machine was removed and added again in between.
    func endSession(_ session: String, on id: Machine.ID) {
        note(nil, for: session)
        guard machine(id) != nil || isInUse(id) else { return }
        let key = id.uuidString
        if !(ending[key] ?? []).contains(session) { ending[key, default: []].append(session) }
        guard let remote = connections[id]?.remote, connections[id]?.system != nil else { return }
        Task {
            do {
                try await remote.endSession(session)
            } catch let error as RemoteError where !error.isBusySession {
                // Without an answer it is tried again on the next connection.
                guard case .refused = error else { return }
            } catch {
                return
            }
            ending[key]?.removeAll { $0 == session }
        }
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
        retired = .init()
        reached = []
        ending = [:]
        machinesWithWebsitesToRemove = []
        lastSeen = [:]
        self.connections = Dictionary(uniqueKeysWithValues: connections.map { ($0.machine.id, $0) })
    }
    #endif
}
