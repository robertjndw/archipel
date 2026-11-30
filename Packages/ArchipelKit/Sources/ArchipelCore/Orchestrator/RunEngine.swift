import Foundation
import Observation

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
    /// The run file came from a newer build. Nothing is started, changed or saved.
    public let isReadOnly: Bool
    /// The last save failed. No new work starts until `retryPersistence()` succeeds.
    public private(set) var persistenceError: String?
    /// Called with the run before and after every change.
    @ObservationIgnored public var onChange: (@MainActor (OrchestratorRun, OrchestratorRun) -> Void)?

    @ObservationIgnored private let runtime: any RunRuntime
    @ObservationIgnored private let workspace: any RunWorkspace
    @ObservationIgnored private let store: RunStore
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let modelPreference: @Sendable (RunRole, AgentKind, RunSettings) -> ModelPreference?
    @ObservationIgnored private let date: @Sendable () -> Date

    @ObservationIgnored private var listener: Task<Void, Never>?
    /// Sessions whose start is still in flight; ending one waits for the start to come back.
    @ObservationIgnored private var starting: Set<UUID> = []
    @ObservationIgnored private var turns: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var stallTimers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var hardTimers: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var stalled: Set<UUID> = []
    /// After `terminate()`, results still arriving from the old runtime must not touch the run file,
    /// which the next launch owns.
    @ObservationIgnored private var terminated = false

    public static let defaultModelPreference: @Sendable (RunRole, AgentKind, RunSettings) -> ModelPreference? = { role, _, settings in
        guard let assignment = settings.roles[role], assignment.model != nil || assignment.thoughtLevel != nil else { return nil }
        return ModelPreference(model: assignment.model, thoughtLevel: assignment.thoughtLevel)
    }

    public init(
        run: OrchestratorRun,
        runtime: any RunRuntime,
        workspace: any RunWorkspace,
        store: RunStore,
        clock: any Clock<Duration> = ContinuousClock(),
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
        guard !self.isReadOnly else { return }
        let events = runtime.events
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                self.handle(event)
            }
        }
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
    public func pause(now: Bool) { send(.pause(now: now)) }
    public func resume() { send(.resume) }
    public func stop() { send(.stop) }
    public func signOff() { send(.signOff) }
    public func retry(taskID: String) { send(.retry(taskID: taskID)) }
    public func accept(taskID: String) { send(.accept(taskID: taskID)) }
    public func addFixTask(for taskID: String) { send(.addFixTask(taskID: taskID)) }
    public func askPlannerToRevise() { send(.askPlannerToRevise) }
    public func updateSettings(_ settings: RunSettings) { send(.settingsChanged(settings)) }
    public func rename(_ title: String?) { send(.renamed(title)) }
    public func editGoal(_ goal: String) { send(.goalEdited(goal)) }

    /// Call once after loading a run at app launch, before anything else.
    public func relaunched() { send(.relaunched) }

    /// `permissionID` is a `PendingPermission.id`.
    public func answer(_ permissionID: String, optionID: String) {
        guard let index = pendingPermissions.firstIndex(where: { $0.id == permissionID }) else { return }
        let pending = pendingPermissions.remove(at: index)
        rearmStallTimer(pending.ask.sessionID)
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
        for task in Array(turns.values) + Array(stallTimers.values) + Array(hardTimers.values) { task.cancel() }
        turns = [:]
        stallTimers = [:]
        hardTimers = [:]
        guard !isReadOnly else { return }
        for session in run.agentSessions where session.endedAt == nil {
            await runtime.endSession(session.id)
        }
        save(run)
    }

    /// Saves again after a failure. Work in flight when the save failed may not match the file, so
    /// on success the run is settled as after a relaunch and holds for the user.
    public func retryPersistence() {
        guard persistenceError != nil else { return }
        guard save(run) else { return }
        persistenceError = nil
        for session in run.agentSessions where session.endedAt == nil {
            let runtime = runtime
            let id = session.id
            Task { await runtime.endSession(id) }
        }
        send(.relaunched)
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
                stopTimers(id)
                pendingPermissions.removeAll { $0.ask.sessionID == id }
                // The reducer ends it again once the start comes back and finds it ended.
                guard !starting.contains(id) else { continue }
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

    private func startSession(_ launch: SessionLaunch) {
        let request = AgentSessionRequest(
            sessionID: launch.sessionID,
            runID: run.id,
            role: launch.role,
            taskID: launch.taskID,
            agent: launch.agent,
            workingDirectory: workspace.root,
            access: launch.access,
            model: modelPreference(launch.role, launch.agent, run.settings),
            resumeAgentSessionID: launch.resumeAgentSessionID
        )
        starting.insert(launch.sessionID)
        let runtime = runtime
        Task { [weak self] in
            let event: RunEvent
            do {
                event = .sessionStarted(launch.sessionID, try await runtime.startSession(request))
            } catch RunRuntimeError.signInRequired {
                event = .sessionStartFailed(launch.sessionID, .signInRequired)
            } catch {
                event = .sessionStartFailed(launch.sessionID, .turnFailed(error.localizedDescription))
            }
            guard let self else { return }
            self.starting.remove(launch.sessionID)
            self.send(event)
        }
    }

    private func checkpoint(taskID: String?, index: Int, message: String) {
        let workspace = workspace
        let mode = run.settings.checkpointMode
        let runID = run.id
        Task { [weak self] in
            let event: RunEvent
            do {
                let sha = try await workspace.checkpoint(mode: mode, runID: runID, index: index, message: message)
                event = .checkpointRecorded(taskID: taskID, sha: sha)
            } catch {
                event = .checkpointFailed(taskID: taskID, message: error.localizedDescription)
            }
            self?.send(event)
        }
    }

    // MARK: Turns

    private func sendPrompt(_ request: PromptRequest, to id: UUID) {
        guard let session = run.agentSession(id) else { return }
        let runtime = runtime
        let limits = run.settings.limits
        stalled.remove(id)
        armStallTimer(id, seconds: limits.stallSeconds)
        if session.role == .worker, hardTimers[id] == nil, let taskID = session.taskID {
            hardTimers[id] = timer(seconds: limits.taskSeconds) { engine in
                engine.hardTimers[id] = nil
                engine.send(.taskTimedOut(taskID))
            }
        }
        turns[id] = Task { [weak self] in
            guard let rendered = await self?.render(request, for: session) else { return }
            let result = await runtime.runTurn(rendered.text, displayedAs: rendered.display, in: id)
            guard let self else { return }
            self.turns[id] = nil
            self.stallTimers.removeValue(forKey: id)?.cancel()
            self.stalled.remove(id)
            self.send(.turnEnded(id, self.reply(to: result, in: id), byUser: false, cost: Self.cost(of: result)))
        }
    }

    private func render(_ request: PromptRequest, for session: RunAgentSession) async -> (text: String, display: String?) {
        let path = workspace.root.path
        switch request {
        case .planner:
            let branch = await workspace.branch()
            return (RolePrompts.planner(goal: run.goal, worktreePath: path, branch: branch, limits: run.settings.limits), run.goal)
        case .replanner(let trigger):
            return (
                RolePrompts.replanner(run: run, trigger: trigger, worktreePath: path, headCheckpoint: run.headCheckpoint),
                "Revising the plan"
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
                "Resuming " + RolePrompts.displayLine(for: .worker, task: task, milestone: nil)
            )
        case .reviewer(let milestoneID, let from, let to):
            let milestone = milestoneID.flatMap { id in run.plan.milestones.first { $0.id == id } }
            return (
                RolePrompts.reviewer(milestone: milestone, run: run, worktreePath: path, fromCheckpoint: from, toCheckpoint: to),
                RolePrompts.displayLine(for: .reviewer, task: nil, milestone: milestone)
            )
        case .repair(let kind, let problems):
            return (RolePrompts.repair(kind: kind, problems: problems), "Asked to fix the reply's format")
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
            let decision = PermissionPolicy.decide(ask, role: session.role, taskKind: kind, autonomy: run.settings.autonomy, worktree: workspace.root)
            switch decision {
            case .answer(let optionID):
                let runtime = runtime
                Task { await runtime.respond(to: ask.id, in: ask.sessionID, optionID: optionID) }
            case .askUser:
                pendingPermissions.append(PendingPermission(ask: ask, role: session.role, taskID: session.taskID))
                // Waiting on the user is not a stall.
                stallTimers.removeValue(forKey: ask.sessionID)?.cancel()
            }
        case .permissionWithdrawn(let askID, let sessionID):
            pendingPermissions.removeAll { $0.ask.id == askID && $0.ask.sessionID == sessionID }
            rearmStallTimer(sessionID)
        case .activity(let sessionID):
            rearmStallTimer(sessionID)
            if stalled.remove(sessionID) != nil { send(.activityResumed(sessionID)) }
        case .agentSessionIDConfirmed(let sessionID, let id):
            send(.agentSessionIDConfirmed(sessionID, id))
        case .sessionEnded(let sessionID):
            stopTimers(sessionID)
            pendingPermissions.removeAll { $0.ask.sessionID == sessionID }
            send(.sessionEnded(sessionID))
        case .userTurnFinished(let sessionID, let result):
            userTurnFinished(sessionID, result)
        }
    }

    private func userTurnFinished(_ id: UUID, _ result: TurnResult) {
        guard let session = run.agentSession(id) else { return }
        let reply = reply(to: result, in: id)
        send(.turnEnded(id, reply, byUser: true, cost: Self.cost(of: result)))
        // Only a valid handoff ends a blocked task; anything else is the user and the worker talking.
        if session.role == .worker, case .handoff(let handoff) = reply,
           let taskID = session.taskID, run.plan.task(id: taskID)?.status == .blocked {
            send(.blockerAnswered(id, handoff))
        }
    }

    // MARK: Timers

    private func armStallTimer(_ id: UUID, seconds: Int) {
        stallTimers.removeValue(forKey: id)?.cancel()
        stallTimers[id] = timer(seconds: seconds) { engine in
            engine.stallTimers[id] = nil
            guard engine.turns[id] != nil,
                  !engine.pendingPermissions.contains(where: { $0.ask.sessionID == id }) else { return }
            engine.stalled.insert(id)
            engine.send(.stalled(id))
        }
    }

    /// Restarts the stall interval, but only while the engine's own turn runs in the session.
    private func rearmStallTimer(_ id: UUID) {
        guard turns[id] != nil, !pendingPermissions.contains(where: { $0.ask.sessionID == id }) else { return }
        armStallTimer(id, seconds: run.settings.limits.stallSeconds)
    }

    private func stopTimers(_ id: UUID) {
        stallTimers.removeValue(forKey: id)?.cancel()
        hardTimers.removeValue(forKey: id)?.cancel()
        stalled.remove(id)
    }

    private func timer(seconds: Int, fire: @escaping @MainActor (RunEngine) -> Void) -> Task<Void, Never> {
        let clock = clock
        return Task { [weak self] in
            do {
                try await clock.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            fire(self)
        }
    }
}
