import AppKit
import ArchipelCore
import Darwin
import Foundation
import Observation
import TerminalKit

/// CPU and memory per tab, and the processes that outlive the tab that started them.
///
/// Every few seconds this reads the user's process table and attributes each process to the
/// terminal, chat or run it came from (see `ProcessAttribution`). With none open and nothing left
/// running there is nobody to attribute to, and only Archipel's own figures are read. When a tab
/// closes or restarts, whatever of its processes is still alive a few seconds later is listed as
/// left running. Nothing is shown in the status bar unless something stands out; the numbers live
/// in a popover.
@Observable
final class ResourceMonitor {
    struct ProcessRow: Identifiable, Equatable {
        var id: ProcessIdentity
        var label: String
        /// Nil until the process has been read twice.
        var cpu: Double?
        var memory: UInt64
        var role: ProcessRole
        var isHot: Bool

        /// Runs in the terminal's foreground, or is part of a chat's agent.
        var isForeground: Bool { role != .background }
    }

    struct Usage: Equatable {
        /// Visible rows only: Ghostty's `login` and the shell wrapper under it are counted, not listed.
        var processes: [ProcessRow] = []
        var cpu: Double = 0
        var memory: UInt64 = 0
    }

    struct Leftover: Identifiable, Equatable {
        var id: UUID
        /// Where the processes came from, for example "feat/auth · Claude Code".
        var origin: String
        var usage: Usage
    }

    enum Alert: Equatable {
        case leftovers(count: Int)
        case memory(name: String, bytes: UInt64)
        case cpu(label: String, percent: Double)
    }

    /// What the app knows about a tab that runs something, handed over on every scan.
    struct Source {
        enum Program {
            case terminal(TerminalSession)
            /// Nil while the chat has no agent running.
            case chat(agent: Int32?)
            case run(agents: [Int32])
        }

        var program: Program
        /// Changes when the tab is restarted.
        var launch: AnyHashable
        var worktreeID: Worktree.ID
        var worktreeName: String
        var origin: String
    }

    private(set) var sessions: [Session.ID: Usage] = [:]
    private(set) var leftovers: [Leftover] = []
    /// Archipel itself, which includes every Ghostty surface since they render in-process.
    private(set) var app = Usage()
    /// Most pressing first.
    private(set) var alerts: [Alert] = []
    /// Recent memory totals per worktree, oldest first, for the sparklines in the popover.
    private(set) var memoryHistory: [Worktree.ID: [UInt64]] = [:]
    private static let historyLength = 30

    static let memoryWarning: UInt64 = 4 << 30
    static let cpuWarning: Double = 80
    static let cpuWarningDuration: TimeInterval = 120
    /// The processes of a closed tab get SIGHUP and usually exit within a second. Only what is
    /// still around after this is reported.
    private static let leftoverGrace: TimeInterval = 5
    /// A chat's agent is asked to finish first and only stopped when it takes too long, see
    /// `ChildProcess.shutdown`.
    private static let chatLeftoverGrace: TimeInterval = 10
    /// How long a dead terminal may still claim processes by its Unix session id.
    private static let sessionIDLifetime: TimeInterval = 30

    @ObservationIgnored private var tracked: [Session.ID: Tracked] = [:]
    @ObservationIgnored private var closed: [Closed] = []
    /// Leftovers the user chose to keep running. Identified like the kill path does, by pid and
    /// start time, so a reused pid is not covered. Dropped once the process is gone.
    @ObservationIgnored private var ignored: Set<ProcessIdentity> = []
    @ObservationIgnored private var labels: [ProcessIdentity: String] = [:]
    @ObservationIgnored private var cpuMeter = CPUMeter()
    @ObservationIgnored private var load = SustainedLoad()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isScanning = false
    /// Set by an open popover so its numbers keep up while someone is reading them.
    @ObservationIgnored var isWatched = false
    @ObservationIgnored private var sources: (() -> [Session.ID: Source])?
    /// Called after every scan, so others can piggyback on its readings and its timer.
    @ObservationIgnored var onScan: (() -> Void)?

    private struct Tracked {
        var launch: AnyHashable
        var leftoverGrace: TimeInterval
        var worktreeID: Worktree.ID
        var worktreeName: String
        var origin: String
        var unixSessionID: Int32?
        var members: Set<ProcessIdentity> = []
        /// When the terminal's child was first seen gone. The tab stays open, but its session id
        /// can be reused once the last process of the session is gone.
        var exitedAt: Date?
    }

    private struct Closed {
        var id = UUID()
        var origin: String
        var closedAt: Date
        var grace: TimeInterval
        /// Kept for a short while only: once its last process is gone a session id can be reused.
        var unixSessionID: Int32?
        var members: Set<ProcessIdentity>
    }

    func start(sources: @escaping () -> [Session.ID: Source]) {
        self.sources = sources
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.scan(sources())
                // Slower in the background, but not stopped: a server an agent detaches is only
                // known to belong to the tab if it is seen while its parent is still alive.
                let active = NSApplication.shared.isActive
                try? await Task.sleep(for: self.isWatched ? .seconds(2) : active ? .seconds(4) : .seconds(15))
            }
        }
    }

    /// SIGTERM first; whatever ignores it gets SIGKILL a few seconds later.
    func quit(_ identities: [ProcessIdentity]) {
        guard !identities.isEmpty else { return }
        Task.detached {
            for identity in identities { ProcessSampler.signal(identity, SIGTERM) }
            try? await Task.sleep(for: .seconds(3))
            for identity in identities { ProcessSampler.signal(identity, SIGKILL) }
        }
        // So the rows disappear right away instead of at the next regular scan.
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let sources = self.sources else { return }
            await self.scan(sources())
        }
    }

    /// The processes currently attributed to each tab, including the shell and its wrapper.
    var processIDs: [Session.ID: [Int32]] {
        tracked.mapValues { $0.members.map(\.pid) }
    }

    /// Stops warning about these leftovers for as long as they live.
    func ignore(_ identities: [ProcessIdentity]) {
        guard !identities.isEmpty else { return }
        ignored.formUnion(identities)
        Task { [weak self] in
            guard let self, let sources = self.sources else { return }
            await self.scan(sources())
        }
    }

    // MARK: Scanning

    private func scan(_ sources: [Session.ID: Source]) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        let now = Date()

        for (id, entry) in tracked where sources[id]?.launch != entry.launch {
            retire(id, at: now)
        }
        for (id, source) in sources {
            if tracked[id] == nil {
                tracked[id] = Tracked(
                    launch: source.launch,
                    leftoverGrace: source.terminal == nil ? Self.chatLeftoverGrace : Self.leftoverGrace,
                    worktreeID: source.worktreeID,
                    worktreeName: source.worktreeName,
                    origin: source.origin
                )
            }
            tracked[id]?.origin = source.origin
            tracked[id]?.worktreeID = source.worktreeID
            tracked[id]?.worktreeName = source.worktreeName
            guard let terminal = source.terminal else { continue }
            if terminal.hasExited {
                if tracked[id]?.exitedAt == nil { tracked[id]?.exitedAt = now }
                if let exitedAt = tracked[id]?.exitedAt, now.timeIntervalSince(exitedAt) > Self.sessionIDLifetime {
                    tracked[id]?.unixSessionID = nil
                }
            } else {
                tracked[id]?.exitedAt = nil
            }
            if tracked[id]?.unixSessionID == nil, tracked[id]?.exitedAt == nil, let pid = terminal.foregroundProcessID {
                let sid = getsid(pid)
                if sid > 1 { tracked[id]?.unixSessionID = sid }
            }
        }
        closed.removeAll { $0.members.isEmpty && now.timeIntervalSince($0.closedAt) > $0.grace }
        for index in closed.indices where now.timeIntervalSince(closed[index].closedAt) > Self.sessionIDLifetime {
            closed[index].unixSessionID = nil
        }

        let sessionOrder = tracked.keys.sorted { $0.uuidString < $1.uuidString }
        let owners: [ProcessAttribution.Owner<OwnerKey>] =
            sessionOrder.map { .init(key: .session($0), unixSessionID: tracked[$0]!.unixSessionID, agents: Set(sources[$0]?.agents ?? []), members: tracked[$0]!.members) }
            + closed.map { .init(key: .closed($0.id), unixSessionID: $0.unixSessionID, members: $0.members) }
        let knownLabels = Set(labels.keys)
        let sample = await Task.detached(priority: .utility) {
            Self.sample(owners: owners, knownLabels: knownLabels)
        }.value

        for (identity, label) in sample.newLabels { labels[identity] = label }
        let percentages = cpuMeter.update(sample.usage.mapValues(\.cpuNanoseconds), at: sample.wallNanoseconds)
        load.update(percentages, threshold: Self.cpuWarning, at: now)
        let hot = load.processes(hotFor: Self.cpuWarningDuration, at: now)
        labels = labels.filter { sample.usage[$0.key] != nil }

        func usage(of identities: Set<ProcessIdentity>, unixSessionID: Int32?, source: Source?) -> Usage {
            var result = Usage()
            let members = identities.compactMap { sample.entries[$0] }
            let agents = source?.agents ?? []
            let programs = unixSessionID.map { ProcessRole.programs(ofUnixSession: $0, among: members) } ?? members.filter { agents.contains($0.pid) }
            let foreground = Set(source?.terminal.map { [$0.foregroundProcessID].compactMap(\.self) } ?? agents)
            for identity in identities {
                guard let reading = sample.usage[identity], let entry = sample.entries[identity] else { continue }
                let cpu = percentages[identity]
                result.cpu += cpu ?? 0
                result.memory += reading.footprintBytes
                if let sid = unixSessionID, entry.pid == sid || entry.parentPID == sid { continue }
                var role = ProcessRole(of: entry, programs: programs, foregroundGroups: foreground)
                // A run goes on without one of its agents.
                if case .run = source?.program, role == .program { role = .helper }
                result.processes.append(ProcessRow(
                    id: identity,
                    label: labels[identity] ?? "pid \(identity.pid)",
                    cpu: cpu,
                    memory: reading.footprintBytes,
                    role: role,
                    isHot: hot.contains(identity)
                ))
            }
            result.processes.sort { $0.memory != $1.memory ? $0.memory > $1.memory : $0.id.pid < $1.id.pid }
            return result
        }

        var nextSessions: [Session.ID: Usage] = [:]
        for id in sessionOrder {
            let members = sample.attribution[.session(id)] ?? []
            tracked[id]?.members = members
            let source = sources[id]
            // Unlike a terminal, a chat or run whose agent is not running has nothing to list.
            if members.isEmpty, source?.terminal == nil { continue }
            nextSessions[id] = usage(of: members, unixSessionID: tracked[id]?.unixSessionID, source: source)
        }
        var nextLeftovers: [Leftover] = []
        for index in closed.indices {
            let members = sample.attribution[.closed(closed[index].id)] ?? []
            closed[index].members = members
            let shown = members.subtracting(ignored)
            guard now.timeIntervalSince(closed[index].closedAt) >= closed[index].grace, !shown.isEmpty else { continue }
            nextLeftovers.append(Leftover(
                id: closed[index].id,
                origin: closed[index].origin,
                usage: usage(of: shown, unixSessionID: nil, source: nil)
            ))
        }
        closed.removeAll { $0.members.isEmpty }
        ignored.formIntersection(closed.reduce(into: Set<ProcessIdentity>()) { $0.formUnion($1.members) })

        let ownPID = ProcessIdentity(pid: getpid(), startTime: sample.ownStartTime)
        var nextApp = Usage()
        if let own = sample.usage[ownPID] {
            nextApp.memory = own.footprintBytes
            nextApp.cpu = percentages[ownPID] ?? 0
        }

        var worktreeMemory: [Worktree.ID: (name: String, bytes: UInt64)] = [:]
        for (id, usage) in nextSessions {
            guard let entry = tracked[id] else { continue }
            worktreeMemory[entry.worktreeID, default: (entry.worktreeName, 0)].bytes += usage.memory
        }
        memoryHistory = worktreeMemory.reduce(into: [:]) { result, entry in
            result[entry.key] = ((memoryHistory[entry.key] ?? []) + [entry.value.bytes]).suffix(Self.historyLength)
        }

        let nextAlerts = Self.alerts(sessions: nextSessions, leftovers: nextLeftovers, worktreeMemory: worktreeMemory.values)
        if nextSessions != sessions { sessions = nextSessions }
        if nextLeftovers != leftovers { leftovers = nextLeftovers }
        if nextApp != app { app = nextApp }
        if nextAlerts != alerts { alerts = nextAlerts }
        onScan?()
    }

    private func retire(_ id: Session.ID, at now: Date) {
        guard let entry = tracked.removeValue(forKey: id) else { return }
        if !entry.members.isEmpty || entry.unixSessionID != nil {
            closed.append(Closed(origin: entry.origin, closedAt: now, grace: entry.leftoverGrace,
                                 unixSessionID: entry.unixSessionID, members: entry.members))
        }
    }

    private static func alerts(
        sessions: [Session.ID: Usage],
        leftovers: [Leftover],
        worktreeMemory: some Sequence<(name: String, bytes: UInt64)>
    ) -> [Alert] {
        var alerts: [Alert] = []
        let leftoverCount = leftovers.reduce(0) { $0 + $1.usage.processes.count }
        if leftoverCount > 0 { alerts.append(.leftovers(count: leftoverCount)) }

        for worktree in worktreeMemory.sorted(by: { $0.bytes > $1.bytes }) where worktree.bytes >= memoryWarning {
            alerts.append(.memory(name: worktree.name, bytes: worktree.bytes))
        }

        let hot = sessions.values.flatMap { $0.processes.filter(\.isHot) }
            + leftovers.flatMap { $0.usage.processes.filter(\.isHot) }
        for row in hot.sorted(by: { ($0.cpu ?? 0) > ($1.cpu ?? 0) }) {
            alerts.append(.cpu(label: row.label, percent: row.cpu ?? 0))
        }
        return alerts
    }

    // MARK: Sampling, off the main actor

    nonisolated private enum OwnerKey: Hashable, Sendable {
        case session(Session.ID)
        case closed(UUID)
    }

    nonisolated private struct Sample: Sendable {
        var attribution: [OwnerKey: Set<ProcessIdentity>]
        var entries: [ProcessIdentity: ProcessEntry]
        var usage: [ProcessIdentity: ProcessSampler.Usage]
        var newLabels: [ProcessIdentity: String]
        var wallNanoseconds: UInt64
        var ownStartTime: UInt64
    }

    nonisolated private static func sample(owners: [ProcessAttribution.Owner<OwnerKey>], knownLabels: Set<ProcessIdentity>) -> Sample {
        let ownPID = getpid()
        // Reading the table costs a libproc call per process on the machine. Without owners nothing
        // in it could be attributed, so only our own entry is needed.
        let processes = owners.isEmpty ? [ProcessSampler.process(ownPID)].compactMap(\.self) : ProcessSampler.processes()
        let attribution = ProcessAttribution.attribute(owners, among: processes)
        let own = processes.first { $0.pid == ownPID }
        let attributed = attribution.values.reduce(into: Set<ProcessIdentity>()) { $0.formUnion($1) }
        var entries: [ProcessIdentity: ProcessEntry] = [:]
        var usage: [ProcessIdentity: ProcessSampler.Usage] = [:]
        var newLabels: [ProcessIdentity: String] = [:]
        for process in processes where attributed.contains(process.identity) || process.pid == ownPID {
            guard let reading = ProcessSampler.usage(of: process.pid) else { continue }
            entries[process.identity] = process
            usage[process.identity] = reading
            if !knownLabels.contains(process.identity) {
                let (name, arguments) = ProcessSampler.name(of: process.pid)
                newLabels[process.identity] = ProcessLabel.label(name: name, arguments: arguments)
            }
        }
        return Sample(
            attribution: attribution,
            entries: entries,
            usage: usage,
            newLabels: newLabels,
            wallNanoseconds: clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
            ownStartTime: own?.identity.startTime ?? 0
        )
    }
}

private extension ResourceMonitor.Source {
    var terminal: TerminalSession? {
        if case .terminal(let terminal) = program { terminal } else { nil }
    }

    var agents: [Int32] {
        switch program {
        case .terminal: []
        case .chat(let agent): [agent].compactMap(\.self)
        case .run(let agents): agents
        }
    }
}

#if DEBUG
extension ResourceMonitor {
    /// Readings to show without sampling the process table.
    func showForPreview(
        sessions: [Session.ID: Usage] = [:],
        leftovers: [Leftover] = [],
        app: Usage = Usage(),
        alerts: [Alert] = [],
        memoryHistory: [Worktree.ID: [UInt64]] = [:]
    ) {
        self.sessions = sessions
        self.leftovers = leftovers
        self.app = app
        self.alerts = alerts
        self.memoryHistory = memoryHistory
    }
}
#endif
