import AppKit
import ArchipelCore
import ChatUI
import Darwin
import Foundation
import Observation
import RemoteKit
import TerminalKit

/// A session's program, as far as its dev servers go.
protocol DevServerSource: AnyObject {
    /// Runs on another machine.
    var isRemote: Bool { get }
    var hasExited: Bool { get }
    func readRecentText() -> String
}

extension TerminalSession: DevServerSource {
    func readRecentText() -> String { readVisibleText() }
}

extension ChatSession: DevServerSource {
    var hasExited: Bool { if case .ended = phase { true } else { false } }
    func readRecentText() -> String { recentOutput }
}

/// Finds dev servers that sessions announce in their output, for the
/// link pill on their tabs.
///
/// Ghostty has no output callback, so this polls each live terminal's
/// viewport every couple of seconds and only scans text that changed. Of a
/// chat it reads the last command output and replies. Every
/// session is polled, not just visible ones, because tabs in the background
/// show pills too and a banner can scroll away before the tab is selected.
/// A URL only becomes a pill once something accepts connections on its port,
/// which keeps URLs that are merely mentioned (docs, an agent's reply) out. A port whose listener
/// belongs to another tab's processes is that tab's, so a tab that only mentions another tab's
/// server gets no pill; see `DevServerAttribution` for why owning the listener is not required.
///
/// For a session on another machine, the machine says what listens there. It only ever confirms a
/// port that the terminal's text names, and nothing opens here before the user clicks the pill.
@Observable
final class DevServerMonitor {
    /// Confirmed servers per session, oldest first.
    private(set) var links: [Session.ID: [DevServerLink]] = [:]

    @ObservationIgnored private var states: [Session.ID: ScanState] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isScanning = false
    /// Machines that have yet to answer.
    @ObservationIgnored private var asked: Set<ObjectIdentifier> = []
    @ObservationIgnored private var tick = 0
    /// When the app last came back to the front, after which the process scan needs a while to catch up.
    @ObservationIgnored private var resumedAt: ContinuousClock.Instant?

    private struct ScanState {
        /// A restarted session gets a new terminal or chat, and its old servers must not carry over.
        var source: ObjectIdentifier
        var servers = DevServerScan()
    }

    /// Where a session's program runs, when that is not this Mac. This Mac's ports and processes say
    /// nothing about its servers, so its machine is asked.
    struct Remote {
        let machine: RemoteMachine
        /// The machine's id for the session.
        let session: String
    }

    private static let interval: Duration = .seconds(2)

    /// `processIDs` says which processes belong to each terminal, to tell whose listener a port is.
    /// `agentProcesses` has a chat's agent, whose children are looked up when that matters.
    /// `remote` is nil for a session whose program is out of reach, and its servers then stay as they are.
    /// `forwardedPorts` are the ones here that lead to a machine, and so are no server of this Mac.
    func start(
        sources: @escaping () -> [Session.ID: any DevServerSource],
        remote: @escaping (Session.ID) -> Remote? = { _ in nil },
        processIDs: @escaping () -> [Session.ID: [Int32]] = { [:] },
        agentProcesses: @escaping () -> [Session.ID: Int32] = { [:] },
        forwardedPorts: @escaping () -> Set<Int> = { [] }
    ) {
        task?.cancel()
        task = Task { [weak self] in
            var resumed = false
            while !Task.isCancelled {
                // Nobody sees a pill while the app is in the background, so the probes are not
                // worth the wakeups. Servers started or stopped meanwhile are caught on return,
                // with confirmed pills rechecked too instead of waiting for their slower cadence.
                if !(await MainActor.run { NSApplication.shared.isActive }) {
                    for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) { break }
                    resumed = true
                    self?.resumedAt = .now
                } else if !resumed {
                    try? await Task.sleep(for: Self.interval)
                }
                guard !Task.isCancelled, let self else { return }
                await self.scan(
                    sources(), remote: remote, processIDs: processIDs(), agentProcesses: agentProcesses(), forwarded: forwardedPorts(),
                    recheckConfirmed: resumed
                )
                resumed = false
            }
        }
    }

    private func scan(
        _ sources: [Session.ID: any DevServerSource], remote: (Session.ID) -> Remote?, processIDs: [Session.ID: [Int32]],
        agentProcesses: [Session.ID: Int32], forwarded: Set<Int>, recheckConfirmed: Bool
    ) async {
        guard !isScanning else { return }
        isScanning = true
        defer { isScanning = false }
        tick += 1

        for id in Set(states.keys).union(links.keys) {
            if let source = sources[id], !source.hasExited, states[id]?.source == ObjectIdentifier(source) { continue }
            forget(id)
        }

        var texts: [Session.ID: String] = [:]
        for (id, source) in sources where !source.hasExited {
            let text = source.readRecentText()
            if states[id, default: ScanState(source: ObjectIdentifier(source))].servers.isNew(text) { texts[id] = text }
        }
        // Off the main actor, since many busy terminals can take longer than a frame. A machine may
        // answer meanwhile, so the states are looked up again afterwards.
        if !texts.isEmpty {
            for (id, detected) in await DevServerDetector.links(inEach: texts) { states[id]?.servers.read(detected) }
        }

        var probes: [Session.ID: [DevServerLink]] = [:]
        var remotes: [Session.ID: Remote] = [:]
        for (id, source) in sources where !source.hasExited {
            guard let state = states[id] else { continue }
            if source.isRemote {
                guard let place = remote(id) else { continue }
                remotes[id] = place
            }
            // Confirmed servers are checked at half the rate; a pill that lingers
            // a few seconds after its server stops is harmless.
            let confirmed = recheckConfirmed || tick.isMultiple(of: 2) ? state.servers.links : []
            let wanted = confirmed + state.servers.candidates
            if !wanted.isEmpty { probes[id] = wanted }
        }
        guard !probes.isEmpty else { return }

        askMachines(probes, remotes, sources)
        await scanThisMac(probes.filter { remotes[$0.key] == nil }, sources, processIDs, agentProcesses, except: forwarded)
    }

    private func scanThisMac(
        _ probes: [Session.ID: [DevServerLink]], _ sources: [Session.ID: any DevServerSource], _ processIDs: [Session.ID: [Int32]],
        _ agentProcesses: [Session.ID: Int32], except forwarded: Set<Int>
    ) async {
        guard !probes.isEmpty else { return }
        // Not even asked, which would open a connection on the machine every time.
        let listening = await Self.listeningPorts(probes.mapValues { $0.filter { !forwarded.contains($0.port) } })
        // Only open candidates need an owner; confirmed servers were vetted when they appeared.
        let hasOpenCandidate = probes.keys.contains { id in
            let open = listening[id] ?? []
            return states[id]?.servers.candidates.contains { open.contains($0.port) } == true
        }
        let listeners = hasOpenCandidate ? await Self.listenerPorts(of: processIDs, agentProcesses: agentProcesses) : [:]
        let now = ContinuousClock.now
        for (id, probed) in probes {
            update(id, sources[id], probed: probed, open: listening[id] ?? [], now: now) { port, since in
                let settled = DevServerAttribution.isSettled(openSince: since, resumedAt: self.resumedAt, now: now)
                return DevServerAttribution.verdict(for: id, port: port, listeners: listeners, isSettled: settled)
            }
        }
    }

    /// One question per machine, for all of its sessions together. Not waited for: a machine that is
    /// slow to answer must not hold up the pills of others. It is asked again once it has answered.
    private func askMachines(
        _ probes: [Session.ID: [DevServerLink]], _ remotes: [Session.ID: Remote], _ sources: [Session.ID: any DevServerSource]
    ) {
        let sessions = Dictionary(grouping: remotes.filter { probes[$0.key] != nil }) { ObjectIdentifier($0.value.machine) }
        for (machine, sessions) in sessions where asked.insert(machine).inserted {
            Task {
                await scan(sessions.map { ($0.key, $0.value) }, probes, sources)
                asked.remove(machine)
            }
        }
    }

    private func scan(_ sessions: [(id: Session.ID, place: Remote)], _ probes: [Session.ID: [DevServerLink]], _ sources: [Session.ID: any DevServerSource]) async {
        guard let machine = sessions.first?.place.machine else { return }
        let ports = Set(sessions.flatMap { probes[$0.id] ?? [] }.map(\.port))
        let needsOwners = sessions.contains { states[$0.id]?.servers.candidates.isEmpty == false }
        // No answer says nothing about the servers.
        guard let found = try? await machine.listeningPorts(ports, owners: needsOwners) else { return }
        var listeners: [String: Set<Int>] = [:]
        for (port, owners) in found { for owner in owners { listeners[owner, default: []].insert(port) } }
        for (id, place) in sessions {
            update(id, sources[id], probed: probes[id] ?? [], open: Set(found.keys)) { port, _ in
                // The machine looked at its processes just now, so there is no later scan to wait for.
                DevServerAttribution.verdict(for: place.session, port: port, listeners: listeners, isSettled: true)
            }
        }
    }

    private func update(
        _ id: Session.ID, _ source: (any DevServerSource)?, probed: [DevServerLink], open: Set<Int>, now: ContinuousClock.Instant = .now,
        verdict: (Int, ContinuousClock.Instant) -> DevServerAttribution.Verdict
    ) {
        // The session may have closed or restarted while the probes ran.
        guard let source, !source.hasExited, states[id]?.source == ObjectIdentifier(source) else { return }
        states[id]?.servers.update(probed: probed, open: open, now: now, verdict: verdict)
        let current = states[id]?.servers.links ?? []
        if current != (links[id] ?? []) { links[id] = current.isEmpty ? nil : current }
    }

    private func forget(_ id: Session.ID) {
        states[id] = nil
        if links[id] != nil { links[id] = nil }
    }

    // MARK: Probing

    /// Ports that accepted a TCP connection, per session. Off the main actor:
    /// a connect to a port nobody answers can take until the timeout.
    nonisolated private static func listeningPorts(_ probes: [Session.ID: [DevServerLink]]) async -> [Session.ID: Set<Int>] {
        await withTaskGroup(of: (Session.ID, Int, Bool).self) { group in
            for (id, links) in probes {
                for link in links {
                    group.addTask {
                        (id, link.port, link.probeAddresses.contains { canConnect(to: $0, port: link.port) })
                    }
                }
            }
            var result: [Session.ID: Set<Int>] = [:]
            for await (id, port, isOpen) in group where isOpen {
                result[id, default: []].insert(port)
            }
            return result
        }
    }

    /// The ports each session's processes listen on.
    nonisolated private static func listenerPorts(
        of terminals: [Session.ID: [Int32]], agentProcesses: [Session.ID: Int32]
    ) async -> [Session.ID: Set<Int>] {
        await Task.detached(priority: .utility) {
            var sessions = terminals
            if !agentProcesses.isEmpty {
                let table = ProcessSampler.processes()
                let owners = agentProcesses.map { id, pid in
                    ProcessAttribution.Owner(key: id, unixSessionID: nil, members: Set(table.lazy.filter { $0.pid == pid }.map(\.identity)))
                }
                for (id, found) in ProcessAttribution.attribute(owners, among: table) { sessions[id] = found.map(\.pid) }
            }
            var result: [Session.ID: Set<Int>] = [:]
            for (id, pids) in sessions {
                result[id] = pids.reduce(into: Set<Int>()) { $0.formUnion(ProcessSampler.listeningPorts(of: $1)) }
            }
            return result
        }.value
    }

    nonisolated private static func canConnect(to address: String, port: Int) -> Bool {
        let isIPv6 = address.contains(":")
        let fd = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        let result: Int32
        if isIPv6 {
            var addr = sockaddr_in6()
            addr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            guard inet_pton(AF_INET6, address, &addr.sin6_addr) == 1 else { return false }
            result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        } else {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return false }
            result = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pollDescriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pollDescriptor, 1, 300) == 1 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else { return false }
        return error == 0
    }
}

#if DEBUG
extension DevServerMonitor {
    /// Pills to show without scanning any session.
    func showForPreview(_ links: [Session.ID: [DevServerLink]]) {
        self.links = links
    }
}
#endif
