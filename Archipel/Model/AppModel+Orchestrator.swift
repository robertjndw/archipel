import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import Foundation
import GitKit
import RemoteFolderKit
import RemoteKit

/// Orchestrator runs: a tab that takes a goal, plans it with an agent and works through the plan in
/// agent sessions of its own. The run's logic is `RunEngine`; this is what ties one to its tab, to
/// the agents the app can start, and to the attention every session reports through.
extension AppModel {
    /// A run the user asked to close while it was still at work.
    struct RunStopRequest: Identifiable {
        let runID: UUID
        let tab: Tab
        // Worded when the user asked, so the dialog does not change under them as the run goes on.
        let title: String
        let message: String
        var id: UUID { runID }
    }

    var runStore: RunStore {
        RunStore(root: runsDirectory)
    }

    // MARK: Agents

    /// The agents a run's roles can be given to: enabled, installed, and able to run as a chat,
    /// which is what a run drives. `machine` is where the run's worktree is, nil for this Mac.
    func orchestratorAgents(on machine: UUID?) -> [any AgentAdapter] {
        enabledAgents.filter { $0.acp != nil && agentAvailability.has($0.id, on: machine) && !isKeptFromRuns($0.id, on: machine) }
    }

    /// The agents of a run work on its machine, where a Claude that is set to run on this Mac has no login.
    private func isKeptFromRuns(_ agentID: String, on machine: UUID?) -> Bool {
        agentID == AgentKind.claude.adapter.id && machine.flatMap(remoteMachines.machine)?.claudeRunsOn == .thisMac
    }

    func canStartOrchestrator(on machine: UUID?) -> Bool {
        !orchestratorAgents(on: machine).isEmpty
    }

    /// What a new run starts with. Every role gets the default agent when it can chat, otherwise
    /// the first that can.
    func defaultRunSettings(on machine: UUID?) -> RunSettings {
        let agents = orchestratorAgents(on: machine)
        let fallback = agents.first { $0.id == defaultAgent.id } ?? agents.first
        var roles: [RunRole: RoleAssignment] = [:]
        for role in [RunRole.planner, .worker, .reviewer] {
            let chosen = settings.orchestratorRoleAgents[role.rawValue].flatMap { id in agents.first { $0.id == id } }
            roles[role] = RoleAssignment(agent: AgentKind(rawValue: (chosen ?? fallback)?.id ?? defaultAgent.id))
        }
        return RunSettings(
            autonomy: settings.orchestratorAutonomy,
            requiresPlanApproval: settings.orchestratorRequiresPlanApproval,
            roles: roles,
            effort: settings.orchestratorEffort,
            checkpointMode: settings.orchestratorCheckpointMode
        )
    }

    // MARK: Creating and loading

    /// Opens a new run in a tab of `worktreeID`, in the window that shows it, or of the active
    /// window's open worktree. It starts once the user says what it is for.
    func newOrchestratorRun(in worktreeID: Worktree.ID? = nil) {
        guard let worktree = worktreeID.flatMap(workspace.worktree(id:)) ?? activeWindow.openWorktree else { return }
        let run = OrchestratorRun(goal: "", settings: defaultRunSettings(on: worktree.path.machineID), workspaceRoot: worktree.path)
        do {
            try runStore.save(run)
        } catch {
            problem = String(localized: "The run couldn't be created. \(error.localizedDescription)")
            return
        }
        orchestrator.add(makeEntry(for: run, in: worktree), for: run.id)
        open(.orchestrator(runID: run.id), in: worktree.id, window: workspace.window(holding: worktree.id)?.id, preview: false)
        bringForwardWindow(showing: worktree.id)
    }

    /// Loads every run a tab shows that is not loaded yet: at launch, and when a closed run tab is
    /// reopened. A run that was at work comes back held. Nothing starts by itself.
    func loadOrchestratorRuns() {
        guard persistsRuns else { return }
        for worktree in workspace.allWorktrees {
            for id in worktree.orchestratorRunIDs where orchestrator.entry(for: id) == nil && orchestrator.unavailable[id] == nil {
                loadRun(id, in: worktree)
            }
        }
    }

    /// Closes the runs on a machine and opens them again, held for the user, as after a relaunch.
    /// For when their agents can't be reached any more.
    func reopenRuns(on machine: UUID) {
        let engines = orchestrator.entries.values.map(\.engine).filter { $0.run.isActive && $0.run.workspaceRoot?.machineID == machine }
        guard !engines.isEmpty else { return }
        for engine in engines { orchestrator.release(engine.run.id) }
        // First, since it saves before it waits for anything. A save after the file was read again would
        // put the older state back.
        for engine in engines { Task { await engine.terminate() } }
        Task { loadOrchestratorRuns() }
    }

    private func loadRun(_ id: UUID, in worktree: Worktree) {
        do {
            let run = try runStore.load(id)
            let entry = makeEntry(for: run, in: worktree)
            orchestrator.add(entry, for: id)
            entry.engine.relaunched()
            // Before the first look at its attention, to which everything is news.
            let state = attention(of: entry)
            if let activity = RunAttention.activity(reopening: state) {
                entry.attention = state
                restoreEnded(id, as: activity)
            }
        } catch RunStore.LoadError.missing {
            orchestrator.markUnavailable(id, reason: String(localized: "This run's file is gone."))
        } catch RunStore.LoadError.newerFormat {
            orchestrator.markUnavailable(id, reason: String(localized: "This run was made by a newer version of Archipel."))
        } catch RunStore.LoadError.damaged {
            orchestrator.markUnavailable(id, reason: String(localized: "This run's file couldn't be read and was moved aside."))
        } catch {
            orchestrator.markUnavailable(id, reason: error.localizedDescription)
        }
    }

    /// Removes the files of runs no tab shows any more. Only once per launch, and for another machine
    /// when that is first connected: until then a closed run tab can still be reopened, and needs its
    /// file.
    ///
    /// Careful on purpose, since a run file is the only copy of its run. Nothing is removed while
    /// the workspace is empty: that is also what a workspace file that failed to load looks like,
    /// and its runs must still be there when the file is restored. And nothing is removed that
    /// was written in the last week, which leaves time to notice a tab that went missing.
    func removeOrphanedRuns(in place: OrphanedRuns.Place) {
        guard persistsRuns, !workspace.allWorktrees.isEmpty else { return }
        let store = runStore
        // An archived worktree's run tabs come back when it is restored, and need their files then.
        let kept = workspace.allOrchestratorRunIDs.union(workspace.archivedOrchestratorRunIDs)
        let git = git
        Task(priority: .utility) {
            let cutoff = Date().addingTimeInterval(-7 * 24 * 60 * 60)
            let isDone = await Self.removeOrphanedRuns(from: store, keeping: kept, writtenBefore: cutoff, in: place, git: git)
            if !isDone, case .machine(let id) = place { sweptRunMachines.remove(id) }
        }
    }

    @concurrent
    private nonisolated static func removeOrphanedRuns(
        from store: RunStore, keeping kept: Set<UUID>, writtenBefore cutoff: Date, in place: OrphanedRuns.Place, git: GitClient
    ) async -> Bool {
        await OrphanedRuns.remove(from: store, keeping: kept, writtenBefore: cutoff, in: place, git: git)
    }

    /// Ends the agents of `worktree`'s runs and waits for them to be gone, because its folder is
    /// about to be deleted. The runs themselves are only cut off, as by a quit: archived with the
    /// worktree, or put back with it when git refuses, they can be resumed.
    func suspendRuns(in worktree: Worktree) async {
        for id in worktree.orchestratorRunIDs {
            guard let entry = orchestrator.entry(for: id) else { continue }
            await entry.engine.terminate()
            await entry.runtime.endAll()
            // Here, while the folder git is asked through still exists. An unfinished run needs its own.
            if !entry.engine.run.isActive { await removeSnapshots(ofRuns: [id], in: worktree.path) }
        }
    }

    /// Loads the runs of a worktree again that stayed after `suspendRuns`.
    func reviveRuns(in worktreeID: Worktree.ID) {
        guard let worktree = workspace.worktree(id: worktreeID) else { return }
        for id in worktree.orchestratorRunIDs {
            // The run that takes its place starts from nothing to say, so this one's last word must go.
            if let entry = orchestrator.entry(for: id) { report(.idle, of: id, entry: entry) }
            orchestrator.release(id)
        }
        loadOrchestratorRuns()
    }

    /// `folder` is any checkout of the repository; the snapshots of all its worktrees are in one place.
    func removeSnapshots(ofRuns ids: [UUID], in folder: URL) async {
        for id in ids { try? await git.deleteRefs(under: GitClient.checkpointRefPrefix(runID: id), in: folder) }
    }

    /// Whether anything else is at work in the worktree of a run.
    func sharesWorktree(run id: UUID) -> Bool {
        guard let worktree = workspace.worktree(containingRun: id) else { return false }
        return !idsAtWork(in: [worktree]).subtracting([id]).isEmpty
    }

    /// Removes the snapshots of a run that is over and has left the workspace. They hold a copy
    /// of every file the run saw and nothing reads them again: the run's changes are in the
    /// working tree, and a run that was stopped or has finished never reviews another diff.
    ///
    /// A run that could still go on keeps them, for the case that its tab is brought back.
    func removeSnapshots(of run: OrchestratorRun) {
        guard !run.isActive, let root = run.workspaceRoot, root.isRemote || isGitAvailable else { return }
        let git = git
        // On a machine that is offline they stay until the run's file is removed; see `OrphanedRuns`.
        Task { try? await git.deleteRefs(under: GitClient.checkpointRefPrefix(runID: run.id), in: root) }
    }

    private func makeEntry(for run: OrchestratorRun, in worktree: Worktree) -> OrchestratorStore.Entry {
        let runID = run.id
        let worktreeID = worktree.id
        let runtime = ChatRunRuntime(makeChat: { [weak self] agent, folder, resuming in
            try await self?.makeRunChat(agent: agent, folder: folder, resuming: resuming, run: runID, worktree: worktreeID)
        })
        var isReachable: (@MainActor @Sendable () -> Bool)?
        // By id and not by connection: another one takes its place when the machine's address changes.
        if let machine = worktree.path.machineID { isReachable = { [weak self] in self?.remoteMachines.connections[machine]?.system != nil } }
        let engine = RunEngine(
            run: run,
            runtime: runtime,
            workspace: GitRunWorkspace(root: worktree.path, git: git, isReachable: isReachable),
            store: runStore,
            modelPreference: { [weak self] role, agent, settings in
                // Read when a session starts and not when the run was opened, so a model changed in
                // Settings applies from the next task. The engine only asks from the main actor.
                let profile = MainActor.assumeIsolated { self?.settings.orchestratorEffortProfile } ?? .builtIn
                let tier = profile.tier(for: role, assignment: settings.roles[role], agent: agent, effort: settings.effort)
                guard tier.model != nil || tier.thoughtLevel != nil else { return nil }
                return ModelPreference(model: tier.model, thoughtLevel: tier.thoughtLevel)
            }
        )
        let entry = OrchestratorStore.Entry(engine: engine, runtime: runtime)
        let id = run.id
        engine.onChange = { [weak self] before, after in
            // A finished task changed files, and the sidebar's counts should say so now and not at
            // the next poll.
            if before.progress.done != after.progress.done || before.phase != after.phase {
                if let machine = after.workspaceRoot?.machineID { RemoteFiles.changed(on: machine) }
                self?.refreshGitStatus(of: [worktreeID], lookingUpPullRequests: false)
            }
        }
        watchAttention(of: id, entry: entry)
        return entry
    }

    /// `folder` is always the root of the run's worktree, which the run was opened in. The
    /// worktree is looked up again at every launch, so the boundary is the one it has now. Once it
    /// has left the workspace its boundary can no longer be read, and full access is not a safe
    /// guess, so the launch fails.
    private func makeRunChat(agent: AgentKind, folder: URL, resuming: String?, run: UUID, worktree worktreeID: Worktree.ID) async throws -> ChatSession? {
        if folder.isRemote { return try makeRemoteRunChat(agent: agent, folder: folder, resuming: resuming) }
        guard let adapter = agentRegistry.adapter(id: agent.rawValue), let support = adapter.acp,
              let launcher = await chatLauncher(for: adapter, forSession: true)
        else { return nil }
        let exported = await LoginEnvironment.exported.value ?? [:]
        var configuration = chatOpener.configuration(
            for: .run(
                folder: folder.path(percentEncoded: false),
                resuming: resuming,
                // Read for every session start and not here, so switching it applies from the next task.
                mcpServers: { [weak self] in
                    guard let self, await self.settings.orchestratorUsesMCPServers else { return [] }
                    return await self.mcpServers.wireServers()
                }
            ),
            launcher: launcher
        )
        // As for a session's chat: read at every resolve, a retry's and a sign-in's included.
        let resolve = configuration.resolveLaunch
        configuration.resolveLaunch = { [weak self] progress in
            let launch = try await resolve(progress)
            guard let self else { throw CancellationError() }
            return try await self.boundedRunChatLaunch(launch, run: run, worktree: worktreeID, adapter: adapter, support: support, exported: exported)
        }
        return ChatSession(configuration: configuration)
    }

    /// The same on another machine. Its agents end with the app, as they do here. Nothing of this Mac goes
    /// along, so no MCP servers, and a worktree's boundary is made of this Mac's sandbox, so there is
    /// none either.
    private func makeRemoteRunChat(agent: AgentKind, folder: URL, resuming: String?) throws -> ChatSession? {
        guard settings.remoteMachinesEnabled else {
            throw ChatRunRuntime.StartError(message: String(localized: "Remote Machines is turned off in Settings."))
        }
        guard let machine = folder.machineID.flatMap(remoteMachines.machine) else {
            throw ChatRunRuntime.StartError(message: String(localized: "The machine of this project is no longer in Settings."))
        }
        // The setting may have changed since the run got its agents.
        guard resuming != nil || !isKeptFromRuns(agent.rawValue, on: machine.id) else {
            throw ChatRunRuntime.StartError(message: String(localized: "Claude runs on this Mac for \(machine.name), and that doesn't work in a run. Choose another agent, or change where Claude runs in Settings."))
        }
        let connection = remoteMachines.connection(to: machine)
        guard let adapter = agentRegistry.adapter(id: agent.rawValue), let launcher = remoteChatLauncher(for: adapter, on: machine),
              let remote = connection.remote
        else { return nil }
        remoteMachines.connect(machine, asking: false)
        var configuration = chatOpener.configuration(
            for: .run(folder: ChatHistory.agentFolder(folder.path(percentEncoded: false)), resuming: resuming, mcpServers: { [] }), launcher: launcher
        )
        let resolve = configuration.resolveLaunch
        configuration.resolveLaunch = { [weak self] progress in
            guard let self else { throw CancellationError() }
            return try await whenConnected(connection) { try await resolve(progress) }
        }
        RemoteChatAgent.configureErrand(&configuration, on: remote)
        return ChatSession(configuration: configuration)
    }

    /// The name of the machine a run waits for, nil while it can go on.
    func machineAwaited(byRun id: UUID) -> String? {
        guard let engine = orchestrator.engine(for: id), engine.run.isActive, engine.isWaitingForMachine else { return nil }
        return engine.run.workspaceRoot?.machineID.flatMap(remoteMachines.machine)?.name ?? String(localized: "the machine")
    }

    private func boundedRunChatLaunch(
        _ launch: ChatLaunch,
        run: UUID,
        worktree worktreeID: Worktree.ID,
        adapter: any AgentAdapter,
        support: ACPSupport,
        exported: [String: String]
    ) async throws -> ChatLaunch {
        // Off, `boundary(of:in:)` gives full access anyway; checked first only so a run whose
        // worktree has gone still starts, as it did before boundaries existed.
        guard settings.worktreeBoundariesEnabled else { return launch }
        guard let worktree = workspace.worktree(id: worktreeID) else { throw CancellationError() }
        return try await boundedChatLaunch(launch, for: .run(run, agent: adapter.id), in: worktree, adapter: adapter, support: support, exported: exported)
    }

    // MARK: Attention

    /// What the run has to say right now, read from everything that can change it.
    private func attention(of entry: OrchestratorStore.Entry) -> RunAttentionState {
        let engine = entry.engine
        return RunAttention.state(
            of: engine.run,
            pendingPermission: engine.pendingPermissions.first?.ask.title,
            pendingQuestion: engine.pendingQuestions.first.map { $0.message.isEmpty ? String(localized: "The planner has a question.") : $0.message },
            persistenceFailed: engine.persistenceError != nil,
            userTurns: engine.userTurns
        )
    }

    /// Reports the run's attention whenever it changes, for as long as the run is loaded.
    ///
    /// Observation tells once that something read has changed and then forgets, so every change
    /// is followed by reading again. The stream keeps only the latest signal: several changes in
    /// one step need one read.
    private func watchAttention(of id: UUID, entry: OrchestratorStore.Entry) {
        let (changes, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        entry.watcher = Task { [weak self, weak entry] in
            signal.yield()
            for await _ in changes {
                guard let self, let entry, !Task.isCancelled else { return }
                let state = withObservationTracking {
                    // Read here as well, since a run that waits for its machine doesn't keep this Mac awake.
                    _ = entry.engine.isWaitingForMachine
                    return self.attention(of: entry)
                } onChange: {
                    signal.yield()
                }
                if state != entry.attention { self.report(state, of: id, entry: entry) }
                self.stayAwake.agentsWorking = self.hasWorkingSessions
            }
        }
    }

    private func report(_ state: RunAttentionState, of id: UUID, entry: OrchestratorStore.Entry) {
        let events = RunAttention.events(from: entry.attention, to: state)
        entry.attention = state
        for event in events { apply(event, to: id) }
    }

    /// Whatever reports a status under an id: a session, or a run under its own.
    enum AttentionSubject {
        case session(Session)
        case run(id: UUID, title: String)

        var id: UUID {
            switch self {
            case .session(let session): session.id
            case .run(let id, _): id
            }
        }

        var title: String {
            switch self {
            case .session(let session): session.displayTitle
            case .run(_, let title): title
            }
        }
    }

    func attentionSubject(_ id: UUID) -> AttentionSubject? {
        if let session = workspace.session(id: id) { return .session(session) }
        if workspace.tab(showingRun: id) != nil { return .run(id: id, title: runTitle(id)) }
        return nil
    }

    func worktree(of subject: AttentionSubject) -> Worktree? {
        switch subject {
        case .session(let session): workspace.worktree(containing: session.id)
        case .run(let id, _): workspace.worktree(containingRun: id)
        }
    }


    /// The title of a run's tab, wherever tabs are named.
    func runTitle(_ id: UUID) -> String {
        guard let run = orchestrator.engine(for: id)?.run, !run.goal.isEmpty || run.title != nil else {
            return OrchestratorTab.defaultTitle
        }
        return run.displayTitle
    }

    // MARK: Closing

    /// Whether closing the run's tab would cut work short.
    func stopRequest(forClosing tab: Tab, run id: UUID) -> RunStopRequest? {
        guard let engine = orchestrator.engine(for: id), engine.run.isActive, !engine.run.goal.isEmpty,
              engine.run.hold == nil || !engine.run.plan.isEmpty
        else { return nil }
        let running = engine.run.plan.allTasks.filter { $0.status == .running }.count
        let detail = switch running {
        case 0: String(localized: "The run isn't finished.")
        case 1: String(localized: "1 task is running.")
        default: String(localized: "\(running) tasks are running.")
        }
        return RunStopRequest(
            runID: id,
            tab: tab,
            title: String(localized: "Stop the run “\(engine.run.displayTitle)” and close it?"),
            message: String(localized: "\(detail) Changes made so far stay in the worktree.")
        )
    }
}

/// What the menus say and do about a run, in one place so the tab's menu, the Session menu and the
/// palette cannot drift apart.
extension OrchestratorTab {
    static let unavailableHint = String(localized: "A run needs an agent that can chat. Enable one in Settings.")

    /// Shown under the tab's title in its tooltip.
    static func tooltip(for run: OrchestratorRun?, waitingFor machine: String? = nil) -> String {
        guard let run, !run.goal.isEmpty else { return kindName }
        let progress = run.progress
        let counts = progress.total > 0 ? String(localized: "\n\(progress.done) of \(progress.total) tasks") : ""
        let waiting = machine.map { String(localized: "\nWaiting for \($0)") } ?? ""
        return kindName + "\n" + run.goal + counts + waiting
    }

    enum PauseAction {
        case pause, resume

        var title: String {
            switch self {
            case .pause: String(localized: "Pause Run")
            case .resume: String(localized: "Resume Run")
            }
        }

        var symbol: String {
            switch self {
            case .pause: "pause"
            case .resume: "play"
            }
        }
    }

    /// Whether the run can be paused or resumed right now. Nil while it waits on a decision that a
    /// bare Resume would not answer, and before and after it works.
    static func pauseAction(for run: OrchestratorRun) -> PauseAction? {
        guard run.isActive, !run.plan.isEmpty else { return nil }
        switch run.hold {
        case nil:
            switch run.phase {
            case .executing, .reviewing, .replanning, .finalReview: return .pause
            case .planning, .awaitingPlanApproval, .completed, .stopped: return nil
            }
        case .stalled:
            // A quiet agent is still at its turn; the run's bar offers waiting on it.
            return .pause
        case .userPaused, .interrupted, .limit, .checkpointFailed, .agentUnavailable, .branchChanged:
            return .resume
        case .plannerNeedsUser:
            // Answered in the planner's chat. With no chat left to answer in, Resume reopens it.
            return run.agentSessions.contains { $0.role == .planner && $0.endedAt == nil } ? nil : .resume
        case .blocker, .signOff, .reviewCapReached, .checkFailed:
            return nil
        }
    }

    /// Pausing lets the task at hand finish. Stopping it at once is a choice made in the run's tab.
    @MainActor
    static func perform(_ action: PauseAction, on engine: RunEngine) {
        switch action {
        case .pause: engine.pause(now: false)
        case .resume: engine.resume()
        }
    }
}
