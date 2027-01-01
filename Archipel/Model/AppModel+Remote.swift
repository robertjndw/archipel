import AgentKit
import ArchipelCore
import Foundation
import GitKit
import RemoteClaudeKit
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
    /// What may be running in a shell. Only this Mac's processes can be asked.
    var shell = RemoteShellUse()
    /// Set when Claude runs on this Mac. It ends with its terminal, unlike everything else here.
    var claude: (server: RemoteToolServer, launch: RemoteClaudeLaunch)?
    /// What that Claude has running on the machine. It doesn't list these itself.
    var claudeTasks: [BackgroundTask] = []
}

/// A look at which agents a machine has.
struct MachineProgramLook {
    let date: ContinuousClock.Instant
    /// Nil once it is done.
    var task: Task<MachinePrograms?, Never>?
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

    func projectCount(on machine: Machine.ID) -> Int {
        workspace.islands.flatMap(\.projects).count { $0.folderURL.machineID == machine }
    }

    func isInUse(_ machine: Machine.ID) -> Bool {
        workspace.projectsOfAllIslands.contains { $0.folderURL.machineID == machine }
    }

    /// Those that come back with an archived island.
    func archivedProjectCount(on machine: Machine.ID) -> Int {
        workspace.archivedIslands.flatMap(\.island.projects).count { $0.folderURL.machineID == machine }
    }

    /// What keeps this Mac from the machine. Nil while they are connected.
    func obstacle(on machine: Machine.ID) -> RemoteSessionObstacle? {
        guard settings.remoteMachinesEnabled else { return .turnedOff }
        guard remoteMachines.machine(machine) != nil else { return .removed }
        return RemoteSessionObstacle(remoteMachines.reach(of: machine))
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
        // One that is still out went over the connection before this.
        programLooks[id] = nil
        refreshAgentAvailability(on: id)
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

    /// Keeps up with which machines are heard from, for as long as the app runs.
    func followMachines() {
        Task { [weak self, remoteMachines] in
            for await reaches in Observations({ remoteMachines.reaches }) {
                guard let self else { return }
                var heard = heardMachines
                heard.follow(reaches)
                guard heard != heardMachines else { continue }
                heardMachines = heard
                for id in activities.keys { contactChanged(of: id) }
            }
        }
    }

    /// Whether what is known of the session or run comes from before its machine was lost, removed or turned off.
    func isOutOfTouch(_ id: UUID, doing activity: SessionActivity) -> Bool {
        if let machine = orchestrator.engine(for: id)?.run.workspaceRoot?.machineID {
            // What a run asks is answered on this Mac, so it still waits for the user.
            return !activity.needsUser && !heardMachines.contains(machine)
        }
        // A Claude on this Mac reports here whatever becomes of the machine.
        guard let state = remote(of: id), state.claude == nil else { return false }
        return !heardMachines.contains(state.machine)
    }

    /// Asks the machine which agents it has. Without an answer the last one stays.
    func refreshAgentAvailability(on id: Machine.ID) {
        Task { await askForPrograms(on: id) }
    }

    /// For when agents may have been installed while the user was away. A look starts an interactive login
    /// shell over there, with everything that loads, so it is not for a timer.
    func refreshAgentAvailabilityOnMachines() {
        for (id, connection) in remoteMachines.connections where connection.system != nil {
            if let last = programLooks[id]?.date, last.duration(to: .now) < Self.programLookAge { continue }
            refreshAgentAvailability(on: id)
        }
    }

    private static let programLookAge = Duration.seconds(300)

    /// Whoever asks while the machine is being asked gets that answer.
    @discardableResult
    private func askForPrograms(on id: Machine.ID) async -> MachinePrograms? {
        if let running = programLooks[id]?.task { return await running.value }
        let task = Task { [agentRegistry] in try? await agentRegistry.programs(on: id) }
        programLooks[id] = MachineProgramLook(date: .now, task: task)
        let programs = await task.value
        // Another machine may have taken its place meanwhile.
        guard programLooks[id]?.task == task else { return programs }
        programLooks[id]?.task = nil
        if let programs, agentAvailability.onMachines[id] != programs { agentAvailability.onMachines[id] = programs }
        return programs
    }

    /// The machine is reached at another address from now on, or was added again. Either way over a
    /// new connection. What was attached to the old one would wait for it forever.
    func machineMoved(_ id: Machine.ID) {
        reopenRuns(on: id)
        // Agents of runs are still at work there. The next connection ends them.
        sweptMachines.remove(id)
        // It may be another one altogether.
        agentAvailability.onMachines[id] = nil
        programLooks[id] = nil
        // Some may have failed only because of what was at the old address.
        let failed = workspace.allWorktrees.filter { $0.path.machineID == id }.flatMap(\.sessions).map(\.id)
            .filter { launchFailure(of: $0) != nil && remote(of: $0) == nil }
        for session in failed {
            tearDown(session, restarting: true)
            if sessionIDsOnScreen.contains(session) { ensureRunning(session) }
        }
        // A Claude on this Mac goes on. Its tools use whatever connection there is.
        let remotes = sessions(with: \.remote).filter { $0.part.machine == id }
        let moved = remotes.filter { $0.part.stage != .takenOver && $0.part.claude == nil }.map(\.id)
        guard settings.remoteMachinesEnabled, !remotes.isEmpty, let machine = remoteMachines.machine(id) else { return }
        // The user is right there, in Settings, and can answer.
        remoteMachines.connect(machine)
        for session in moved {
            if case .exited? = activities[session]?.status {
                // What is on screen of one that has ended is all there is of it. A chat can be loaded
                // again, and would try to over the old connection.
                guard remote(of: session)?.isChat == true else { continue }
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
        if let chat = chat(of: id) {
            live(id)?.process.chat = nil
            // The queue is in the journal, and the next chat finds it there.
            unsentPrompts.take(from: chat, of: id, keepingQueue: true)
            chat.terminateNow(isComposerKept: true)
        }
        closeTerminal(of: id)
    }

    private func closeTerminal(of id: Session.ID) {
        live(id)?.process.cancel(.terminalEvents)
        guard let terminal = terminal(of: id) else { return }
        live(id)?.process.terminal = nil
        terminal.close()
    }

    func machineRemoved(_ id: Machine.ID) {
        for (session, state) in sessions(with: \.remote) where state.machine == id {
            if !state.isChat, state.claude != nil || state.stage == .connecting {
                // Without its machine a Claude on this Mac has nothing to work on.
                letGoOfRemoteSession(session)
                waitForMachine(session, on: id)
            } else if let activity = activities[session], activity.status == .starting || activity.isUnfinished || activity.needsUser {
                // What was last seen of it stays saved, for when the machine is added again.
                setIdle(session)
            }
        }
        programLooks[id] = nil
        Task {
            try? await gitRelay.remove(machine: id)
            remoteMachines.setApprovedAddresses(gitRelay.approvals)
        }
        removeWebsitesOfRemovedMachines()
        reopenRuns(on: id)
    }

    /// Nothing else uses the commits kept here for a project, unless another island has it as well.
    func forgetRelay(of project: Project) {
        guard project.folderURL.isRemote, !workspace.projectsOfAllIslands.contains(where: { $0.folderURL == project.folderURL }) else { return }
        Task {
            try? await gitRelay.remove(repository: project.folderURL)
            remoteMachines.setApprovedAddresses(gitRelay.approvals)
        }
    }

    /// The machine says where its remote is, and this Mac would sign in there. Nil when there is no
    /// window to ask in.
    func askAboutAddress(_ approval: GitRelayApproval) async -> Bool? {
        // The push may have been started in another window than the one the user is in by now.
        let repository = RemotePath(machine: approval.machine, absolutePath: approval.repository)?.url(isDirectory: true)
        let window = repository.flatMap { workspace.window(showingRepositoryAt: $0) }.flatMap { self.window(id: $0.id) } ?? activeWindow
        // The sheet that led here, to name the branch for example, may still be closing.
        for _ in 0..<20 where !window.readyForSheet() { try? await Task.sleep(for: .milliseconds(100)) }
        guard window.nsWindow != nil, window.readyForSheet(), window.addressRequest == nil else { return nil }
        return await askAboutAddress(approval) { window.addressRequest = $0 }
    }

    /// For a sheet that asks by itself, over its own content. `show` presents the request.
    func askAboutAddress(_ approval: GitRelayApproval, show: (AddressRequest) -> Void) async -> Bool {
        let machine = remoteMachines.machine(approval.machine)?.name ?? String(localized: "the machine")
        let isApproved = await withCheckedContinuation { continuation in
            show(AddressRequest(
                approval: approval, earlier: gitRelay.earlierAddress(than: approval), machineName: machine, answer: AddressRequest.Answer(continuation)
            ))
        }
        if isApproved {
            gitRelay.approve(approval)
            remoteMachines.setApprovedAddresses(gitRelay.approvals)
        }
        return isApproved
    }

    func forgetAddress(_ approval: GitRelayApproval) {
        gitRelay.revoke(approval)
        remoteMachines.setApprovedAddresses(gitRelay.approvals)
    }

    /// The names of the sessions whose Claude runs on this Mac and works on the machine.
    func claudesHere(on machine: Machine.ID) -> [String] {
        sessions(with: \.remote).filter { $0.part.machine == machine && $0.part.claude != nil }
            .compactMap { workspace.session(id: $0.id)?.displayTitle }.sorted()
    }

    // MARK: Starting

    /// The counterpart of the local launch in `ensureRunning`: shows the program that is still running
    /// for this session, or starts one.
    func launchRemotely(_ id: Session.ID, in worktree: Worktree, launch: Int?) {
        guard let place = RemotePath(worktree.path), let session = workspace.session(id: id) else { return }
        guard settings.remoteMachinesEnabled, let machine = remoteMachines.machine(place.machine) else {
            return waitForMachine(id, on: place.machine)
        }
        if session.effectiveInterface == .acp { return launchRemoteChat(id, on: machine, in: worktree, launch: launch) }
        guard let terminalApp else {
            return failRemotely(id, String(localized: "The terminal engine failed to start, so this session can't run."))
        }
        if runsClaudeHere(session, on: machine) { return launchClaudeHere(id, on: machine, at: place, launch: launch) }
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
        refuseFiles(for: terminal, on: machine)
        ensureLive(id).process.terminal = terminal
        terminal.setOccluded(!sessionIDsOnScreen.contains(id))
        observe(terminal, for: id)
        var state = RemoteSessionState(machine: machine.id, relay: relay)
        state.launch = Task { [weak self] in
            // A switch from a chat resumes its conversation, which its agent may still be at.
            await self?.waitForStoppingChat(of: id)
            guard !Task.isCancelled else { return }
            await self?.show(id, on: machine, at: place, through: relay, launch: launch)
        }
        ensureLive(id).process.remote = state
        remoteMachines.connect(machine, asking: false)
    }

    /// While the feature is off or the machine isn't in the list. Nothing has failed: the pane says what is
    /// in the way, see `obstacle(on:)`, and the session starts once it is gone.
    private func waitForMachine(_ id: Session.ID, on machine: Machine.ID) {
        forgetActivity(of: id)
        ensureLive(id).process.remote = RemoteSessionState(machine: machine)
    }

    func isWaitingForMachine(_ id: Session.ID) -> Bool {
        guard let state = remote(of: id) else { return false }
        return state.stage == .connecting && state.launch == nil && !state.isChat
    }

    /// Starts what was asked for while the feature was off.
    func startWaitingSessions() {
        for (id, _) in sessions(with: \.remote) where isWaitingForMachine(id) {
            live(id)?.process.remote = nil
            ensureRunning(id)
        }
    }

    func failRemotely(_ id: Session.ID, _ message: String) {
        ensureLive(id).process.launchFailure = message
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
                guard !Task.isCancelled, launch == live(id)?.launchGeneration, self.remote(of: id) != nil else { return terminal.detach() }
                relay.show(terminal)
                live(id)?.process.remote?.terminal = terminal
                live(id)?.process.remote?.stage = .shown
                live(id)?.process.remote?.reports = Task { [weak self] in await self?.receiveReports(of: terminal, for: id) }
                return
            } catch is CancellationError {
                return
            } catch let error as RemoteError where error == .notConnected || error.isWorthRetrying {
                // What was asked fails a moment before the machine counts as disconnected.
                guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            } catch {
                // The connection can also have been what failed, under whatever name.
                guard connection.system != nil else { continue }
                guard !Task.isCancelled, launch == live(id)?.launchGeneration else { return }
                letGoOfRemoteSession(id)
                return failRemotely(id, error.localizedDescription)
            }
        }
    }

    /// The helper's session for this one. Starts it unless it is still there, whether its program is
    /// running or has ended: an end nobody has seen yet is worth showing.
    private func runningSession(of id: Session.ID, on remote: RemoteMachine, system: RemoteSystem, at place: RemotePath) async throws -> String {
        guard let session = workspace.session(id: id) else { throw CancellationError() }
        if let known = session.remoteID, !remoteMachines.isEnding(known), try await remote.session(known)?.isOurs == true {
            let last = remoteMachines.lastSeen(known)
            // Nobody here knows what was typed into a shell before.
            live(id)?.process.remote?.shell.isResumed = true
            apply(.launched, to: id)
            apply(.sessionStarted, to: id)
            if let reason = last?.asks {
                // Partial, so that nobody approves from a notification what they can't see in full. And
                // what was saved does not say whether the message names a call.
                apply(.attentionRequested(reason, message: last?.message, isPartial: true, namesCall: false), to: id)
            } else if last?.isWorking == true {
                apply(.activity, to: id)
            }
            if let background = last?.background {
                if background.holdsResult, last?.asks == nil {
                    apply(.turnFinished(message: last?.message, subagents: background.subagents, tasks: background.tasks), to: id)
                } else {
                    apply(.backgroundTasksChanged(background.tasks), to: id)
                }
            }
            return known
        }
        // Only right after connecting is there no answer yet.
        var claudeVersion: String?
        if session.agent == .claude {
            let known = agentAvailability.onMachines[place.machine]
            claudeVersion = if let known { known.claudeVersion } else { await askForPrograms(on: place.machine)?.claudeVersion }
        }
        let command = try remoteCommand(for: session, system: system, at: place, agentVersion: claudeVersion)
        try Task.checkCancellation()
        // Saved before it exists over there. If the answer gets lost, the next try finds it by this.
        let started = UUID().uuidString.lowercased()
        mutate {
            $0.updateSession(id: id) {
                $0.remoteID = started
                if session.agent.adapter.capabilities.canWorkFromThisMac { $0.runsOnThisMac = false }
            }
        }
        // Without the usual delay: if the app ended in between, the next run would start a second agent
        // beside this one.
        saveNow()
        apply(.launched, to: id)
        ensureLive(id).process.startedAt = .now
        try await remote.createSession(RemoteSessionRequest(
            id: started, kind: .terminal, argv: command.machineArguments, folder: place.absolutePath,
            environment: command.environment.mapValues { $0 }, theme: terminalTheme, note: id.uuidString
        ))
        noteLaunch(of: session, with: script(of: id) == nil ? command.arguments : nil)
        let adapter = session.agent.adapter
        if script(of: id)?.kind == .setup {
            apply(.activity, to: id)
        } else if !adapter.capabilities.reportsLifecycleThroughHooks || system.hookPath == nil, !hookedSessions.contains(id) {
            apply(.sessionStarted, to: id)
        }
        return started
    }

    private func refuseFiles(for terminal: TerminalSession, on machine: Machine) {
        terminal.onFilesForRemote = { [weak self] _ in
            let name = self?.remoteMachines.machine(machine.id)?.name ?? machine.name
            self?.problem = String(localized: "Files on this Mac can't be used in a session on \(name). Copy them to \(name) first.")
        }
    }

    private func remoteCommand(for session: Session, system: RemoteSystem, at place: RemotePath, agentVersion: String?) throws -> LaunchCommand {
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
            LaunchContext(archipelSessionID: session.id, agentSessionID: agentSessionID, onMachine: hook, home: home, agentVersion: agentVersion)
        }
        if let script = script(of: session.id) {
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

    // MARK: Claude on this Mac

    static var remoteClaudeFolder: URL { supportDirectory.appending(path: "remote-claude", directoryHint: .isDirectory) }

    /// Before anything runs, so every folder there is of a Claude that ended without this app: after
    /// a crash. They hold the key to its tools. Unless another Archipel is running with this support
    /// folder, which then has the socket, and whose sessions these may be.
    func removeStaleClaudeSessions() {
        guard ownsHookSocket else { return }
        try? FileManager.default.removeItem(at: Self.remoteClaudeFolder.appending(path: "sessions", directoryHint: .isDirectory))
    }

    /// For quitting. Every Claude on this Mac ends with its terminal.
    func endClaudesHere() {
        for (id, state) in sessions(with: \.remote) where state.claude != nil { dropRemote(id) }
    }

    /// What the user has in the presets for Claude that has no effect when it runs on this Mac.
    var claudeOptionsIgnoredHere: [String] {
        let presets = settings.launchPresets.filter { $0.agentID == AgentKind.claude.adapter.id }
        return RemoteClaudeLaunch.ignoredOptions(in: presets.map { ArgumentSplitter.split($0.arguments) })
    }

    /// Where a new session of `agent` looks for its program: one that works on a machine may run on
    /// this Mac, which is nil.
    func home(of agent: any AgentAdapter, workingOn machine: Machine.ID?) -> Machine.ID? {
        guard agent.capabilities.canWorkFromThisMac, let machine, remoteMachines.machine(machine)?.claudeRunsOn == .thisMac else { return machine }
        return nil
    }

    /// Whether a new session of `agent` on the machine would run Claude on this Mac.
    func keepsClaudeHere(_ agent: any AgentAdapter, on machine: Machine.ID?) -> Bool {
        machine != nil && home(of: agent, workingOn: machine) == nil
    }

    private func runsClaudeHere(_ session: Session, on machine: Machine) -> Bool {
        guard script(of: session.id) == nil, session.remoteID == nil else { return false }
        return keepsClaudeHere(session, on: machine)
    }

    /// Whether the session's conversation belongs to a Claude on this Mac. Only a terminal can show
    /// that one. A chat's agent would run on the machine and need a login there.
    func keepsClaudeHere(_ session: Session, on machine: Machine) -> Bool {
        guard session.agent.adapter.capabilities.canWorkFromThisMac else { return false }
        if session.agentSessionID != nil, let known = session.runsOnThisMac { return known }
        return machine.claudeRunsOn == .thisMac
    }

    /// Starts the user's own Claude, with tools that act on the machine and no way to anything else
    /// here. If any part of that can't be set up it does not start.
    private func launchClaudeHere(_ id: Session.ID, on machine: Machine, at place: RemotePath, launch: Int?) {
        ensureLive(id).process.remote = RemoteSessionState(machine: machine.id, launch: Task { [weak self] in
            await self?.showClaude(id, on: machine, at: place, launch: launch)
        })
        remoteMachines.connect(machine, asking: false)
    }

    private func showClaude(_ id: Session.ID, on machine: Machine, at place: RemotePath, launch: Int?) async {
        let connection = remoteMachines.connection(to: machine)
        // Its tools need the machine. Later the connection may come and go: a tool then fails, and
        // Claude says so.
        var ready: RemoteSystem?
        for await system in Observations({ connection.system }) {
            guard let system else { continue }
            ready = system
            break
        }
        guard let ready, !Task.isCancelled, let terminalApp, let session = workspace.session(id: id) else { return }
        apply(.launched, to: id)
        let project = RemoteClaudeProject(machineName: machine.name, system: ready.summary, folder: place)
        let server = RemoteToolServer(
            project: project, commands: MachineCommands(machine: machine.id) { [remoteMachines] in remoteMachines.connections[machine.id]?.remote },
            supportFolder: Self.remoteClaudeFolder
        )
        // Has it looked up by the time of the first command.
        _ = await RemoteCommandRunners.searchPATH(on: machine.id, waiting: false)
        do {
            let path = await loginPATH.value
            let exported = await LoginEnvironment.exported.value ?? [:]
            let adapter = session.agent.adapter
            let located = Self.locateExecutable(adapter, override: settings.executablePath(for: adapter.id), inPATH: path)
            guard let executable = located.path else {
                throw RemoteClaudeError.claudeMissing(located.unusableChosenPath ?? adapter.executableName)
            }
            let claude = try await VerifiedClaude.verify(URL(filePath: executable))
            let endpoint = try await server.start()
            guard !Task.isCancelled, launch == live(id)?.launchGeneration, remote(of: id) != nil else { return server.stop() }

            let saved = session.agentSessionID.flatMap { adapter.acceptsSessionID($0) ? $0 : nil }
            let started = try RemoteClaudeLaunch(RemoteClaudeRequest(
                claude: claude, project: project, endpoint: endpoint,
                conversation: saved.map { .resumed(id: $0) } ?? .new(id: adapter.makePresetSessionID()),
                userArguments: session.arguments.map(ArgumentSplitter.split) ?? settings.extraArguments(for: adapter.id),
                prompt: saved == nil ? live(id)?.initialPrompt : nil,
                hook: ownsHookSocket ? .init(program: hookExecutableURL, socket: hookServer.socketURL, archipelSessionID: id) : nil,
                supportFolder: Self.remoteClaudeFolder,
                environment: LoginEnvironment.resolvedEnvironment(exported: exported).merging(["TERM": "xterm-ghostty", "TERM_PROGRAM": "ghostty"]) { $1 }
            ))
            live(id)?.process.remote?.claude = (server, started)
            live(id)?.process.remote?.reports = Task { [weak self] in
                for await commands in server.backgroundCommands {
                    guard !Task.isCancelled else { return }
                    self?.noteClaudeCommands(commands, of: id)
                }
            }
            // Remote for the terminal as well: what Claude shows can come from the machine.
            let terminal = try terminalApp.makeSession(.init(
                workingDirectory: started.workingFolder,
                command: LaunchCommand(executable: started.executable, arguments: started.arguments, environment: [:]).shellCommandLine,
                isRemote: true
            ))
            refuseFiles(for: terminal, on: machine)
            show(terminal, for: session, launchedWith: started.acceptedArguments)
            mutate { $0.updateSession(id: id) { $0.runsOnThisMac = true } }
            live(id)?.process.remote?.stage = .shown
            if !ownsHookSocket { apply(.sessionStarted, to: id) }
        } catch {
            server.stop()
            guard !Task.isCancelled, launch == live(id)?.launchGeneration else { return }
            dropRemote(id)
            failRemotely(id, error.localizedDescription)
        }
    }

    /// Standing, so that they hold no result back: Claude isn't told when one ends, so no turn follows
    /// that would have another.
    private func noteClaudeCommands(_ commands: [String], of id: Session.ID) {
        let tasks = commands.map { BackgroundTask(id: $0, kind: .standing) }
        live(id)?.process.remote?.claudeTasks = tasks
        // Claude has no tool that would start a task of its own.
        apply(.backgroundTasksChanged(tasks), to: id)
        lookSoon(afterReportOf: id)
    }

    // MARK: Status

    private func receiveReports(of terminal: RemoteTerminal, for id: Session.ID) async {
        while let report = await terminal.nextReport() {
            guard !Task.isCancelled else { return }
            var cost = Duration.zero
            if let message = await HookMessage.read(fromMachine: id, source: report.source, payload: report.payload) {
                guard !Task.isCancelled else { return }
                cost = ContinuousClock().measure { receive(message) }
                if message.decoded.event != nil { lookSoon(afterReportOf: id) }
            }
            // An agent sends a few a second at most. A machine that floods us must not take the main
            // thread with it, whatever its reports cost.
            try? await Task.sleep(for: max(.milliseconds(5), cost * 4))
        }
    }

    /// No file events come from another machine, but an agent that reports has probably just done
    /// something. Several reports in a row lead to one look.
    func lookSoon(afterReportOf id: Session.ID) {
        guard live(id)?.process.jobs[.remoteLook] == nil else { return }
        ensureLive(id).process.jobs[.remoteLook] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            live(id)?.process.jobs[.remoteLook] = nil
            guard let worktree = workspace.worktree(containing: id), let machine = worktree.path.machineID else { return }
            RemoteFiles.changed(on: machine)
            if gitStatusTargets.contains(worktree.id) { refreshGitStatus(of: [worktree.id], lookingUpPullRequests: false) }
        }
    }

    /// Whether what a session or a run does carries on while this Mac is asleep or off.
    func goesOnWithoutThisMac(_ id: UUID) -> Bool {
        if let engine = orchestrator.engine(for: id) { return engine.isWaitingForMachine }
        return workspace.worktree(containing: id)?.path.isRemote == true && workspace.session(id: id)?.runsOnThisMac != true
    }

    /// What the program of a session that isn't shown was last seen doing, or what may run in a shell on
    /// another machine. Nobody knows whether it still is, so ending it should ask.
    func unseenWork(of session: Session) -> String? {
        if mayRunCommand(session) { return String(localized: "a command may still be running") }
        guard remote(of: session.id)?.stage != .shown, let last = session.remoteID.flatMap(remoteMachines.lastSeen) else { return nil }
        if last.asks != nil { return String(localized: "it may be waiting for you") }
        if last.isWorking { return String(localized: "it may still be working") }
        return last.background == nil ? nil : String(localized: "it may still be running background tasks")
    }

    /// Whether something the user started may run in a shell on another machine, as far as that can be told
    /// from here.
    func mayRunCommand(_ session: Session) -> Bool {
        guard isPlainShell(session), script(of: session.id) == nil, session.remoteID != nil else { return false }
        if case .exited? = activities[session.id]?.status { return false }
        guard let state = remote(of: session.id), state.stage == .shown else { return true }
        // False as well with `confirm-close-surface = false`, as for a shell on this Mac.
        return state.shell.mayRunCommand && terminal(of: session.id)?.needsCloseConfirmation == true
    }

    /// Another Mac hears what the session does from here on, and how that ends. Kept, it would hold this
    /// worktree's other results back, and count as still going on when the session returns. If it is,
    /// the next report says so, while nothing would ever correct the opposite.
    private func forgetActivityElsewhere(_ id: Session.ID) {
        if let known = workspace.session(id: id)?.remoteID { remoteMachines.note(nil, for: known) }
        guard let activity = activities[id], activity.isUnfinished || activity.needsUser else { return }
        // Not through `commit`: nothing has finished that anyone should hear of.
        setIdle(id)
    }

    /// Whether what a session on a machine reports would get here now.
    func isHeard(_ id: Session.ID) -> Bool {
        if let chat = chat(of: id) { return !chat.isWaitingForMachine }
        guard let state = remote(of: id), state.stage == .shown else { return false }
        return remoteMachines.connections[state.machine]?.system != nil
    }

    /// Runs with every change of a session's status.
    func noteRemoteStatus(_ activity: SessionActivity, of id: Session.ID) {
        guard let state = remote(of: id), state.stage == .shown, let session = workspace.session(id: id)?.remoteID else { return }
        let asks: AttentionReason? = if case .needsAttention(let reason) = activity.status { reason } else { nil }
        let isWorking = activity.status == .working
        let background = RemoteMachineStore.Background(activity)
        let isIdle = asks == nil && !isWorking && background == nil
        remoteMachines.note(isIdle ? nil : .init(isWorking: isWorking, asks: asks, message: activity.lastMessage, background: background), for: session)
    }

    /// The program in the terminal ended, which for a remote session has several meanings. True when
    /// it isn't the end of the session.
    func remoteSurfaceEnded(_ id: Session.ID, exitCode: UInt32) -> Bool {
        guard let state = remote(of: id) else { return false }
        switch state.terminal?.end {
        case .takenOver?:
            live(id)?.process.remote?.stage = .takenOver
            forgetActivityElsewhere(id)
            return true
        case .exited?:
            // Both the script's and the agent's launch end like this without the program.
            if exitCode == 127, let session = workspace.session(id: id), script(of: id) == nil, session.agent != .shell {
                let name = remoteMachines.machine(state.machine)?.name ?? String(localized: "the machine")
                refreshAgentAvailability(on: state.machine)
                forgetRemoteID(of: id)
                closeTerminal(of: id)
                ensureLive(id).process.launchFailure = String(localized: "\(session.agent.adapter.displayName) isn't installed on \(name).")
            }
            return false
        case .lost?:
            let name = remoteMachines.machine(state.machine)?.name ?? String(localized: "the machine")
            forgetRemoteID(of: id)
            closeTerminal(of: id)
            ensureLive(id).process.launchFailure = String(localized: "The session is gone from \(name). Restarting the machine ends its sessions.")
            return false
        case .detached?, nil:
            // Claude on this Mac is over with its terminal, and so is what it needed.
            if state.claude != nil { dropRemote(id) }
            return false
        }
    }

    /// Takes a session back that another Mac has open.
    func reclaimRemoteSession(_ id: Session.ID) {
        guard remote(of: id)?.stage == .takenOver else { return }
        letGoOfRemoteSession(id)
        ensureRunning(id)
    }

    /// Looks for the program of a session that couldn't be shown, and starts one only if it is gone.
    /// False when there is nothing to look for, or the user wants to start over.
    func showAgain(_ id: Session.ID, fresh: Bool) -> Bool {
        let hasProgram = workspace.session(id: id)?.remoteID != nil
        let isNotShown = launchFailure(of: id) != nil || isWaitingForMachine(id)
        guard RemoteRetry(hasProgram: hasProgram, failed: isNotShown, fresh: fresh) == .showAgain else { return false }
        tearDown(id, restarting: true)
        ensureRunning(id)
        return true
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
    func forgetRemoteProgram(of id: Session.ID) {
        forgetRemoteID(of: id)
        dropRemote(id)
    }

    func dropRemote(_ id: Session.ID) {
        guard let state = remote(of: id) else { return }
        live(id)?.process.remote = nil
        live(id)?.process.cancel(.remoteLook)
        end(state)
    }

    func end(_ state: RemoteSessionState) {
        state.launch?.cancel()
        state.reports?.cancel()
        state.relay?.stop()
        if let claude = state.claude {
            claude.server.stop()
            claude.launch.removeSessionFolder()
        }
    }
}

/// The machine as the tools of a Claude on this Mac see it.
nonisolated private struct MachineCommands: RemoteCommands {
    let machine: Machine.ID
    /// Asked for every command: another address in Settings replaces the connection.
    let current: @MainActor @Sendable () -> RemoteMachine?

    func searchPATH() async -> String? { await RemoteCommandRunners.searchPATH(on: machine, waiting: true) }

    @concurrent
    func run(
        _ argv: [String], stdin: Data, onOutput: @escaping @Sendable @concurrent (RemoteCommandStream, Data) async -> Void
    ) async throws -> Int32 {
        guard let remote = await current() else { throw RemoteError.notConnected }
        return try await remote.run(argv, stdin: stdin) { stream, data in
            await onOutput(stream == .stdout ? .stdout : .stderr, data)
        }.status
    }
}
