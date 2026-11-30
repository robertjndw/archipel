import Foundation

/// Something that happened to a run: an agent replied, the workspace answered, or the user acted.
public enum RunEvent: Equatable, Sendable {
    // MARK: Engine and agents

    /// The run has its goal; planning starts. Does nothing once a planner session exists.
    case start
    case sessionStarted(UUID, AgentSessionInfo)
    case sessionStartFailed(UUID, AttemptFailure)
    case agentSessionIDConfirmed(UUID, String)
    /// The runtime lost the session outside any turn the engine is waiting on, or during one.
    case sessionEnded(UUID)
    /// A turn ended. `byUser` marks a turn the user typed into the session's composer.
    case turnEnded(UUID, TurnReply, byUser: Bool = false, cost: TurnCost? = nil)
    /// The user answered a blocked task in its still-open session, and the turn ended in a valid handoff.
    case blockerAnswered(UUID, Handoff)
    /// `taskID` is nil for the run's base checkpoint.
    case checkpointRecorded(taskID: String?, sha: String)
    case checkpointFailed(taskID: String?, message: String)
    /// No activity and no open permission request for the stall interval while a turn ran.
    case stalled(UUID)
    /// A session reported stalled showed activity again.
    case activityResumed(UUID)
    /// The task's turn ran past the hard time limit.
    case taskTimedOut(String)
    /// The app started again with this run loaded. Nothing that was in flight is still running.
    case relaunched

    // MARK: User

    case approvePlan
    case editDraft(Plan)
    /// Back to the planner's latest proposal, dropping the user's edits.
    case revertDraft
    /// Keep the edited draft and dismiss the notice that a newer proposal exists.
    case keepDraftEdits
    /// Soft pause lets running turns finish; `now` cancels them.
    case pause(now: Bool)
    case resume
    case stop
    case signOff
    case retry(taskID: String)
    case accept(taskID: String)
    case addFixTask(taskID: String)
    case askPlannerToRevise
    /// Takes effect from the next session.
    case settingsChanged(RunSettings)
    case renamed(String?)
    case goalEdited(String)
}

/// A turn's reply, already parsed by the engine for the session's role.
public enum TurnReply: Equatable, Sendable {
    case plan(PlanProposal)
    /// The planner answered without any plan block: a question or a remark for the user.
    case noBlock(String)
    case handoff(Handoff)
    case review(ReviewReport)
    case malformed(StructuredReplyKind, [String])
    case failed(AttemptFailure)
}

public struct TurnCost: Equatable, Sendable {
    public var amount: Double
    public var currency: String?

    public init(amount: Double, currency: String? = nil) {
        self.amount = amount
        self.currency = currency
    }
}

/// Side effects the reducer asks for. The engine executes them in order, after persisting.
public enum RunCommand: Equatable, Sendable {
    /// Save the run before anything else in the batch happens.
    case persist
    case startSession(SessionLaunch)
    case sendPrompt(UUID, PromptRequest)
    case cancelTurn(UUID)
    case endSession(UUID)
    case recordCheckpoint(taskID: String, index: Int, message: String)
    case readBaseCheckpoint
}

public struct SessionLaunch: Equatable, Sendable {
    public var sessionID: UUID
    public var role: RunRole
    public var taskID: String?
    public var agent: AgentKind
    public var access: AccessLevel
    public var resumeAgentSessionID: String?

    public init(sessionID: UUID, role: RunRole, taskID: String?, agent: AgentKind, access: AccessLevel, resumeAgentSessionID: String?) {
        self.sessionID = sessionID
        self.role = role
        self.taskID = taskID
        self.agent = agent
        self.access = access
        self.resumeAgentSessionID = resumeAgentSessionID
    }
}

/// Which prompt to send, described rather than written so the reducer does not depend on wording.
public enum PromptRequest: Equatable, Sendable {
    /// The planner's role prompt, which carries the goal. Shown in the chat as the goal itself.
    case planner
    case worker(taskID: String)
    /// `milestoneID` nil is the final review of the whole run.
    case reviewer(milestoneID: String?, from: String, to: String)
    case replanner(ReplanTrigger)
    case repair(StructuredReplyKind, problems: [String])
    case resume(taskID: String, sameSession: Bool, startCheckpoint: String?)
}

extension OrchestratorRun {
    /// Applies one event and returns what must happen next. `persist` leads whenever the run changed.
    public mutating func reduce(_ event: RunEvent, now: Date) -> [RunCommand] {
        var reducer = RunReducer(run: self, now: now)
        reducer.apply(event)
        let changed = reducer.run != self
        self = reducer.run
        return changed ? [.persist] + reducer.commands : reducer.commands
    }

    /// A session id that depends only on the run and how many sessions it has had, so replaying the
    /// same events gives the same ids. The run id is random, so ids of different runs do not meet.
    public func sessionID(ordinal: Int) -> UUID {
        var bytes = id.uuid
        let n = UInt32(truncatingIfNeeded: ordinal)
        bytes.12 ^= UInt8(truncatingIfNeeded: n >> 24)
        bytes.13 ^= UInt8(truncatingIfNeeded: n >> 16)
        bytes.14 ^= UInt8(truncatingIfNeeded: n >> 8)
        bytes.15 ^= UInt8(truncatingIfNeeded: n)
        return UUID(uuid: bytes)
    }

    /// The newest checkpoint: the last task's, or the base before any task recorded one.
    public var headCheckpoint: String? {
        attempts.last { $0.endCheckpoint != nil }?.endCheckpoint ?? baseCheckpoint
    }

    public func agentSession(_ id: UUID) -> RunAgentSession? {
        agentSessions.first { $0.id == id }
    }

    /// The attempt a session belongs to, if it is a worker's.
    public func attempt(inSession id: UUID) -> TaskAttempt? {
        attempts.last { $0.sessionID == id }
    }
}

private struct RunReducer {
    var run: OrchestratorRun
    let now: Date
    var commands: [RunCommand] = []

    var limits: RunLimits { run.settings.limits }

    // MARK: Dispatch

    mutating func apply(_ event: RunEvent) {
        switch event {
        case .settingsChanged(let settings):
            run.settings = settings
            return
        case .renamed(let title):
            run.title = title
            return
        case .goalEdited(let goal):
            run.goal = goal
            return
        case .relaunched:
            relaunched()
            return
        default:
            break
        }
        // A finished run only closes what is still open; nothing else moves it.
        guard run.isActive else {
            if case .sessionStarted(let id, _) = event { commands.append(.endSession(id)) }
            return
        }

        switch event {
        case .start:
            guard !run.goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  run.phase == .planning,
                  !run.agentSessions.contains(where: { $0.role == .planner }) else { return }
            advance()
        case .sessionStarted(let id, let info): sessionStarted(id, info)
        case .sessionStartFailed(let id, let failure): sessionFailed(id, failure)
        case .agentSessionIDConfirmed(let id, let agentID):
            if let i = sessionIndex(id) { run.agentSessions[i].agentSessionID = agentID }
        case .sessionEnded(let id): sessionEnded(id)
        case .turnEnded(let id, let reply, let byUser, let cost): turnEnded(id, reply, byUser: byUser, cost: cost)
        case .blockerAnswered(let id, let handoff): blockerAnswered(id, handoff)
        case .checkpointRecorded(let taskID, let sha): checkpointRecorded(taskID, sha)
        case .checkpointFailed(let taskID, let message):
            guard let pending = run.pendingCheckpoint, pending.taskID == taskID else { return }
            setHold(.checkpointFailed(taskID: taskID ?? "", message: message))
        case .stalled(let id):
            guard let session = run.agentSession(id), session.endedAt == nil else { return }
            if run.hold == nil { run.hold = .stalled(taskID: session.taskID ?? "") }
        case .activityResumed(let id): clearStall(for: id, advancing: true)
        case .taskTimedOut(let taskID): timedOut(taskID)
        case .approvePlan: approve()
        case .editDraft(let plan):
            guard run.phase == .awaitingPlanApproval else { return }
            run.plan = plan
            run.draftEdited = true
            run.planProblems = []
        case .revertDraft:
            guard run.phase == .awaitingPlanApproval, let proposed = run.proposedPlan else { return }
            run.plan = proposed
            run.draftEdited = false
            run.newerProposalAvailable = false
            run.planProblems = []
        case .keepDraftEdits:
            run.newerProposalAvailable = false
        case .pause(let now): pause(now: now)
        case .resume: resume()
        case .stop: stop()
        case .signOff: signOff()
        case .retry(let taskID): retry(taskID)
        case .accept(let taskID): accept(taskID, advancing: true)
        case .addFixTask(let taskID): addFixTask(for: taskID)
        case .askPlannerToRevise: askPlannerToRevise()
        case .settingsChanged, .renamed, .goalEdited, .relaunched: break
        }
    }

    // MARK: Advancing

    /// Does the next thing the phase calls for. Every path that might let the run move ends here,
    /// and it does nothing while the run holds.
    mutating func advance() {
        // Each pass either acts and returns or settles a milestone; the bound only guards a bug.
        for _ in 0..<(run.plan.milestones.count * 2 + 8) {
            guard run.hold == nil, run.isActive else { return }
            switch run.phase {
            case .planning:
                ensurePlannerChat()
                return
            case .awaitingPlanApproval:
                if openSession(role: .planner) == nil, resumablePlannerID() != nil { reopenPlannerChat() }
                return
            case .replanning:
                if openSession(role: .planner) == nil { _ = launch(role: .planner, taskID: nil) }
                return
            case .reviewing(let milestoneID):
                ensureReviewSession(scope: milestoneID)
                return
            case .finalReview:
                ensureReviewSession(scope: nil)
                return
            case .completed, .stopped:
                return
            case .executing:
                if let waiting = run.plan.milestones.first(where: \.awaitsSignOff) {
                    run.hold = .signOff(milestoneID: waiting.id)
                    return
                }
                guard run.pendingCheckpoint == nil else { return }
                guard run.baseCheckpoint != nil else {
                    run.pendingCheckpoint = PendingCheckpoint(taskID: nil, index: 0, message: "Base")
                    commands.append(.readBaseCheckpoint)
                    return
                }
                switch RunScheduler.situation(run) {
                case .start(let ids):
                    for id in ids {
                        if !startTask(id) { break }
                    }
                    return
                case .waiting, .draining:
                    return
                case .needsAttention(let failed, let blocked):
                    if let taskID = blocked.first {
                        let handoff = run.latestHandoff(for: taskID)
                        let question = handoff?.blocker ?? handoff?.summary ?? ""
                        run.hold = .blocker(taskID: taskID, question: question)
                        return
                    }
                    let taskID = failed[0]
                    if run.settings.autonomy == .askEverything {
                        run.hold = .checkFailed(taskID: taskID)
                        return
                    }
                    automaticReplan(.taskFailed(taskID), failedTask: taskID)
                case .deadlocked(let ids):
                    // Only a defective plan gets here; the planner is the one who can fix it.
                    note("\(ids.joined(separator: ", ")) cannot start: a dependency will never be done.")
                    automaticReplan(.taskBlocked(ids[0]), failedTask: nil)
                case .milestoneFinished(let milestoneID):
                    finishMilestone(milestoneID)
                case .planFinished:
                    finalReviewOrComplete()
                }
            }
        }
    }

    // MARK: Planning

    mutating func ensurePlannerChat() {
        guard openSession(role: .planner) == nil else { return }
        if resumablePlannerID() != nil {
            reopenPlannerChat()
        } else {
            _ = launch(role: .planner, taskID: nil)
        }
    }

    /// The agent conversation of the latest planning chat, if the agent ever confirmed one.
    func resumablePlannerID() -> String? {
        guard !isReplanning else { return nil }
        return run.agentSessions.last { $0.role == .planner }?.agentSessionID
    }

    var isReplanning: Bool {
        if case .replanning = run.phase { return true }
        return false
    }

    /// Reopening a chat is not new work, so it neither counts toward nor waits on the session limit.
    mutating func reopenPlannerChat() {
        guard let agentID = resumablePlannerID() else { return }
        _ = launch(role: .planner, taskID: nil, resume: agentID, reopening: true)
    }

    mutating func plannerReply(_ id: UUID, _ reply: TurnReply) {
        switch run.phase {
        case .planning, .awaitingPlanApproval: planningReply(id, reply)
        case .replanning(let trigger): replanReply(id, trigger, reply)
        default: break
        }
    }

    mutating func planningReply(_ id: UUID, _ reply: TurnReply) {
        switch reply {
        case .plan(let proposal):
            resetRepairs(id)
            if let question = proposal.needsUser {
                setHold(.plannerNeedsUser(question: question))
                return
            }
            clearPlannerHold()
            if run.phase == .awaitingPlanApproval {
                run.proposedPlan = proposal.plan
                if run.draftEdited {
                    run.newerProposalAvailable = true
                } else {
                    run.plan = proposal.plan
                    run.planProblems = []
                }
                return
            }
            run.plan = proposal.plan
            run.proposedPlan = proposal.plan
            run.planProblems = []
            run.draftEdited = false
            run.newerProposalAvailable = false
            run.phase = .awaitingPlanApproval
            if !run.settings.requiresPlanApproval { approve() }
        case .noBlock(let text):
            // While approving, the user and the planner are just talking; the draft is what waits.
            if run.phase == .planning { setHold(.plannerNeedsUser(question: Self.excerpt(text))) }
        case .malformed(_, let problems):
            if !repair(id, kind: .plan, problems: problems), run.phase == .planning {
                setHold(.plannerNeedsUser(question: "The planner's plan could not be read: " + problems.joined(separator: " ")))
            }
        case .failed(let failure):
            // A turn the user stopped leaves the chat open for them to carry on.
            guard failure != .cancelled else { return }
            endSession(id)
            setHold(.agentUnavailable(role: .planner, message: Self.describe(failure)))
        case .handoff, .review:
            _ = repair(id, kind: .plan, problems: ["The reply has no `archipel-plan` block."])
        }
    }

    mutating func approve() {
        guard run.phase == .awaitingPlanApproval else { return }
        let problems = PlanValidator.problems(in: run.plan, limits: limits)
        guard problems.isEmpty else {
            run.planProblems = problems
            return
        }
        for m in run.plan.milestones.indices {
            for t in run.plan.milestones[m].tasks.indices {
                run.plan.milestones[m].tasks[t].status = .pending
            }
        }
        run.planProblems = []
        run.draftEdited = false
        run.newerProposalAvailable = false
        if run.hold != .userPaused { run.hold = nil }
        for session in run.agentSessions where session.role == .planner && session.endedAt == nil {
            endSession(session.id)
        }
        run.phase = .executing
        advance()
    }

    // MARK: Re-planning

    /// A re-plan the engine decided on, which the limits may turn into a hold for the user.
    mutating func automaticReplan(_ trigger: ReplanTrigger, failedTask: String?) {
        if run.counters.replans >= limits.replansPerRun {
            run.hold = .limit(.replans)
        } else if run.counters.replansSinceProgress >= limits.replansWithoutProgress {
            // A failed check has its own choices for the user, which say more than a bare limit.
            if let taskID = failedTask, run.latestHandoff(for: taskID)?.hasFailingCheck == true {
                run.hold = .checkFailed(taskID: taskID)
            } else {
                run.hold = .limit(.replansWithoutProgress)
            }
        } else {
            beginReplan(trigger)
        }
    }

    mutating func beginReplan(_ trigger: ReplanTrigger) {
        run.counters.replans += 1
        run.counters.replansSinceProgress += 1
        // A blocked task's chat closes: the revision either resets the task or drops it.
        for task in run.plan.allTasks where task.status == .blocked {
            if let attempt = run.attempts(for: task.id).last, openSession(attempt.sessionID) {
                endSession(attempt.sessionID)
            }
        }
        run.phase = .replanning(trigger)
    }

    mutating func replanReply(_ id: UUID, _ trigger: ReplanTrigger, _ reply: TurnReply) {
        switch reply {
        case .plan(let proposal):
            resetRepairs(id)
            if let question = proposal.needsUser {
                setHold(.plannerNeedsUser(question: question))
                return
            }
            let merged: (plan: Plan, note: (added: [String], dropped: [String], changed: [String]))
            do {
                merged = try PlanReconciler.merge(
                    current: run.plan,
                    revised: proposal.plan,
                    limits: limits,
                    retiredIDs: Set(run.attempts.map(\.taskID))
                )
            } catch let problems as ReplyProblems {
                replanUnreadable(id, problems.messages)
                return
            } catch {
                replanUnreadable(id, ["\(error)"])
                return
            }
            run.planRevision += 1
            run.revisions.append(PlanRevisionNote(
                revision: run.planRevision,
                date: now,
                trigger: trigger,
                rationale: proposal.rationale ?? "",
                addedTaskIDs: merged.note.added,
                droppedTaskIDs: merged.note.dropped,
                changedTaskIDs: merged.note.changed
            ))
            run.plan = merged.plan
            endSession(id)
            clearPlannerHold()
            run.phase = .executing
            advance()
        case .noBlock(let text):
            setHold(.plannerNeedsUser(question: Self.excerpt(text)))
        case .malformed(_, let problems):
            replanUnreadable(id, problems)
        case .failed(let failure):
            endSession(id)
            // Stopped by a pause: Resume runs the re-plan again in a fresh session.
            guard failure != .cancelled else { return }
            setHold(.agentUnavailable(role: .planner, message: Self.describe(failure)))
        case .handoff, .review:
            replanUnreadable(id, ["The reply has no `archipel-plan` block."])
        }
    }

    /// The session stays open after the repair cap so the user can talk the planner round.
    mutating func replanUnreadable(_ id: UUID, _ problems: [String]) {
        if !repair(id, kind: .plan, problems: problems) {
            setHold(.plannerNeedsUser(question: "The revised plan could not be used: " + problems.joined(separator: " ")))
        }
    }

    mutating func askPlannerToRevise() {
        guard run.phase == .executing, RunScheduler.runningTaskIDs(run.plan).isEmpty,
              run.pendingCheckpoint == nil else { return }
        let trigger: ReplanTrigger
        switch run.hold {
        case .checkFailed(let taskID): trigger = .taskFailed(taskID)
        case .blocker(let taskID, _): trigger = .taskBlocked(taskID)
        default: trigger = .userRequested
        }
        run.hold = nil
        beginReplan(trigger)
        advance()
    }

    // MARK: Tasks

    /// False when the session limit stopped it, so the caller starts nothing more.
    mutating func startTask(_ taskID: String) -> Bool {
        guard let (m, t) = taskIndex(taskID) else { return false }
        let task = run.plan.milestones[m].tasks[t]
        let previous = run.attempts(for: taskID).last
        // A write task cut off mid-turn may have left part of its work in the tree; it is told so.
        let continuation = task.kind == .write && task.status == .interrupted
            && previous != nil && previous?.endCheckpoint == nil
        var resumeID: String?
        if continuation, let previous, previous.failure == .cancelled || previous.failure == .signInRequired {
            resumeID = run.agentSession(previous.sessionID)?.agentSessionID
        }
        guard let sessionID = launch(role: .worker, taskID: taskID, kind: task.kind, resume: resumeID) else { return false }
        if run.plan.milestones[m].checkpoint == nil {
            run.plan.milestones[m].checkpoint = MilestoneCheckpoint(base: run.headCheckpoint ?? "")
        }
        run.attempts.append(TaskAttempt(
            taskID: taskID,
            number: run.attempts(for: taskID).count + 1,
            sessionID: sessionID,
            startCheckpoint: continuation ? previous?.startCheckpoint : run.headCheckpoint,
            startedAt: now,
            isContinuation: continuation
        ))
        run.plan.milestones[m].tasks[t].status = .running
        return true
    }

    /// The attempt index of a worker session whose task is running and still owes a reply.
    func activeAttempt(_ sessionID: UUID) -> Int? {
        guard let index = run.attempts.lastIndex(where: { $0.sessionID == sessionID }) else { return nil }
        let attempt = run.attempts[index]
        guard attempt.handoff == nil, attempt.failure == nil,
              run.plan.task(id: attempt.taskID)?.status == .running else { return nil }
        return index
    }

    mutating func workerReply(_ id: UUID, _ reply: TurnReply) {
        guard let index = activeAttempt(id) else { return }
        switch reply {
        case .handoff(let handoff):
            resetRepairs(id)
            acceptHandoff(index, handoff)
        case .malformed(_, let problems):
            if !repair(id, kind: .handoff, problems: problems) {
                attemptFailed(index, .malformedOutput(problems.joined(separator: "\n")))
            }
        case .failed(let failure):
            attemptFailed(index, failure)
        case .plan, .review, .noBlock:
            let problems = ["The reply has no `archipel-handoff` block."]
            if !repair(id, kind: .handoff, problems: problems) {
                attemptFailed(index, .malformedOutput(problems.joined(separator: "\n")))
            }
        }
    }

    mutating func acceptHandoff(_ index: Int, _ handoff: Handoff) {
        let attempt = run.attempts[index]
        let taskID = attempt.taskID
        guard let task = run.plan.task(id: taskID) else { return }
        run.attempts[index].handoff = handoff
        run.attempts[index].endedAt = now
        switch handoff.status {
        case .done where !handoff.hasFailingCheck:
            endSession(attempt.sessionID)
            if task.kind == .write {
                requestCheckpoint(for: taskID)
            } else {
                markDone(taskID)
            }
        case .blocked:
            // The session stays open: the user answers the question in it.
            setStatus(taskID, .blocked)
        case .done, .failed:
            endSession(attempt.sessionID)
            setStatus(taskID, .failed)
        }
        advance()
    }

    mutating func attemptFailed(_ index: Int, _ failure: AttemptFailure) {
        let attempt = run.attempts[index]
        let taskID = attempt.taskID
        guard let task = run.plan.task(id: taskID) else { return }
        run.attempts[index].failure = failure
        run.attempts[index].endedAt = now
        if openSession(attempt.sessionID) { endSession(attempt.sessionID) }
        switch failure {
        case .cancelled:
            setStatus(taskID, .interrupted)
            // Stopped from outside the run's own pause, such as the chat's stop button: the user
            // stepped in, so the task waits for them rather than starting over by itself.
            if run.hold == nil { run.hold = .userPaused }
        case .signInRequired:
            setStatus(taskID, .interrupted)
            setHold(.agentUnavailable(role: .worker, message: Self.describe(failure)))
        case .malformedOutput:
            setStatus(taskID, .failed)
        case .processExited, .turnFailed, .maxTokens, .refusal, .timedOut:
            let counted = run.attempts(for: taskID).filter { Self.countsAsAttempt($0.failure) }.count
            if counted < limits.attemptsPerTask {
                note("\(taskID) is retried in a fresh session after: \(Self.describe(failure))")
                setStatus(taskID, task.kind == .write ? .interrupted : .pending)
            } else {
                setStatus(taskID, .failed)
            }
        }
        advance()
    }

    /// Cut-offs the user caused or must fix do not use up a task's attempts.
    static func countsAsAttempt(_ failure: AttemptFailure?) -> Bool {
        switch failure {
        case .cancelled, .signInRequired: false
        default: true
        }
    }

    mutating func timedOut(_ taskID: String) {
        guard let index = run.attempts.lastIndex(where: { $0.taskID == taskID }),
              activeAttempt(run.attempts[index].sessionID) == index else { return }
        commands.append(.cancelTurn(run.attempts[index].sessionID))
        attemptFailed(index, .timedOut)
    }

    mutating func blockerAnswered(_ id: UUID, _ handoff: Handoff) {
        guard openSession(id),
              let index = run.attempts.lastIndex(where: { $0.sessionID == id }),
              let task = run.plan.task(id: run.attempts[index].taskID),
              task.status == .blocked else { return }
        let question = run.attempts[index].handoff?.blocker ?? ""
        note("\(task.id) was blocked (\(question)); the user answered in its session.")
        setStatus(task.id, .running)
        if case .blocker(let held, _) = run.hold, held == task.id { run.hold = nil }
        acceptHandoff(index, handoff)
    }

    mutating func retry(_ taskID: String) {
        guard run.phase == .executing, let task = run.plan.task(id: taskID),
              task.status == .failed || task.status == .blocked else { return }
        if let attempt = run.attempts(for: taskID).last, openSession(attempt.sessionID) {
            endSession(attempt.sessionID)
        }
        setStatus(taskID, .pending)
        clearTaskHold(taskID)
        advance()
    }

    mutating func accept(_ taskID: String, advancing: Bool) {
        guard run.phase == .executing, run.pendingCheckpoint == nil,
              let task = run.plan.task(id: taskID), task.status == .failed else { return }
        note("\(taskID) was accepted by the user despite failing.")
        clearTaskHold(taskID)
        if task.kind == .write {
            setStatus(taskID, .running)
            requestCheckpoint(for: taskID)
        } else {
            markDone(taskID)
        }
        if advancing { advance() }
    }

    /// Keeps the failed task's work and adds a task right after it to make its checks pass.
    mutating func addFixTask(for taskID: String) {
        guard let task = run.plan.task(id: taskID), task.status == .failed,
              let (m, t) = taskIndex(taskID) else { return }
        let failing = run.latestHandoff(for: taskID)?.checks.filter { $0.outcome == .fail } ?? []
        accept(taskID, advancing: false)
        guard run.plan.task(id: taskID)?.status != .failed else { return }
        var lines = ["Task \(taskID) (\(task.title)) finished, but these acceptance checks failed. Make them pass without undoing its work."]
        for check in failing {
            lines.append("- \(check.check)" + (check.command.map { " (`\($0)`)" } ?? "") + (check.detail.map { ": \($0)" } ?? ""))
        }
        if failing.isEmpty { lines.append("Its acceptance checks were: " + task.acceptanceChecks.joined(separator: "; ")) }
        let fix = PlanTask(
            id: uniqueTaskID("\(taskID)-fix"),
            title: "Make the checks of \(taskID) pass",
            instructions: lines.joined(separator: "\n"),
            kind: .write,
            dependsOn: [taskID],
            acceptanceChecks: failing.isEmpty ? task.acceptanceChecks : failing.map(\.check),
            origin: .user
        )
        run.plan.milestones[m].tasks.insert(fix, at: t + 1)
        advance()
    }

    mutating func markDone(_ taskID: String) {
        setStatus(taskID, .done)
        run.counters.replansSinceProgress = 0
    }

    mutating func requestCheckpoint(for taskID: String) {
        let index = run.attempts.filter { $0.endCheckpoint != nil }.count + 1
        let title = run.plan.task(id: taskID)?.title ?? ""
        let message = title.isEmpty ? taskID : "\(taskID): \(title)"
        run.pendingCheckpoint = PendingCheckpoint(taskID: taskID, index: index, message: message)
        commands.append(.recordCheckpoint(taskID: taskID, index: index, message: message))
    }

    mutating func reissueCheckpoint() {
        guard let pending = run.pendingCheckpoint else { return }
        if let taskID = pending.taskID {
            setStatus(taskID, .running)
            commands.append(.recordCheckpoint(taskID: taskID, index: pending.index, message: pending.message))
        } else {
            commands.append(.readBaseCheckpoint)
        }
    }

    mutating func checkpointRecorded(_ taskID: String?, _ sha: String) {
        guard let pending = run.pendingCheckpoint, pending.taskID == taskID else { return }
        run.pendingCheckpoint = nil
        if case .checkpointFailed = run.hold { run.hold = nil }
        if let taskID {
            if let index = run.attempts.lastIndex(where: { $0.taskID == taskID }) {
                run.attempts[index].endCheckpoint = sha
                if run.attempts[index].endedAt == nil { run.attempts[index].endedAt = now }
            }
            markDone(taskID)
        } else {
            run.baseCheckpoint = sha
        }
        advance()
    }

    // MARK: Reviews

    mutating func finishMilestone(_ milestoneID: String) {
        guard let m = milestoneIndex(milestoneID) else { return }
        let milestone = run.plan.milestones[m]
        if milestone.isFinalFixes {
            run.plan.milestones[m].isReviewed = true
            return
        }
        let changedCode = milestone.tasks.contains { $0.kind == .write && $0.status == .done }
        guard changedCode else {
            markReviewed(milestoneID)
            return
        }
        let base = milestone.checkpoint?.base ?? run.baseCheckpoint ?? ""
        run.plan.milestones[m].checkpoint = MilestoneCheckpoint(base: base, head: run.headCheckpoint)
        run.phase = .reviewing(milestoneID: milestoneID)
    }

    /// Starts the scope's open round, or a new round, unless its reviewer is already at work.
    mutating func ensureReviewSession(scope: String?) {
        let open = run.reviews.lastIndex { $0.milestoneID == scope && $0.verdict == nil }
        if let open, openSession(run.reviews[open].sessionID) { return }
        guard let sessionID = launch(role: .reviewer, taskID: nil) else { return }
        if let open {
            run.reviews[open].sessionID = sessionID
            return
        }
        let from: String
        let to: String
        if let scope, let milestone = run.plan.milestones.first(where: { $0.id == scope }) {
            from = milestone.checkpoint?.base ?? run.baseCheckpoint ?? ""
            to = milestone.checkpoint?.head ?? run.headCheckpoint ?? ""
        } else {
            from = run.baseCheckpoint ?? ""
            to = run.headCheckpoint ?? ""
        }
        let round = run.reviews.filter { $0.milestoneID == scope }.count + 1
        run.reviews.append(ReviewRound(milestoneID: scope, round: round, sessionID: sessionID, fromCheckpoint: from, toCheckpoint: to))
    }

    mutating func reviewerReply(_ id: UUID, _ reply: TurnReply) {
        guard let index = run.reviews.lastIndex(where: { $0.sessionID == id }), run.reviews[index].verdict == nil else { return }
        switch reply {
        case .review(let report):
            resetRepairs(id)
            reviewReported(index, report)
        case .malformed(_, let problems):
            if !repair(id, kind: .findings, problems: problems) {
                endSession(id)
                setHold(.agentUnavailable(role: .reviewer, message: "The review could not be read: " + problems.joined(separator: " ")))
            }
        case .failed(let failure):
            endSession(id)
            guard failure != .cancelled else { return }
            setHold(.agentUnavailable(role: .reviewer, message: Self.describe(failure)))
        case .plan, .handoff, .noBlock:
            let problems = ["The reply has no `archipel-findings` block."]
            if !repair(id, kind: .findings, problems: problems) {
                endSession(id)
                setHold(.agentUnavailable(role: .reviewer, message: "The review could not be read."))
            }
        }
    }

    mutating func reviewReported(_ index: Int, _ report: ReviewReport) {
        run.reviews[index].verdict = report.verdict
        run.reviews[index].summary = report.summary
        run.reviews[index].findings = report.findings
        endSession(run.reviews[index].sessionID)
        let round = run.reviews[index]
        // Any finding at major or above needs fixing, whatever verdict the reviewer gave.
        let major = report.findings.filter { $0.severity >= .major }
        if major.isEmpty {
            acceptReview(scope: round.milestoneID)
        } else if round.round >= limits.reviewRounds {
            setHold(.reviewCapReached(milestoneID: round.milestoneID))
        } else {
            addFixTasks(major, reviewIndex: index)
            run.phase = .executing
        }
        advance()
    }

    mutating func acceptReview(scope: String?) {
        if let scope {
            run.phase = .executing
            markReviewed(scope)
        } else {
            complete()
        }
    }

    mutating func addFixTasks(_ findings: [ReviewFinding], reviewIndex: Int) {
        let round = run.reviews[reviewIndex]
        let m: Int
        if let scope = round.milestoneID, let index = milestoneIndex(scope) {
            m = index
        } else {
            let usedMilestones = Set(run.plan.milestones.map(\.id))
            var id = "final-fixes-\(round.round)"
            var n = 2
            while usedMilestones.contains(id) {
                id = "final-fixes-\(round.round)-\(n)"
                n += 1
            }
            run.plan.milestones.append(Milestone(
                id: id,
                title: "Final review fixes",
                goal: "Resolve what final review round \(round.round) found.",
                isFinalFixes: true
            ))
            m = run.plan.milestones.count - 1
        }
        let prefix = round.milestoneID.map { "\($0)-R\(round.round)" } ?? "final-R\(round.round)"
        for (k, finding) in findings.enumerated() {
            var instructions = ["Fix this review finding.", finding.title]
            if !finding.detail.isEmpty { instructions.append(finding.detail) }
            if let file = finding.file { instructions.append("Location: " + file + (finding.line.map { ":\($0)" } ?? "")) }
            let id = uniqueTaskID("\(prefix)-F\(k + 1)")
            run.plan.milestones[m].tasks.append(PlanTask(
                id: id,
                title: "Fix: " + (finding.title.isEmpty ? finding.id : finding.title),
                instructions: instructions.joined(separator: "\n\n"),
                kind: .write,
                acceptanceChecks: [finding.verify ?? "The problem in review finding \(finding.id) no longer occurs, and the project still builds and its tests pass."],
                origin: .fix(round: round.round, findingIDs: [finding.id])
            ))
            if let f = run.reviews[reviewIndex].findings.firstIndex(where: { $0.id == finding.id }) {
                run.reviews[reviewIndex].findings[f].fixTaskID = id
            }
        }
    }

    mutating func markReviewed(_ milestoneID: String) {
        guard let m = milestoneIndex(milestoneID) else { return }
        run.plan.milestones[m].isReviewed = true
        let milestone = run.plan.milestones[m]
        let hasWork = milestone.tasks.contains { $0.status == .done }
        if run.settings.autonomy == .milestoneSignOff, !milestone.isFinalFixes, hasWork {
            run.plan.milestones[m].awaitsSignOff = true
        } else {
            considerMilestoneReplan(milestoneID)
        }
    }

    mutating func signOff() {
        guard let m = run.plan.milestones.firstIndex(where: \.awaitsSignOff) else { return }
        let milestoneID = run.plan.milestones[m].id
        run.plan.milestones[m].awaitsSignOff = false
        if case .signOff = run.hold { run.hold = nil }
        considerMilestoneReplan(milestoneID)
        advance()
    }

    /// Re-plans after a milestone only when one of its handoffs reported a deviation or a concern and
    /// work remains: those are the signals the rest of the plan may be built on a wrong assumption.
    /// A milestone that went as planned costs no planner session.
    mutating func considerMilestoneReplan(_ milestoneID: String) {
        guard let m = milestoneIndex(milestoneID) else { return }
        let flagged = run.plan.milestones[m].tasks
            .filter { $0.status == .done }
            .compactMap { run.latestHandoff(for: $0.id) }
            .contains { !$0.deviations.isEmpty || !$0.concerns.isEmpty }
        let workRemains = run.plan.milestones[(m + 1)...].contains { milestone in
            !milestone.isFinalFixes && milestone.tasks.contains { !$0.status.isSettled }
        }
        guard flagged, workRemains else { return }
        if run.counters.replans >= limits.replansPerRun || run.counters.replansSinceProgress >= limits.replansWithoutProgress {
            note("The plan was not revised after \(milestoneID) because the re-plan limit was reached.")
            return
        }
        beginReplan(.milestoneFinished(milestoneID))
    }

    mutating func finalReviewOrComplete() {
        guard let head = run.headCheckpoint, head != run.baseCheckpoint else {
            complete()
            return
        }
        let planned = run.plan.milestones.filter { !$0.isFinalFixes }
        let finalRounds = run.reviews.filter { $0.milestoneID == nil }
        if finalRounds.isEmpty, planned.count == 1,
           run.reviews.last(where: { $0.milestoneID == planned[0].id })?.toCheckpoint == head {
            complete()
            return
        }
        run.phase = .finalReview
    }

    mutating func complete() {
        run.phase = .completed
        run.hold = nil
        run.finishedAt = now
    }

    // MARK: Sessions

    /// Records and starts a session. Nil when the session limit holds the run instead.
    mutating func launch(
        role: RunRole,
        taskID: String?,
        kind: TaskKind? = nil,
        resume: String? = nil,
        reopening: Bool = false
    ) -> UUID? {
        if !reopening, run.counters.sessionsStarted >= limits.sessionsPerRun {
            run.hold = .limit(.sessions)
            return nil
        }
        let id = run.sessionID(ordinal: run.agentSessions.count + 1)
        let agent = run.settings.roles[role]?.agent ?? .claude
        run.agentSessions.append(RunAgentSession(
            id: id,
            role: role,
            taskID: taskID,
            agent: agent,
            startedAt: now,
            resumedAgentSessionID: resume
        ))
        if !reopening { run.counters.sessionsStarted += 1 }
        commands.append(.startSession(SessionLaunch(
            sessionID: id,
            role: role,
            taskID: taskID,
            agent: agent,
            access: access(role: role, kind: kind),
            resumeAgentSessionID: resume
        )))
        return id
    }

    func access(role: RunRole, kind: TaskKind?) -> AccessLevel {
        if run.settings.autonomy == .askEverything { return .ask }
        switch role {
        case .planner: return .explore
        case .reviewer: return .readOnly
        case .worker: return kind == .write ? .edit : .readOnly
        }
    }

    mutating func sessionStarted(_ id: UUID, _ info: AgentSessionInfo) {
        guard let i = sessionIndex(id) else { return }
        guard run.agentSessions[i].endedAt == nil else {
            commands.append(.endSession(id))
            return
        }
        if let agentID = info.agentSessionID { run.agentSessions[i].agentSessionID = agentID }
        run.agentSessions[i].resolvedMode = info.resolvedMode
        run.agentSessions[i].resolvedModel = info.resolvedModel
        for message in info.notes { note(message) }
        let session = run.agentSessions[i]
        // An agent that could not reopen the conversation started a new one, which knows nothing.
        let reopened = session.resumedAgentSessionID != nil
            && (info.agentSessionID == nil || info.agentSessionID == session.resumedAgentSessionID)

        switch session.role {
        case .planner:
            switch run.phase {
            case .planning:
                if !reopened { send(id, .planner) }
            case .replanning(let trigger):
                send(id, .replanner(trigger))
            default:
                break
            }
        case .reviewer:
            guard let round = run.reviews.last(where: { $0.sessionID == id }) else { return }
            send(id, .reviewer(milestoneID: round.milestoneID, from: round.fromCheckpoint ?? "", to: round.toCheckpoint ?? ""))
        case .worker:
            guard let attempt = run.attempt(inSession: id) else { return }
            // A reopened blocked chat waits for the user's answer; it gets no prompt.
            guard activeAttempt(id) != nil else { return }
            if attempt.isContinuation {
                send(id, .resume(taskID: attempt.taskID, sameSession: reopened, startCheckpoint: attempt.startCheckpoint))
            } else {
                send(id, .worker(taskID: attempt.taskID))
            }
        }
    }

    mutating func send(_ id: UUID, _ prompt: PromptRequest) {
        guard let i = sessionIndex(id) else { return }
        run.agentSessions[i].awaitingReply = true
        commands.append(.sendPrompt(id, prompt))
    }

    /// Sends a repair prompt if the turn has any left. False when the cap is reached.
    mutating func repair(_ id: UUID, kind: StructuredReplyKind, problems: [String]) -> Bool {
        guard let i = sessionIndex(id), run.agentSessions[i].repairPrompts < limits.repairPromptsPerTurn else { return false }
        run.agentSessions[i].repairPrompts += 1
        send(id, .repair(kind, problems: problems))
        return true
    }

    mutating func resetRepairs(_ id: UUID) {
        if let i = sessionIndex(id) { run.agentSessions[i].repairPrompts = 0 }
    }

    mutating func endSession(_ id: UUID) {
        guard let i = sessionIndex(id), run.agentSessions[i].endedAt == nil else { return }
        run.agentSessions[i].endedAt = now
        run.agentSessions[i].awaitingReply = false
        commands.append(.endSession(id))
    }

    mutating func turnEnded(_ id: UUID, _ reply: TurnReply, byUser: Bool, cost: TurnCost?) {
        if let cost {
            run.counters.reportedCost = (run.counters.reportedCost ?? 0) + cost.amount
            if run.counters.costCurrency == nil { run.counters.costCurrency = cost.currency }
        }
        guard let i = sessionIndex(id), run.agentSessions[i].endedAt == nil else { return }
        if byUser {
            run.agentSessions[i].repairPrompts = 0
        } else {
            run.agentSessions[i].awaitingReply = false
        }
        clearStall(for: id, advancing: false)
        switch run.agentSessions[i].role {
        case .planner: plannerReply(id, reply)
        // The user steering a worker is part of its turn; only a blocked task's answer moves the run.
        case .worker: if !byUser { workerReply(id, reply) }
        case .reviewer: if !byUser { reviewerReply(id, reply) }
        }
    }

    mutating func sessionFailed(_ id: UUID, _ failure: AttemptFailure) {
        guard let i = sessionIndex(id), run.agentSessions[i].endedAt == nil else { return }
        run.agentSessions[i].awaitingReply = false
        switch run.agentSessions[i].role {
        case .planner: plannerReply(id, .failed(failure))
        case .reviewer: reviewerReply(id, .failed(failure))
        case .worker:
            if let index = activeAttempt(id) {
                attemptFailed(index, failure)
            } else {
                endSession(id)
            }
        }
        // Whatever the role did with the failure, a session that failed to start is gone.
        if let i = sessionIndex(id), run.agentSessions[i].endedAt == nil {
            endSession(id)
        }
    }

    /// A session lost while the engine waited on it fails like a crashed turn; the turn's own result,
    /// arriving after, finds the session ended and is ignored. An idle chat just closes.
    mutating func sessionEnded(_ id: UUID) {
        guard let i = sessionIndex(id), run.agentSessions[i].endedAt == nil else { return }
        let session = run.agentSessions[i]
        if session.awaitingReply || (session.role == .worker && activeAttempt(id) != nil) {
            sessionFailed(id, .processExited)
        }
        if let i = sessionIndex(id), run.agentSessions[i].endedAt == nil {
            run.agentSessions[i].endedAt = now
            run.agentSessions[i].awaitingReply = false
        }
    }

    mutating func clearStall(for id: UUID, advancing: Bool) {
        guard case .stalled(let taskID) = run.hold, let session = run.agentSession(id),
              (session.taskID ?? "") == taskID else { return }
        run.hold = nil
        if advancing { advance() }
    }

    // MARK: Holds

    /// Holds that come from a result replace nothing but the user's own pause, which would otherwise
    /// hide why the run cannot go on once they resume.
    mutating func setHold(_ hold: RunHold) {
        if run.hold == nil || run.hold == .userPaused { run.hold = hold }
    }

    mutating func clearPlannerHold() {
        switch run.hold {
        case .plannerNeedsUser, .agentUnavailable(role: .planner, _): run.hold = nil
        default: break
        }
    }

    mutating func clearTaskHold(_ taskID: String) {
        switch run.hold {
        case .checkFailed(let held) where held == taskID: run.hold = nil
        case .blocker(let held, _) where held == taskID: run.hold = nil
        default: break
        }
    }

    mutating func pause(now cancelling: Bool) {
        switch run.hold {
        case nil, .stalled?: run.hold = .userPaused
        default: break
        }
        guard cancelling else { return }
        for session in run.agentSessions where session.endedAt == nil && session.awaitingReply {
            commands.append(.cancelTurn(session.id))
        }
    }

    /// What a bare Resume does depends on the hold. Holds that ask a specific question (sign-off, a
    /// failed check, a blocker, a planner question while planning) are answered by their own action,
    /// so Resume leaves them in place and only reopens the chat the answer goes into.
    mutating func resume() {
        switch run.hold {
        case nil, .userPaused?, .stalled?:
            run.hold = nil
        case .interrupted?:
            run.hold = nil
            reissueCheckpoint()
        case .checkpointFailed?:
            run.hold = nil
            reissueCheckpoint()
        case .limit(.replansWithoutProgress)?:
            run.counters.replansSinceProgress = 0
            run.hold = nil
        case .limit?:
            // Still over the limit, the run holds again at once; the user raises it in settings first.
            run.hold = nil
        case .agentUnavailable?:
            run.hold = nil
        case .reviewCapReached(let scope)?:
            note(scope.map { "Review of \($0) accepted by the user with findings still open." }
                ?? "Final review accepted by the user with findings still open.")
            run.hold = nil
            acceptReview(scope: scope)
        case .plannerNeedsUser?:
            if isReplanning {
                // The re-plan starts over in a fresh session.
                if let open = openSession(role: .planner) { endSession(open) }
                run.hold = nil
            } else if openSession(role: .planner) == nil {
                reopenPlannerChat()
                return
            } else {
                return
            }
        case .blocker(let taskID, _)?:
            reopenBlockedChat(taskID)
            return
        case .signOff?, .checkFailed?:
            return
        }
        advance()
    }

    mutating func reopenBlockedChat(_ taskID: String) {
        guard let index = run.attempts.lastIndex(where: { $0.taskID == taskID }) else { return }
        let old = run.attempts[index].sessionID
        guard !openSession(old), let agentID = run.agentSession(old)?.agentSessionID,
              let id = launch(role: .worker, taskID: taskID, kind: run.plan.task(id: taskID)?.kind, resume: agentID, reopening: true)
        else { return }
        // The attempt goes on in the reopened chat, so the user's answer there is matched to it.
        run.attempts[index].sessionID = id
    }

    mutating func stop() {
        for session in run.agentSessions where session.endedAt == nil {
            if session.awaitingReply { commands.append(.cancelTurn(session.id)) }
            endSession(session.id)
        }
        for index in run.attempts.indices where run.attempts[index].endedAt == nil {
            run.attempts[index].failure = run.attempts[index].failure ?? .cancelled
            run.attempts[index].endedAt = now
        }
        for task in run.plan.allTasks where task.status == .running {
            setStatus(task.id, .interrupted)
        }
        run.pendingCheckpoint = nil
        run.phase = .stopped
        run.hold = nil
        run.finishedAt = now
    }

    mutating func relaunched() {
        let planningTurnInFlight = run.agentSessions.contains { $0.role == .planner && $0.endedAt == nil && $0.awaitingReply }
        let openBefore = run.agentSessions.filter { $0.endedAt == nil }
        for session in openBefore {
            if let i = sessionIndex(session.id) {
                run.agentSessions[i].endedAt = now
                run.agentSessions[i].awaitingReply = false
            }
        }
        guard run.isActive else { return }

        var inFlight = run.pendingCheckpoint != nil
        for index in run.attempts.indices where run.attempts[index].endedAt == nil && run.attempts[index].failure == nil {
            // An accepted handoff waiting for its checkpoint is not cut off; the checkpoint is asked for again.
            if run.attempts[index].handoff == nil {
                run.attempts[index].failure = .cancelled
                run.attempts[index].endedAt = now
            }
        }
        for task in run.plan.allTasks where task.status == .running {
            setStatus(task.id, .interrupted)
            inFlight = true
        }

        switch run.phase {
        case .planning:
            if planningTurnInFlight || resumablePlannerID() == nil {
                run.hold = .interrupted
            } else {
                reopenPlannerChat()
            }
            return
        case .awaitingPlanApproval:
            if planningTurnInFlight {
                run.hold = .interrupted
            } else if resumablePlannerID() != nil {
                reopenPlannerChat()
            }
            return
        case .reviewing, .finalReview:
            if openBefore.contains(where: { $0.role == .reviewer }) { inFlight = true }
        case .replanning:
            inFlight = true
        default:
            break
        }
        if inFlight || run.hold == nil {
            run.hold = .interrupted
        }
        for task in run.plan.allTasks where task.status == .blocked {
            reopenBlockedChat(task.id)
        }
    }

    // MARK: Lookups

    func sessionIndex(_ id: UUID) -> Int? {
        run.agentSessions.firstIndex { $0.id == id }
    }

    func openSession(_ id: UUID) -> Bool {
        run.agentSession(id).map { $0.endedAt == nil } ?? false
    }

    func openSession(role: RunRole) -> UUID? {
        run.agentSessions.last { $0.role == role && $0.endedAt == nil }?.id
    }

    func taskIndex(_ id: String) -> (Int, Int)? {
        for (m, milestone) in run.plan.milestones.enumerated() {
            if let t = milestone.tasks.firstIndex(where: { $0.id == id }) { return (m, t) }
        }
        return nil
    }

    func milestoneIndex(_ id: String) -> Int? {
        run.plan.milestones.firstIndex { $0.id == id }
    }

    mutating func setStatus(_ taskID: String, _ status: TaskStatus) {
        guard let (m, t) = taskIndex(taskID) else { return }
        run.plan.milestones[m].tasks[t].status = status
    }

    /// An id no task of the run has used, starting from `base`.
    func uniqueTaskID(_ base: String) -> String {
        let used = Set(run.plan.allTasks.map(\.id)).union(run.attempts.map(\.taskID))
        guard used.contains(base) else { return base }
        var n = 2
        while used.contains("\(base)\(n)") { n += 1 }
        return "\(base)\(n)"
    }

    mutating func note(_ message: String) {
        run.notes.append(RunNote(date: now, message: message))
    }

    static func excerpt(_ text: String) -> String {
        let plain = StructuredReply.strippingBlocks(from: text)
        return plain.count > 600 ? String(plain.prefix(600)) + "…" : plain
    }

    static func describe(_ failure: AttemptFailure) -> String {
        switch failure {
        case .processExited: "The agent process exited."
        case .turnFailed(let message): message.isEmpty ? "The turn failed." : message
        case .malformedOutput(let message): "The reply could not be read: \(message)"
        case .maxTokens: "The agent ran out of output tokens."
        case .refusal: "The agent refused."
        case .cancelled: "The turn was cancelled."
        case .timedOut: "The task ran past its time limit."
        case .signInRequired: "The agent needs you to sign in."
        }
    }
}
