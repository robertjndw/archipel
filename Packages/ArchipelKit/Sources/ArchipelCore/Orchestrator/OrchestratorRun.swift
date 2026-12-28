import Foundation

/// One orchestrated run: the goal, the plan, and everything that happened while executing it.
///
/// Plain values only. The reducer that moves a run between phases lives elsewhere, so this type
/// stays something a view can read and a test can build without any setup.
public struct OrchestratorRun: Codable, Equatable, Identifiable, Sendable {
    /// The newest version this build reads.
    public static let currentFormatVersion = 2
    /// Written for a run on another machine, whose folder builds before it would look for on this Mac.
    public static let remoteFormatVersion = 2
    /// What every other run is written as, so that older builds can still read it.
    public static let baseFormatVersion = 1

    public var formatVersion: Int
    public var id: UUID
    /// Nil until the user renames the run; `displayTitle` then derives one from the goal.
    public var title: String?
    public var goal: String
    public var settings: RunSettings
    public var phase: RunPhase
    /// Nil means the run is advancing.
    public var hold: RunHold?
    /// Empty until the planner proposes one.
    public var plan: Plan
    /// The planner's latest proposal, untouched, so edits made during approval can be reverted.
    public var proposedPlan: Plan?
    public var planRevision: Int
    public var revisions: [PlanRevisionNote]
    public var attempts: [TaskAttempt]
    public var reviews: [ReviewRound]
    public var agentSessions: [RunAgentSession]
    public var baseCheckpoint: String?
    public var counters: RunCounters
    public var notes: [RunNote]
    public var createdAt: Date
    public var finishedAt: Date?
    /// Why the last approval was refused, for the approval view. Cleared by the next edit or approval.
    public var planProblems: [String]
    /// The user changed the draft during approval, so a newer proposal must not overwrite it.
    public var draftEdited: Bool
    /// A proposal arrived after the user edited the draft; the UI offers to replace the edits or keep them.
    public var newerProposalAvailable: Bool
    /// A checkpoint the engine asked for and has not had back. Nothing else starts until it arrives,
    /// and it survives a relaunch so the request can be made again.
    public var pendingCheckpoint: PendingCheckpoint?
    /// The folder the run works in. Kept with the run so that what it left there, its snapshot
    /// refs, can be removed once the run itself is, when no tab says where that was any more.
    public var workspaceRoot: URL?
    /// The branch the run started on. Nil before its base checkpoint, for a worktree that was on no
    /// branch, and for a run from before this was kept; such a run is not held to any.
    public var branch: String?

    public init(
        formatVersion: Int = OrchestratorRun.baseFormatVersion,
        id: UUID = UUID(),
        title: String? = nil,
        goal: String,
        settings: RunSettings = RunSettings(),
        phase: RunPhase = .planning,
        hold: RunHold? = nil,
        plan: Plan = Plan(),
        proposedPlan: Plan? = nil,
        planRevision: Int = 0,
        revisions: [PlanRevisionNote] = [],
        attempts: [TaskAttempt] = [],
        reviews: [ReviewRound] = [],
        agentSessions: [RunAgentSession] = [],
        baseCheckpoint: String? = nil,
        counters: RunCounters = RunCounters(),
        notes: [RunNote] = [],
        createdAt: Date = Date(),
        finishedAt: Date? = nil,
        planProblems: [String] = [],
        draftEdited: Bool = false,
        newerProposalAvailable: Bool = false,
        pendingCheckpoint: PendingCheckpoint? = nil,
        workspaceRoot: URL? = nil,
        branch: String? = nil
    ) {
        self.formatVersion = formatVersion
        self.id = id
        self.title = title
        self.goal = goal
        self.settings = settings
        self.phase = phase
        self.hold = hold
        self.plan = plan
        self.proposedPlan = proposedPlan
        self.planRevision = planRevision
        self.revisions = revisions
        self.attempts = attempts
        self.reviews = reviews
        self.agentSessions = agentSessions
        self.baseCheckpoint = baseCheckpoint
        self.counters = counters
        self.notes = notes
        self.createdAt = createdAt
        self.finishedAt = finishedAt
        self.planProblems = planProblems
        self.draftEdited = draftEdited
        self.newerProposalAvailable = newerProposalAvailable
        self.pendingCheckpoint = pendingCheckpoint
        self.workspaceRoot = workspaceRoot
        self.branch = branch
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion) ?? Self.baseFormatVersion
        id = try c.decode(UUID.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? ""
        settings = try c.decodeIfPresent(RunSettings.self, forKey: .settings) ?? RunSettings()
        phase = try c.decodeIfPresent(RunPhase.self, forKey: .phase) ?? .stopped
        hold = try c.decodeIfPresent(RunHold.self, forKey: .hold)
        plan = try c.decodeIfPresent(Plan.self, forKey: .plan) ?? Plan()
        proposedPlan = try c.decodeIfPresent(Plan.self, forKey: .proposedPlan)
        planRevision = try c.decodeIfPresent(Int.self, forKey: .planRevision) ?? 0
        revisions = try c.decodeArray(PlanRevisionNote.self, forKey: .revisions)
        attempts = try c.decodeArray(TaskAttempt.self, forKey: .attempts)
        reviews = try c.decodeArray(ReviewRound.self, forKey: .reviews)
        agentSessions = try c.decodeArray(RunAgentSession.self, forKey: .agentSessions)
        baseCheckpoint = try c.decodeIfPresent(String.self, forKey: .baseCheckpoint)
        counters = try c.decodeIfPresent(RunCounters.self, forKey: .counters) ?? RunCounters()
        notes = try c.decodeArray(RunNote.self, forKey: .notes)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        finishedAt = try c.decodeIfPresent(Date.self, forKey: .finishedAt)
        planProblems = try c.decodeArray(String.self, forKey: .planProblems)
        draftEdited = try c.decodeIfPresent(Bool.self, forKey: .draftEdited) ?? false
        newerProposalAvailable = try c.decodeIfPresent(Bool.self, forKey: .newerProposalAvailable) ?? false
        pendingCheckpoint = try c.decodeIfPresent(PendingCheckpoint.self, forKey: .pendingCheckpoint)
        workspaceRoot = try c.decodeIfPresent(URL.self, forKey: .workspaceRoot)
        branch = try c.decodeIfPresent(String.self, forKey: .branch)
    }

    private static let maxTitleLength = 60

    public var displayTitle: String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        let firstLine = goal
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let firstLine else { return String(localized: "New Run") }
        guard firstLine.count > Self.maxTitleLength else { return firstLine }
        return firstLine.prefix(Self.maxTitleLength).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// Dropped tasks are out of the plan, so they count toward neither side.
    public var progress: (done: Int, total: Int) {
        let live = plan.allTasks.filter { $0.status != .dropped }
        return (live.filter { $0.status == .done }.count, live.count)
    }

    /// True from the planner's first prompt until the run completes or is stopped, including while held.
    public var isActive: Bool {
        switch phase {
        case .completed, .stopped: false
        default: true
        }
    }

    /// The conversations of `agent` the run may still go back to: the planner's, and those of tasks and
    /// reviews that could be taken up again. None once it is over.
    public func conversationsInUse(by agent: AgentKind) -> Set<String> {
        isActive ? Set(agentSessions.lazy.filter { $0.agent == agent }.compactMap(\.agentSessionID)) : []
    }

    /// When the first agent went to work. `createdAt` is when the empty tab was opened.
    public var startedAt: Date {
        agentSessions.map(\.startedAt).min() ?? createdAt
    }

    /// The user paused, and a turn that was under way still goes on to its end.
    public var isPausing: Bool {
        hold == .userPaused && agentSessions.contains { $0.endedAt == nil && $0.awaitingReply }
    }

    /// Whether the planner can be asked for a revision now: the plan executes and nothing is at work on it.
    public var canRevisePlan: Bool {
        phase == .executing && RunScheduler.runningTaskIDs(plan).isEmpty && pendingCheckpoint == nil
    }

    /// Whether a worker can be sent back to a task that git refused to commit.
    public var canFixCheckpoint: Bool {
        guard case .checkpointFailed(let taskID, _) = hold, settings.checkpointMode == .commits,
              pendingCheckpoint?.taskID == taskID, let task = plan.task(id: taskID)
        else { return false }
        return task.status != .dropped && attempts.contains { $0.taskID == taskID }
    }

    /// Write tasks a revision dropped after an agent had worked on them. What that agent changed is
    /// still in the worktree, though no task says so.
    public var droppedTasksThatRan: [PlanTask] {
        plan.allTasks.filter { task in
            task.status == .dropped && task.kind == .write && attempts.contains { $0.taskID == task.id && ranAgent($0) }
        }
    }

    func ranAgent(_ attempt: TaskAttempt) -> Bool {
        agentSession(attempt.sessionID)?.isReady == true
    }

    public func attempts(for taskID: String) -> [TaskAttempt] {
        attempts.filter { $0.taskID == taskID }
    }

    /// The newest handoff the task produced, which skips later attempts that failed without one.
    public func latestHandoff(for taskID: String) -> Handoff? {
        attempts(for: taskID).last { $0.handoff != nil }?.handoff
    }
}

/// A checkpoint requested from the workspace. `taskID` is nil for the run's base checkpoint.
public struct PendingCheckpoint: Codable, Equatable, Hashable, Sendable {
    public var taskID: String?
    public var index: Int
    public var message: String
    /// The request is out and its answer still due. False after a failure or a relaunch, which is
    /// what makes the next advance ask again instead of waiting for an answer that will not come.
    public var isRequested: Bool

    public init(taskID: String?, index: Int, message: String, isRequested: Bool = true) {
        self.taskID = taskID
        self.index = index
        self.message = message
        self.isRequested = isRequested
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskID = try c.decodeIfPresent(String.self, forKey: .taskID)
        index = try c.decodeIfPresent(Int.self, forKey: .index) ?? 0
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        isRequested = try c.decodeIfPresent(Bool.self, forKey: .isRequested) ?? false
    }
}
