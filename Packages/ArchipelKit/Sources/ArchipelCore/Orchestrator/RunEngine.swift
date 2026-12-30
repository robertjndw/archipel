import Foundation
import Observation
import RemoteFolderKit

/// A permission request waiting for the user, with what the UI needs to place it.
public struct PendingPermission: Identifiable, Equatable, Sendable {
    public var ask: PermissionAsk
    public var role: RunRole
    public var taskID: String?

    /// Unique across the run: an ask's own id is only unique within its session.
    public var id: String { "\(ask.sessionID.uuidString)/\(ask.id)" }

    public init(ask: PermissionAsk, role: RunRole, taskID: String?) {
        self.ask = ask
        self.role = role
        self.taskID = taskID
    }
}

/// A question an agent asked through its chat, waiting for the user's answer there.
public struct PendingQuestion: Identifiable, Equatable, Sendable {
    public var sessionID: UUID
    public var role: RunRole
    public var message: String

    public var id: UUID { sessionID }

    public init(sessionID: UUID, role: RunRole, message: String) {
        self.sessionID = sessionID
        self.role = role
        self.message = message
    }
}

/// Drives one run: feeds events to the reducer, saves the run, and carries out what the reducer asks
/// for against the agent runtime and the workspace.
///
/// All decisions live in the reducer. The engine only translates: turn results into parsed replies,
/// prompt requests into text, runtime events into run events, and time into stall and time-limit
/// events. It is main-actor isolated and applies each event synchronously, so two events never
/// interleave and nothing awaits between reading the run and changing it.
///
/// The planner's first turn is the user's goal. The engine sends the planner role prompt, which
/// carries the goal, as an engine turn displayed as the goal itself, so the chat reads as the user
/// asking and the planner answering. Later planner turns are the user's own, typed into the chat.
@MainActor @Observable
public final class RunEngine {
    public private(set) var run: OrchestratorRun
    /// Requests the policy would not answer, oldest first. They are per session and transient, so
    /// they never change `run.hold`; the app shows the run as needing attention while any wait.
    public private(set) var pendingPermissions: [PendingPermission] = []
    /// The question each session waits on, oldest first. Like the requests above they are
    /// answered in the session's chat and never change `run.hold`.
    public private(set) var pendingQuestions: [PendingQuestion] = []
    /// Sessions at work on something the user typed into their chat. Transient like the two above:
    /// the run only hears of such a turn once it has ended.
    public private(set) var userTurns: Set<UUID> = []
    /// The run file came from a newer build. Nothing is started, changed or saved.
    public let isReadOnly: Bool
    /// The last save failed. No new work starts until `retryPersistence()` succeeds.
    public private(set) var persistenceError: String?
    /// The run's machine is out of reach. Nothing is given up or timed out until it is back: a turn
    /// goes on over there, and what is started or recorded now waits. Not part of `run`, which is what
    /// the run has come to and not how things stand at the moment.
    public private(set) var isWaitingForMachine = false
    /// Called with the run before and after every change.
    @ObservationIgnored public var onChange: (@MainActor (OrchestratorRun, OrchestratorRun) -> Void)?

    @ObservationIgnored private let runtime: any RunRuntime
    @ObservationIgnored private let workspace: any RunWorkspace
    @ObservationIgnored private let store: RunStore
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let modelPreference: @Sendable (RunRole, AgentKind, RunSettings) -> ModelPreference?
    @ObservationIgnored private let date: @Sendable () -> Date

    /// Time since the engine was made, on `clock`, for measuring how much of a task's budget is used.
    @ObservationIgnored private let elapsed: @Sendable () -> Duration

    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var machineListener: Task<Void, Never>?
    /// Sessions whose start is still in flight; ending one waits for the start to come back.
    @ObservationIgnored private var starting: Set<UUID> = []
    /// Starts that timed out; the session is ended as soon as the late start returns.
    @ObservationIgnored private var abandonedStarts: Set<UUID> = []
    @ObservationIgnored private var turns: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var stallTimers: [UUID: Countdown] = [:]
    @ObservationIgnored private var hardTimers: [UUID: Countdown] = [:]
    /// Every timer there is, to stop them while the machine is out of reach.
    @ObservationIgnored private var countdowns: [Countdown] = []
    /// What is left of each worker session's time budget, and when its timer was last armed.
    /// The budget does not run while the session waits on the user for a permission.
    @ObservationIgnored private var hardBudgets: [UUID: (remaining: Duration, armedAt: Duration?)] = [:]
    /// Sessions whose budget goes on running once the machine is back.
    @ObservationIgnored private var hardTimersOwed: Set<UUID> = []
    @ObservationIgnored private var stalled: Set<UUID> = []
    /// Identifies the checkpoint request whose answer is still wanted; anything else is dropped.
    @ObservationIgnored private var checkpointToken: UUID?
    @ObservationIgnored private var checkpointTimer: Countdown?
    @ObservationIgnored private var checkpointTask: Task<Void, Never>?
    @ObservationIgnored private var branchCheck: Task<Void, Never>?
    /// Permission requests the machine is being asked about, as `PendingPermission.id`.
    @ObservationIgnored private var asksInQuestion: Set<String> = []
    /// After `terminate()`, results still arriving from the old runtime must not touch the run file,
    /// which the next launch owns.
    @ObservationIgnored private var terminated = false

    public static let defaultModelPreference: @Sendable (RunRole, AgentKind, RunSettings) -> ModelPreference? = { role, _, settings in
        guard let assignment = settings.roles[role], assignment.model != nil || assignment.thoughtLevel != nil else { return nil }
        return ModelPreference(model: assignment.model, thoughtLevel: assignment.thoughtLevel)
    }

    /// Stands still while the Mac sleeps. Agents here stand still with it, and what those on a machine
    /// did in the meantime is only heard after waking up, when every limit would have passed already.
    public static let defaultClock: any Clock<Duration> = SuspendingClock()

    public init(
        run: OrchestratorRun,
        runtime: any RunRuntime,
        workspace: any RunWorkspace,
        store: RunStore,
        clock: any Clock<Duration> = RunEngine.defaultClock,
        modelPreference: @escaping @Sendable (RunRole, AgentKind, RunSettings) -> ModelPreference? = RunEngine.defaultModelPreference,
        isReadOnly: Bool = false,
        date: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.run = run
        self.runtime = runtime
        self.workspace = workspace
        self.store = store
        self.clock = clock
        self.modelPreference = modelPreference
        self.isReadOnly = isReadOnly || run.formatVersion > OrchestratorRun.currentFormatVersion
        self.date = date
        elapsed = Self.stopwatch(clock)
        guard !self.isReadOnly else { return }
        let events = runtime.events
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
        guard let states = workspace.reachability() else { return }
        machineListener = Task { [weak self] in
            for await isReachable in states {
                guard let self else { return }
                self.machineChanged(isReachable: isReachable)
            }
        }
    }

    deinit {
        listener?.cancel()
        machineListener?.cancel()
    }

    // MARK: Intents

    /// Sets the goal and starts planning. Also starts a run created with its goal already set.
    public func submitGoal(_ goal: String) {
        if goal != run.goal { send(.goalEdited(goal)) }
        send(.start)
    }

    public func approvePlan() { send(.approvePlan) }
    public func editDraft(_ plan: Plan) { send(.editDraft(plan)) }
    public func revertDraft() { send(.revertDraft) }
    public func keepDraftEdits() { send(.keepDraftEdits) }
    public func pause(now: Bool) {
        branchCheck?.cancel()
        send(.pause(now: now))
    }
    public func resume() { goOn(.resume) }
    public func stop() {
        branchCheck?.cancel()
        send(.stop)
    }
    public func signOff() { goOn(.signOff) }
    public func retry(taskID: String) { goOn(.retry(taskID: taskID)) }
    public func accept(taskID: String) { goOn(.accept(taskID: taskID)) }
    public func addFixTask(for taskID: String) { goOn(.addFixTask(taskID: taskID)) }
    public func requestChanges(_ message: String) {
        // Before the branch is looked at, so what the user wrote is kept if the run then holds. The
        // planner changes no files, and the revised plan waits until the branch is settled.
        send(.requestChanges(message))
        goOn(nil)
    }
    public func fixFindings() { goOn(.fixFindings) }
    public func startOver() { goOn(.startOver) }
    public func fixCheckpoint() { goOn(.fixCheckpoint) }
    public func useSnapshots() { goOn(.useSnapshots) }
    public func continueOnBranch() { send(.continueOnBranch) }
    public func branchRenamed(from old: String, to new: String) { send(.branchRenamed(from: old, to: new)) }
    public func updateSettings(_ settings: RunSettings) { send(.settingsChanged(settings)) }
    public func rename(_ title: String?) { send(.renamed(title)) }
    public func editGoal(_ goal: String) { send(.goalEdited(goal)) }

    /// Sends what the user lets the run go on with, unless the worktree has been switched to another
    /// branch meanwhile. The run then holds and says so before an agent works on the wrong one.
    private func goOn(_ event: RunEvent?) {
        branchCheck?.cancel()
        let sendEvent = { [weak self] in
            if let self, let event { self.send(event) }
        }
        // A machine that is away can't be asked, and the next checkpoint looks again.
        guard run.branch != nil, run.isActive, !isWaitingForMachine else { return sendEvent() }
        switch run.hold {
        // A question is answered without touching the worktree, and a quiet agent is at work already.
        case .plannerNeedsUser, .stalled: return sendEvent()
        default: break
        }
        let workspace = workspace
        branchCheck = Task { [weak self] in
            let (expected, current) = await Self.branches(in: workspace) { self?.run.branch }
            guard let self, !Task.isCancelled else { return }
            if let expected, let current, current != expected {
                self.send(.branchChanged(current))
            } else {
                sendEvent()
            }
        }
    }

    /// The run's branch and the one checked out. When the run's is renamed while git is asked, the
    /// answer can be from before or after that, so git is asked again.
    private static func branches(
        in workspace: any RunWorkspace, ofRun expected: () -> String?
    ) async -> (expected: String?, current: String?) {
        while true {
            let before = expected()
            let current = await checkedOutBranch(in: workspace)
            if expected() == before || Task.isCancelled { return (before, current) }
        }
    }

    /// Empty when the worktree is on no branch, nil when that can't be told.
    private nonisolated static func checkedOutBranch(in workspace: any RunWorkspace) async -> String? {
        do {
            return try await workspace.branch() ?? ""
        } catch {
            return nil
        }
    }

    /// Call once after loading a run at app launch, before anything else.
    public func relaunched() { send(.relaunched) }

    /// `permissionID` is a `PendingPermission.id`.
    public func answer(_ permissionID: String, optionID: String) {
        guard let index = pendingPermissions.firstIndex(where: { $0.id == permissionID }) else { return }
        let pending = pendingPermissions.remove(at: index)
        userStoppedWaiting(on: pending.ask.sessionID)
        let runtime = runtime
        Task { await runtime.respond(to: pending.ask.id, in: pending.ask.sessionID, optionID: optionID) }
    }

    /// The app is quitting: ends the sessions and saves. The run's state is left for `relaunched()`
    /// to settle at the next launch, so it says nothing it would have to take back.
    public func terminate() async {
        guard !terminated else { return }
        terminated = true
        listener?.cancel()
        listener = nil
        machineListener?.cancel()
        machineListener = nil
        cancelAllWork()
        guard !isReadOnly else { return }
        // Saved before the sessions are ended, which takes a while. A run tab that is closed and
        // reopened in that time is loaded by another engine, and a save after it would put this
        // one's older state back over the file.
        save(run)
        // A session still starting is ended when its start returns, unless that takes until its
        // machine is back.
        for session in run.agentSessions where session.endedAt == nil && canEnd(session.id) {
            await runtime.endSession(session.id)
        }
    }

    /// Saves again after a failure. Work in flight when the save failed may not match the file, so
    /// on success the run is settled as after a relaunch and holds for the user.
    public func retryPersistence() {
        guard persistenceError != nil else { return }
        guard save(run) else { return }
        persistenceError = nil
        let runtime = runtime
        for session in run.agentSessions where session.endedAt == nil && !starting.contains(session.id) {
            let id = session.id
            Task { await runtime.endSession(id) }
        }
        cancelAllWork()
        send(.relaunched)
    }

    /// Drops every timer, turn and checkpoint the engine is waiting on. Their late results find the
    /// run moved on and are ignored or discarded.
    private func cancelAllWork() {
        for task in turns.values { task.cancel() }
        for timer in Array(stallTimers.values) + Array(hardTimers.values) { timer.cancel() }
        turns = [:]
        stallTimers = [:]
        hardTimers = [:]
        hardBudgets = [:]
        hardTimersOwed = []
        stalled = []
        asksInQuestion = []
        pendingPermissions = []
        pendingQuestions = []
        userTurns = []
        branchCheck?.cancel()
        dropCheckpointRequest()
    }

    // MARK: Applying events

    func send(_ event: RunEvent) {
        guard !isReadOnly, !terminated else { return }
        let before = run
        var next = run
        let commands = next.reduce(event, now: date())
        if next != before {
            run = next
            onChange?(before, next)
        }
        // The reducer ends sessions without a command too (a relaunch, say); whatever the engine
        // keeps for them goes either way, so no old timer can act on the run later.
        let openBefore = Set(before.agentSessions.filter { $0.endedAt == nil }.map(\.id))
        for session in next.agentSessions where session.endedAt != nil && openBefore.contains(session.id) {
            forget(session.id)
        }
        if next.pendingCheckpoint?.isRequested != true { dropCheckpointRequest() }
        // A prompt held back while paused is not time the task spends working; sending it arms
        // the timer again.
        for session in next.agentSessions where session.endedAt == nil && session.heldPrompt != nil {
            pauseHardTimer(session.id)
        }
        // A stall timer fires once. When the run is free to go on (Keep Waiting, say), a session it
        // reported that is still at its turn gets a fresh interval, so going quiet again is noticed.
        if before.hold != nil, next.hold == nil {
            for id in stalled {
                stalled.remove(id)
                rearmStallTimer(id)
            }
        }
        var mayStartWork = persistenceError == nil
        if commands.first == .persist, !save(next) {
            mayStartWork = false
        }
        execute(commands.filter { $0 != .persist }, mayStartWork: mayStartWork)
    }

    @discardableResult
    private func save(_ run: OrchestratorRun) -> Bool {
        do {
            try store.save(run)
            return true
        } catch {
            persistenceError = error.localizedDescription
            return false
        }
    }

    private func execute(_ commands: [RunCommand], mayStartWork: Bool) {
        for command in commands {
            switch command {
            case .persist:
                break
            case .startSession(let launch):
                guard mayStartWork else { continue }
                startSession(launch)
            case .sendPrompt(let id, let prompt):
                guard mayStartWork else { continue }
                sendPrompt(prompt, to: id)
            case .cancelTurn(let id):
                guard !starting.contains(id) else { continue }
                let runtime = runtime
                Task { await runtime.cancelTurn(in: id) }
            case .endSession(let id):
                forget(id)
                // The reducer ends it again once the start comes back and finds it ended.
                guard canEnd(id) else { continue }
                let runtime = runtime
                Task { await runtime.endSession(id) }
            case .recordCheckpoint(let taskID, let index, let message):
                guard mayStartWork else { continue }
                checkpoint(taskID: taskID, index: index, message: message)
            case .readBaseCheckpoint:
                guard mayStartWork else { continue }
                checkpoint(taskID: nil, index: 0, message: "Base")
            }
        }
    }

    /// A start runs to its end before the session is ended. One that waits for its machine could
    /// take days, and would then start an agent only to stop it.
    private func canEnd(_ id: UUID) -> Bool { !starting.contains(id) || isWaitingForMachine }

    private func forget(_ id: UUID) {
        stopTimers(id)
        turns.removeValue(forKey: id)?.cancel()
        pendingPermissions.removeAll { $0.ask.sessionID == id }
        pendingQuestions.removeAll { $0.sessionID == id }
        userTurns.remove(id)
        asksInQuestion = asksInQuestion.filter { !$0.hasPrefix(id.uuidString) }
    }

    private func startSession(_ launch: SessionLaunch) {
        let id = launch.sessionID
        let request = AgentSessionRequest(
            sessionID: id,
            runID: run.id,
            role: launch.role,
            taskID: launch.taskID,
            agent: launch.agent,
            workingDirectory: workspace.root,
            access: launch.access,
            model: modelPreference(launch.role, launch.agent, run.settings),
            resumeAgentSessionID: launch.resumeAgentSessionID
        )
        starting.insert(id)
        let deadline = timer(.seconds(run.settings.limits.sessionStartSeconds)) { engine in
            guard engine.starting.remove(id) != nil else { return }
            engine.abandonedStarts.insert(id)
            engine.send(.sessionStartFailed(id, .timedOut))
        }
        let runtime = runtime
        Task { [weak self] in
            let event: RunEvent
            var started = false
            do {
                event = .sessionStarted(id, try await runtime.startSession(request))
                started = true
            } catch RunRuntimeError.signInRequired {
                event = .sessionStartFailed(id, .signInRequired)
            } catch {
                event = .sessionStartFailed(id, .turnFailed(error.localizedDescription))
            }
            deadline.cancel()
            // Given up on, or the app is quitting: nobody will use the session, so it must not linger.
            guard let self, self.abandonedStarts.remove(id) == nil, !self.terminated else {
                if started { await runtime.endSession(id) }
                return
            }
            self.starting.remove(id)
            self.send(event)
        }
    }

    private func checkpoint(taskID: String?, index: Int, message: String) {
        let workspace = workspace
        let mode = run.settings.checkpointMode
        let runID = run.id
        // Only a commit is the user's to find later, so only there it matters what else went in.
        let previous = mode == .commits && taskID != nil ? run.headCheckpoint : nil
        let token = UUID()
        dropCheckpointRequest()
        checkpointToken = token
        checkpointTimer = timer(.seconds(run.settings.limits.checkpointSeconds)) { engine in
            guard engine.checkpointToken == token else { return }
            engine.dropCheckpointRequest()
            engine.send(.checkpointFailed(taskID: taskID, message: String(localized: "Recording the checkpoint took too long.")))
        }
        checkpointTask = Task { [weak self] in
            let event: RunEvent
            let (expected, branch) = await Self.branches(in: workspace) { self?.run.branch }
            if taskID != nil, let expected, let branch, branch != expected {
                event = .branchChanged(branch)
            } else {
                do {
                    let sha = try await workspace.checkpoint(mode: mode, runID: runID, index: index, message: message)
                    var files: [String]?
                    if let previous { files = await workspace.changedFiles(from: previous, to: sha) }
                    event = .checkpointRecorded(taskID: taskID, sha: sha, branch: branch?.isEmpty == false ? branch : nil, files: files)
                } catch {
                    event = .checkpointFailed(taskID: taskID, message: error.localizedDescription)
                }
            }
            guard let self, self.checkpointToken == token else { return }
            self.dropCheckpointRequest()
            self.send(event)
        }
    }

    private func dropCheckpointRequest() {
        checkpointToken = nil
        checkpointTimer?.cancel()
        checkpointTimer = nil
        // One that still waits for its machine must not commit anything when that is back.
        checkpointTask?.cancel()
        checkpointTask = nil
    }

    // MARK: Turns

    private func sendPrompt(_ request: PromptRequest, to id: UUID) {
        guard let session = run.agentSession(id) else { return }
        let runtime = runtime
        let limits = run.settings.limits
        stalled.remove(id)
        armStallTimer(id, seconds: limits.stallSeconds)
        if session.role == .worker {
            if hardBudgets[id] == nil { hardBudgets[id] = (.seconds(limits.taskSeconds), nil) }
            // Also picks up a budget paused while the prompt was held back.
            armHardTimer(id)
        }
        turns[id] = Task { [weak self] in
            guard let rendered = await self?.render(request, for: session), let self else { return }
            // Rendering may await (the planner prompt reads the branch). If the run paused, stopped
            // or ended the session meanwhile, the prompt stays owed rather than reaching the agent.
            guard !Task.isCancelled, self.mayStillSend(to: id) else {
                if !Task.isCancelled { self.turns[id] = nil }
                self.stallTimers.removeValue(forKey: id)?.cancel()
                self.send(.promptWithheld(id, request))
                return
            }
            let result = await runtime.runTurn(rendered.text, displayedAs: rendered.display, in: id)
            self.turns[id] = nil
            self.stallTimers.removeValue(forKey: id)?.cancel()
            self.stalled.remove(id)
            self.send(.turnEnded(id, self.reply(to: result, in: id), byUser: false, cost: Self.cost(of: result)))
        }
    }

    private func mayStillSend(to id: UUID) -> Bool {
        guard run.isActive, run.hold != .userPaused, run.hold != .interrupted,
              let session = run.agentSession(id) else { return false }
        return session.endedAt == nil && session.awaitingReply
    }

    private func render(_ request: PromptRequest, for session: RunAgentSession) async -> (text: String, display: String?) {
        // The agent's name for the folder, which for one on another machine isn't the app's.
        let path = RemotePath(workspace.root)?.absolutePath ?? workspace.root.path
        switch request {
        case .planner:
            let branch = await Self.checkedOutBranch(in: workspace).flatMap { $0.isEmpty ? nil : $0 }
            return (RolePrompts.planner(goal: run.goal, worktreePath: path, branch: branch, limits: run.settings.limits), run.goal)
        case .replanner(let trigger):
            return (
                RolePrompts.replanner(run: run, trigger: trigger, worktreePath: path, headCheckpoint: run.headCheckpoint),
                String(localized: "Revising the plan")
            )
        case .worker(let taskID):
            let task = run.plan.task(id: taskID) ?? PlanTask(id: taskID)
            return (
                RolePrompts.worker(task: task, run: run, worktreePath: path),
                RolePrompts.displayLine(for: .worker, task: task, milestone: nil)
            )
        case .resume(let taskID, let sameSession, let startCheckpoint):
            let task = run.plan.task(id: taskID) ?? PlanTask(id: taskID)
            return (
                RolePrompts.resume(task: task, run: run, sameSession: sameSession, startCheckpoint: startCheckpoint),
                String(localized: "Resuming ") + RolePrompts.displayLine(for: .worker, task: task, milestone: nil)
            )
        case .reviewer(let milestoneID, let from, let to):
            let milestone = milestoneID.flatMap { id in run.plan.milestones.first { $0.id == id } }
            return (
                RolePrompts.reviewer(milestone: milestone, run: run, worktreePath: path, fromCheckpoint: from, toCheckpoint: to),
                RolePrompts.displayLine(for: .reviewer, task: nil, milestone: milestone)
            )
        case .repair(let kind, let problems):
            return (RolePrompts.repair(kind: kind, problems: problems), String(localized: "Asked to fix the reply's format"))
        }
    }

    /// Parses a finished turn for the session's role. Structured output wins over the text.
    func reply(to result: TurnResult, in id: UUID) -> TurnReply {
        switch result.outcome {
        case .endTurn: break
        case .cancelled: return .failed(.cancelled)
        case .maxTokens: return .failed(.maxTokens)
        case .refusal: return .failed(.refusal)
        case .failed(let message): return .failed(.turnFailed(message))
        case .processExited: return .failed(.processExited)
        case .signInRequired: return .failed(.signInRequired)
        }
        guard let session = run.agentSession(id) else { return .noBlock(result.text) }
        let limits = run.settings.limits
        do {
            switch session.role {
            case .planner:
                if let data = result.structured { return .plan(try StructuredReply.plan(from: data, limits: limits)) }
                let tagged = StructuredReply.blocks(in: result.text).contains { $0.kind == .plan }
                do {
                    return .plan(try StructuredReply.plan(from: result.text, limits: limits))
                } catch is ReplyProblems where !tagged {
                    // Planners ask questions in plain text. Only a reply that tried to give a plan
                    // and got it wrong is malformed; anything else is for the user to answer.
                    return .noBlock(result.text)
                }
            case .worker:
                let task = session.taskID.flatMap { run.plan.task(id: $0) } ?? PlanTask(id: session.taskID ?? "")
                if let data = result.structured { return .handoff(try StructuredReply.handoff(from: data, for: task)) }
                return .handoff(try StructuredReply.handoff(from: result.text, for: task))
            case .reviewer:
                if let data = result.structured { return .review(try StructuredReply.findings(from: data)) }
                return .review(try StructuredReply.findings(from: result.text))
            }
        } catch let problems as ReplyProblems {
            let kind: StructuredReplyKind = switch session.role {
            case .planner: .plan
            case .worker: .handoff
            case .reviewer: .findings
            }
            return .malformed(kind, problems.messages)
        } catch {
            return .malformed(.plan, ["\(error)"])
        }
    }

    private static func cost(of result: TurnResult) -> TurnCost? {
        result.cost.map { TurnCost(amount: $0, currency: result.currency) }
    }

    // MARK: Runtime events

    private func handle(_ event: RuntimeEvent) {
        guard !terminated else { return }
        switch event {
        case .permissionAsked(let ask):
            guard let session = run.agentSession(ask.sessionID), session.endedAt == nil else { return }
            let kind = session.taskID.flatMap { run.plan.task(id: $0)?.kind }
            if workspace.root.isRemote, PermissionPolicy.dependsOnPlaces(ask, autonomy: run.settings.autonomy) {
                decideOnMachine(PendingPermission(ask: ask, role: session.role, taskID: session.taskID), taskKind: kind)
                return
            }
            let decision = workspace.root.isRemote
                ? PermissionPolicy.decide(ask, role: session.role, taskKind: kind, autonomy: run.settings.autonomy, places: [])
                : PermissionPolicy.decide(ask, role: session.role, taskKind: kind, autonomy: run.settings.autonomy, worktree: workspace.root)
            carryOut(decision, on: PendingPermission(ask: ask, role: session.role, taskID: session.taskID))
        case .permissionWithdrawn(let askID, let sessionID):
            asksInQuestion.remove("\(sessionID.uuidString)/\(askID)")
            pendingPermissions.removeAll { $0.ask.id == askID && $0.ask.sessionID == sessionID }
            userStoppedWaiting(on: sessionID)
        case .questionAsked(let sessionID, let message):
            guard let session = run.agentSession(sessionID), session.endedAt == nil else { return }
            let question = PendingQuestion(sessionID: sessionID, role: session.role, message: message)
            if let index = pendingQuestions.firstIndex(where: { $0.sessionID == sessionID }) {
                pendingQuestions[index] = question
            } else {
                pendingQuestions.append(question)
            }
            stallTimers.removeValue(forKey: sessionID)?.cancel()
            pauseHardTimer(sessionID)
        case .questionsSettled(let sessionID):
            pendingQuestions.removeAll { $0.sessionID == sessionID }
            userStoppedWaiting(on: sessionID)
        case .activity(let sessionID):
            rearmStallTimer(sessionID)
            if stalled.remove(sessionID) != nil { send(.activityResumed(sessionID)) }
        case .agentSessionIDConfirmed(let sessionID, let id):
            send(.agentSessionIDConfirmed(sessionID, id))
        case .sessionEnded(let sessionID):
            forget(sessionID)
            send(.sessionEnded(sessionID))
        case .userTurnStarted(let sessionID):
            guard let session = run.agentSession(sessionID), session.endedAt == nil else { return }
            userTurns.insert(sessionID)
        case .userTurnFinished(let sessionID, let result):
            userTurns.remove(sessionID)
            userTurnFinished(sessionID, result)
        }
    }

    private func carryOut(_ decision: PermissionDecision, on pending: PendingPermission) {
        let ask = pending.ask
        switch decision {
        case .answer(let optionID):
            let runtime = runtime
            Task { await runtime.respond(to: ask.id, in: ask.sessionID, optionID: optionID) }
        case .askUser:
            pendingPermissions.append(pending)
            // Waiting on the user is neither a stall nor time the task spends working.
            stallTimers.removeValue(forKey: ask.sessionID)?.cancel()
            pauseHardTimer(ask.sessionID)
        }
    }

    /// Where the paths lead has to be asked over there first. By the time the answer is here the
    /// request can be gone, or the run another.
    private func decideOnMachine(_ pending: PendingPermission, taskKind: TaskKind?) {
        asksInQuestion.insert(pending.id)
        let workspace = workspace
        Task { [weak self] in
            let places = await workspace.places(of: pending.ask.paths)
            guard let self, self.asksInQuestion.remove(pending.id) != nil, !self.terminated else { return }
            self.carryOut(
                PermissionPolicy.decide(pending.ask, role: pending.role, taskKind: taskKind, autonomy: self.run.settings.autonomy, places: places), on: pending
            )
        }
    }

    private func userTurnFinished(_ id: UUID, _ result: TurnResult) {
        guard let session = run.agentSession(id) else { return }
        var reply = reply(to: result, in: id)
        // Only a handoff that was tried is worth asking for again; without one they were just talking.
        if session.role == .worker, case .malformed = reply, !StructuredReply.blocks(in: result.text).contains(where: { $0.kind == .handoff }) {
            reply = .noBlock(result.text)
        }
        send(.turnEnded(id, reply, byUser: true, cost: Self.cost(of: result)))
        // Only a valid handoff ends a blocked task; anything else is the user and the worker talking.
        if session.role == .worker, case .handoff(let handoff) = reply,
           let taskID = session.taskID, run.plan.task(id: taskID)?.status == .blocked {
            send(.blockerAnswered(id, handoff))
        }
    }

    // MARK: The machine

    private func machineChanged(isReachable: Bool) {
        guard !terminated, isWaitingForMachine == isReachable else { return }
        isWaitingForMachine = !isReachable
        countdowns.removeAll { $0.isOver }
        if isReachable {
            // From the start: how much of the time before was already the machine's fault, nobody knows.
            for countdown in countdowns { countdown.start() }
            let owed = hardTimersOwed
            hardTimersOwed = []
            for id in owed { armHardTimer(id) }
        } else {
            for id in Array(hardTimers.keys) {
                pauseHardTimer(id)
                hardTimersOwed.insert(id)
            }
            for countdown in countdowns { countdown.stop() }
        }
    }

    // MARK: Timers

    /// Fires once, a while after it was last started.
    @MainActor private final class Countdown {
        private let run: (Countdown) -> Task<Void, Never>
        private var task: Task<Void, Never>?
        private(set) var isOver = false

        init(run: @escaping (Countdown) -> Task<Void, Never>) { self.run = run }

        func start() {
            guard !isOver else { return }
            task?.cancel()
            task = run(self)
        }

        func stop() {
            task?.cancel()
            task = nil
        }

        func cancel() {
            isOver = true
            stop()
        }
    }

    private func armStallTimer(_ id: UUID, seconds: Int) {
        stallTimers.removeValue(forKey: id)?.cancel()
        stallTimers[id] = timer(.seconds(seconds)) { engine in
            engine.stallTimers[id] = nil
            guard engine.turns[id] != nil, !engine.isWaitingOnUser(id) else { return }
            engine.stalled.insert(id)
            engine.send(.stalled(id))
        }
    }

    /// Restarts the stall interval, but only while the engine's own turn runs in the session.
    private func rearmStallTimer(_ id: UUID) {
        guard turns[id] != nil, !isWaitingOnUser(id) else { return }
        armStallTimer(id, seconds: run.settings.limits.stallSeconds)
    }

    /// A session with a permission request or a question open is neither stalled nor working.
    private func isWaitingOnUser(_ id: UUID) -> Bool {
        pendingPermissions.contains { $0.ask.sessionID == id } || pendingQuestions.contains { $0.sessionID == id }
    }

    private func userStoppedWaiting(on id: UUID) {
        guard !isWaitingOnUser(id) else { return }
        rearmStallTimer(id)
        armHardTimer(id)
    }

    private func armHardTimer(_ id: UUID) {
        guard hardTimers[id] == nil, let budget = hardBudgets[id], !isWaitingOnUser(id) else { return }
        guard !isWaitingForMachine else {
            hardTimersOwed.insert(id)
            return
        }
        hardBudgets[id] = (budget.remaining, elapsed())
        hardTimers[id] = timer(budget.remaining) { engine in
            engine.hardTimers[id] = nil
            engine.send(.taskTimedOut(session: id))
        }
    }

    private func pauseHardTimer(_ id: UUID) {
        hardTimersOwed.remove(id)
        guard let timer = hardTimers.removeValue(forKey: id), let budget = hardBudgets[id], let armedAt = budget.armedAt else { return }
        timer.cancel()
        hardBudgets[id] = (max(budget.remaining - (elapsed() - armedAt), .zero), nil)
    }

    private func stopTimers(_ id: UUID) {
        stallTimers.removeValue(forKey: id)?.cancel()
        hardTimers.removeValue(forKey: id)?.cancel()
        hardBudgets[id] = nil
        hardTimersOwed.remove(id)
        stalled.remove(id)
    }

    private func timer(_ duration: Duration, fire: @escaping @MainActor (RunEngine) -> Void) -> Countdown {
        let clock = clock
        let countdown = Countdown { [weak self] countdown in
            Task { [weak self, weak countdown] in
                do {
                    try await clock.sleep(for: duration)
                } catch {
                    return
                }
                guard let self, let countdown, !Task.isCancelled else { return }
                countdown.cancel()
                fire(self)
            }
        }
        countdowns.removeAll { $0.isOver }
        countdowns.append(countdown)
        if !isWaitingForMachine { countdown.start() }
        return countdown
    }

    private static func stopwatch<C: Clock>(_ clock: C) -> @Sendable () -> Duration where C.Duration == Duration {
        let start = clock.now
        return { start.duration(to: clock.now) }
    }
}
