import AgentKit
import ArchipelCore
import Foundation
import GitKit
import RemoteFolderKit
import RemoteKit
import TerminalKit

/// A session whose program runs on another machine, as long as this Mac shows or waits for it. The
/// program has a life of its own: it started maybe days ago and goes on when this is gone.
struct RemoteSessionState {
    enum Stage: Equatable {
        /// Nothing of it was shown yet, because there is no connection or it is still being set up.
        case connecting
        case shown
        /// Another Mac, or another copy of Archipel, has it open now.
        case takenOver
    }

    let machine: Machine.ID
    /// A chat has neither relay nor terminal, and its `ChatSession` knows its stage.
    var isChat = false
    var stage = Stage.connecting
    var relay: RemoteTerminalRelay?
    var terminal: RemoteTerminal?
    var launch: Task<Void, Never>?
    var reports: Task<Void, Never>?
    /// Set while a look at what the agent did is planned.
    var look: Task<Void, Never>?
}

extension AppModel {
    // MARK: Machines

    /// Reaches out to the machines that have projects in the sidebar. Without questions: nobody asked
    /// for this, and a password sheet at startup would be about something the user may not need today.
    func connectMachinesInUse() {
        guard settings.remoteMachinesEnabled else { return }
        let used = Set(workspace.islands.flatMap(\.projects).compactMap { RemotePath($0.folderURL)?.machine })
        for machine in remoteMachines.machines where used.contains(machine.id) { remoteMachines.connect(machine, asking: false) }
    }

    /// Catches up with a machine that is there again.
    func machineConnected(_ id: Machine.ID) {
        let worktrees = workspace.allWorktrees.filter { $0.path.machineID == id }
        refreshGitStatus(of: worktrees.map(\.id), lookingUpPullRequests: false)
        refreshWorktreeDiscovery()
        RemoteFiles.changed(on: id)
        machineHasChats(id)
        if sweptRunMachines.insert(id).inserted { removeOrphanedRuns(in: .machine(id)) }
        reopenPorts(of: id)
        guard let remote = remoteMachines.connections[id]?.remote else { return }
        Task {
            // Not only those on screen. The others went on working too, and their rows should say how
            // far they are. One whose program is gone, after a restart of the machine for example, must
            // not start another by itself.
            guard let running = try? await Set(remote.sessions().filter(\.isOurs).map(\.id)) else { return }
            let sessions = workspace.allWorktrees.filter { $0.path.machineID == id }.flatMap(\.sessions)
            for session in sessions where session.remoteID.map(running.contains) == true { ensureRunning(session.id) }
        }
    }

    /// The machine is reached at another address from now on, over a new connection. What was attached
    /// to the old one would wait for it forever.
    func machineMoved(_ id: Machine.ID) {
        reopenRuns(on: id)
        // Agents of runs are still at work there. The next connection ends them.
        sweptMachines.remove(id)
        let sessions = remoteSessions.filter { $0.value.machine == id && $0.value.stage != .takenOver }.keys
        guard settings.remoteMachinesEnabled, !sessions.isEmpty, let machine = remoteMachines.machine(id) else { return }
        // The user is right there, in Settings, and can answer.
        remoteMachines.connect(machine)
        for session in sessions {
            if case .exited? = activities[session]?.status {
                // What is on screen of one that has ended is all there is of it. A chat can be loaded
                // again, and would try to over the old connection.
                guard remoteSessions[session]?.isChat == true else { continue }
                forgetActivity(of: session)
            }
            letGoOfRemoteSession(session)
            // The others follow once it is connected.
            if sessionIDsOnScreen.contains(session) { ensureRunning(session) }
        }
    }

    /// Without ending it. A chat goes on from its journal when it is opened again.
    private func letGoOfRemoteSession(_ id: Session.ID) {
        dropRemote(id)
        endSignIn(of: id)
        chats.removeValue(forKey: id)?.terminateNow()
        eventTasks.removeValue(forKey: id)?.cancel()
        terminals.removeValue(forKey: id)?.close()
    }

    func machineRemoved(_ id: Machine.ID) {
        try? gitRelay.remove(machine: id)
        remoteMachines.setApprovedAddresses(gitRelay.approvals)
    }

    /// Nothing else uses the commits kept here for a project, unless it is in the sidebar twice.
    func forgetRelay(of project: Project) {
        guard project.folderURL.isRemote, !workspace.islands.flatMap(\.projects).contains(where: { $0.folderURL == project.folderURL }) else { return }
        Task {
            try? await gitRelay.remove(repository: project.folderURL)
            remoteMachines.setApprovedAddresses(gitRelay.approvals)
        }
    }

    /// The machine says where its remote is, and this Mac would sign in there. Nil when there is no
    /// window to ask in.
    func askAboutAddress(ofRemote remote: String, _ approval: GitRelayApproval) async -> Bool? {
        let window = activeWindow
        // The sheet that led here, to name the branch for example, may still be closing.
        for _ in 0..<20 where !window.readyForSheet() { try? await Task.sleep(for: .milliseconds(100)) }
        guard window.nsWindow != nil, window.readyForSheet(), window.addressRequest == nil else { return nil }
        let earlier = gitRelay.approvals.last { $0.machine == approval.machine && $0.repository == approval.repository && $0.address != approval.address }
        let machine = remoteMachines.machine(approval.machine)?.name ?? String(localized: "the machine")
        let isApproved = await withCheckedContinuation { continuation in
            window.addressRequest = AddressRequest(
                remote: remote, address: approval.address, earlier: earlier?.address, machineName: machine, answer: AddressRequest.Answer(continuation)
            )
        }
        if isApproved {
            // The relay gets it right after this. Kept from now on.
            remoteMachines.setApprovedAddresses(gitRelay.approvals + [approval])
        }
        return isApproved
    }

    // MARK: Starting

    /// The counterpart of the local launch in `ensureRunning`: shows the program that is still running
    /// for this session, or starts one.
    func launchRemotely(_ id: Session.ID, in worktree: Worktree, launch: Int?) {
        guard let place = RemotePath(worktree.path), let session = workspace.session(id: id) else { return }
        guard settings.remoteMachinesEnabled else {
            return failRemotely(id, String(localized: "Remote Machines is turned off in Settings."))
        }
        guard let machine = remoteMachines.machine(place.machine) else {
            return failRemotely(id, String(localized: "The machine of this project is no longer in Settings."))
        }
        if session.effectiveInterface == .acp { return launchRemoteChat(id, on: machine, in: worktree, launch: launch) }
        guard let terminalApp else {
            return failRemotely(id, String(localized: "The terminal engine failed to start, so this session can't run."))
        }
        let relay: RemoteTerminalRelay
        let terminal: TerminalSession
        do {
            relay = try RemoteTerminalRelay(program: Bundle.main.bundleURL.appending(path: "Contents/Helpers/archipel-relay"))
            terminal = try terminalApp.makeSession(.init(
                workingDirectory: FileManager.default.homeDirectoryForCurrentUser,
                command: relay.command, environment: relay.environment, isRemote: true
            ))
        } catch {
            return failRemotely(id, error.localizedDescription)
        }
        terminals[id] = terminal
        terminal.setOccluded(!sessionIDsOnScreen.contains(id))
        observe(terminal, for: id)
        var state = RemoteSessionState(machine: machine.id, relay: relay)
        state.launch = Task { [weak self] in
            // A switch from a chat resumes its conversation, which its agent may still be at.
            await self?.waitForStoppingChat(of: id)
            guard !Task.isCancelled else { return }
            await self?.show(id, on: machine, at: place, through: relay, launch: launch)
        }
        remoteSessions[id] = state
        remoteMachines.connect(machine, asking: false)
    }

    func failRemotely(_ id: Session.ID, _ message: String) {
        launchFailures[id] = message
        apply(.processExited(code: 1), to: id)
    }

    /// Goes on trying for as long as the session is wanted. A connection that breaks in the middle is
    /// nothing special, so every step can be taken again.
    private func show(_ id: Session.ID, on machine: Machine, at place: RemotePath, through relay: RemoteTerminalRelay, launch: Int?) async {
        let connection = remoteMachines.connection(to: machine)
        while true {
            for await system in Observations({ connection.system }) where system != nil { break }
            guard !Task.isCancelled else { return }
            guard let system = connection.system else { continue }
            guard let remote = connection.remote else { return }
            do {
                let sessionID = try await runningSession(of: id, on: remote, system: system, at: place)
                let terminal = try await remote.attachTerminal(sessionID, size: try await relay.size(), theme: terminalTheme)
                guard !Task.isCancelled, launch == launchGenerations[id], remoteSessions[id] != nil else { return terminal.detach() }
                relay.show(terminal)
                remoteSessions[id]?.terminal = terminal
                remoteSessions[id]?.stage = .shown
                remoteSessions[id]?.reports = Task { [weak self] in await self?.receiveReports(of: terminal, for: id) }
                return
            } catch is CancellationError {
                return
            } catch let error as RemoteError where error == .notConnected || error.isWorthRetrying {
                // What was asked fails a moment before the machine counts as disconnected.
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            } catch {
                // The connection can also have been what failed, under whatever name.
                guard connection.system != nil else { continue }
                guard !Task.isCancelled, launch == launchGenerations[id] else { return }
                letGoOfRemoteSession(id)
                return failRemotely(id, error.localizedDescription)
            }
        }
    }

    /// The helper's session for this one. Starts it unless it is still there, whether its program is
    /// running or has ended: an end nobody has seen yet is worth showing.
    private func runningSession(of id: Session.ID, on remote: RemoteMachine, system: RemoteSystem, at place: RemotePath) async throws -> String {
        guard let session = workspace.session(id: id) else { throw CancellationError() }
        if let known = session.remoteID, !remoteMachines.isEnding(known), try await remote.sessions().contains(where: { $0.id == known && $0.isOurs }) {
            let last = remoteMachines.lastSeen(known)
            apply(.launched, to: id)
            apply(.sessionStarted, to: id)
            if let reason = last?.asks {
                // Partial, so that nobody approves from a notification what they can't see in full.
                apply(.attentionRequested(reason, message: last?.message, isPartial: true), to: id)
            } else if last?.isWorking == true {
                apply(.activity, to: id)
            }
            return known
        }
        let command = try remoteCommand(for: session, system: system, at: place)
        try Task.checkCancellation()
        // Saved before it exists over there. If the answer gets lost, the next try finds it by this.
        let started = UUID().uuidString.lowercased()
        mutate { $0.updateSession(id: id) { $0.remoteID = started } }
        apply(.launched, to: id)
        terminalStartTimes[id] = .now
        try await remote.createSession(RemoteSessionRequest(
            id: started, kind: .terminal, argv: command.machineArguments, folder: place.absolutePath,
            environment: command.environment.mapValues { $0 }, theme: terminalTheme, note: id.uuidString
        ))
        initialPrompts[id] = nil
        let adapter = session.agent.adapter
        let launched = scriptSessions[id] == nil ? adapter.launchedModel(in: command.arguments) : nil
        if launchedModels[id] != launched { launchedModels[id] = launched }
        if scriptSessions[id]?.kind == .setup {
            apply(.activity, to: id)
        } else if !adapter.capabilities.reportsLifecycleThroughHooks || system.hookPath == nil, !hookedSessions.contains(id) {
            apply(.sessionStarted, to: id)
        }
        return started
    }

    private func remoteCommand(for session: Session, system: RemoteSystem, at place: RemotePath) throws -> LaunchCommand {
        // Without its hook program an agent still runs. The path then names nothing, and hooks that
        // can't be started do no harm.
        guard let home = RemotePath(machine: place.machine, absolutePath: system.home),
              let hook = RemotePath(machine: place.machine, absolutePath: system.hookPath ?? "/dev/null")
        else { throw RemoteCommandError.unexpectedAnswer }
        let project = workspace.project(containing: session.id)
        let location = WorktreeEnvironment(
            worktreePath: place.url(isDirectory: true),
            rootPath: project?.folderURL ?? place.url(isDirectory: true),
            branch: workspace.worktree(containing: session.id)?.branch
        )
        func context(_ agentSessionID: String?) -> LaunchContext {
            LaunchContext(archipelSessionID: session.id, agentSessionID: agentSessionID, onMachine: hook, home: home)
        }
        if let script = scriptSessions[session.id] {
            return ScriptLaunch.command(script: script.command, context: context(nil), worktree: location)
        }
        return agentCommand(for: session, adapter: session.agent.adapter, context: context).adding(location)
    }

    var terminalTheme: TerminalTheme? {
        guard let colors = terminalColors else { return nil }
        func bytes(_ color: TerminalColors.RGB) -> [UInt8] {
            [color.red, color.green, color.blue].map { UInt8((min(max($0, 0), 1) * 255).rounded()) }
        }
        return TerminalTheme(foreground: bytes(colors.foreground), background: bytes(colors.background), dark: colors.background.luminance < 0.5)
    }

    // MARK: Status

    private func receiveReports(of terminal: RemoteTerminal, for id: Session.ID) async {
        while let report = await terminal.nextReport() {
            guard !Task.isCancelled else { return }
            if let message = HookMessage(fromMachine: id, source: report.source, payload: report.payload) {
                receive(message)
                if message.decoded.event != nil { lookSoon(afterReportOf: id) }
            }
            // An agent sends a few a second at most. A machine that floods us must not take the main
            // thread with it.
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// No file events come from another machine, but an agent that reports has probably just done
    /// something. Several reports in a row lead to one look.
    func lookSoon(afterReportOf id: Session.ID) {
        guard remoteSessions[id]?.look == nil else { return }
        remoteSessions[id]?.look = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            remoteSessions[id]?.look = nil
            guard let worktree = workspace.worktree(containing: id), let machine = worktree.path.machineID else { return }
            RemoteFiles.changed(on: machine)
            if gitStatusTargets.contains(worktree.id) { refreshGitStatus(of: [worktree.id], lookingUpPullRequests: false) }
        }
    }

    /// Runs with every change of a session's status.
    func noteRemoteStatus(_ activity: SessionActivity, of id: Session.ID) {
        guard let state = remoteSessions[id], state.stage == .shown, let session = workspace.session(id: id)?.remoteID else { return }
        let asks: AttentionReason? = if case .needsAttention(let reason) = activity.status { reason } else { nil }
        let isWorking = activity.status == .working
        remoteMachines.note(asks == nil && !isWorking ? nil : .init(isWorking: isWorking, asks: asks, message: activity.lastMessage), for: session)
    }

    /// The program in the terminal ended, which for a remote session has several meanings. True when
    /// it isn't the end of the session.
    func remoteSurfaceEnded(_ id: Session.ID, exitCode: UInt32) -> Bool {
        guard let state = remoteSessions[id] else { return false }
        switch state.terminal?.end {
        case .takenOver?:
            remoteSessions[id]?.stage = .takenOver
            return true
        case .exited?:
            // Both the script's and the agent's launch end like this without the program.
            if exitCode == 127, let session = workspace.session(id: id), scriptSessions[id] == nil, session.agent != .shell {
                let name = remoteMachines.machine(state.machine)?.name ?? String(localized: "the machine")
                forgetRemoteID(of: id)
                eventTasks.removeValue(forKey: id)?.cancel()
                terminals.removeValue(forKey: id)?.close()
                launchFailures[id] = String(localized: "\(session.agent.adapter.displayName) isn't installed on \(name).")
            }
            return false
        case .lost?:
            let name = remoteMachines.machine(state.machine)?.name ?? String(localized: "the machine")
            forgetRemoteID(of: id)
            eventTasks.removeValue(forKey: id)?.cancel()
            terminals.removeValue(forKey: id)?.close()
            launchFailures[id] = String(localized: "The session is gone from \(name). Restarting the machine ends its sessions.")
            return false
        case .detached?, nil:
            return false
        }
    }

    /// Takes a session back that another Mac has open.
    func reclaimRemoteSession(_ id: Session.ID) {
        guard remoteSessions[id]?.stage == .takenOver else { return }
        letGoOfRemoteSession(id)
        ensureRunning(id)
    }

    // MARK: Ending

    /// Ends the session's program, now or once the machine can be reached again.
    func endRemoteSession(_ id: Session.ID, remoteID: String?, on machine: Machine.ID?) {
        dropRemote(id)
        if let remoteID, let machine { remoteMachines.endSession(remoteID, on: machine) }
    }

    private func forgetRemoteID(of id: Session.ID) {
        guard let session = workspace.session(id: id), let remoteID = session.remoteID,
              let machine = workspace.worktree(containing: id).flatMap(\.path.machineID)
        else { return }
        endRemoteSession(id, remoteID: remoteID, on: machine)
        mutate { $0.updateSession(id: id) { $0.remoteID = nil } }
    }

    /// Ends the program before a restart, so that the next launch starts another.
    func forgetRemoteProgram(of id: Session.ID) { forgetRemoteID(of: id) }

    func dropRemote(_ id: Session.ID) {
        guard let state = remoteSessions.removeValue(forKey: id) else { return }
        state.launch?.cancel()
        state.reports?.cancel()
        state.look?.cancel()
        state.relay?.stop()
    }
}
