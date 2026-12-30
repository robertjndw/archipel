import Foundation

/// Where a run is in its life. Encoded as `{"kind": ..., ...fields}`.
public enum RunPhase: Codable, Equatable, Hashable, Sendable {
    case planning
    case awaitingPlanApproval
    case executing
    case reviewing(milestoneID: String)
    case replanning(ReplanTrigger)
    case finalReview
    case completed
    case stopped

    private enum CodingKeys: String, CodingKey { case kind, milestoneID, trigger }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "planning": self = .planning
        case "awaitingPlanApproval": self = .awaitingPlanApproval
        case "executing": self = .executing
        case "reviewing": self = .reviewing(milestoneID: try c.decode(String.self, forKey: .milestoneID))
        case "replanning":
            self = .replanning(try c.decodeIfPresent(ReplanTrigger.self, forKey: .trigger) ?? .userRequested)
        case "finalReview": self = .finalReview
        case "completed": self = .completed
        // A phase this build cannot interpret must not start agents. Stopped is inert and keeps the
        // run's history readable; the file is never rewritten by a build that cannot read it anyway.
        default: self = .stopped
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .planning: try c.encode("planning", forKey: .kind)
        case .awaitingPlanApproval: try c.encode("awaitingPlanApproval", forKey: .kind)
        case .executing: try c.encode("executing", forKey: .kind)
        case .reviewing(let milestoneID):
            try c.encode("reviewing", forKey: .kind)
            try c.encode(milestoneID, forKey: .milestoneID)
        case .replanning(let trigger):
            try c.encode("replanning", forKey: .kind)
            try c.encode(trigger, forKey: .trigger)
        case .finalReview: try c.encode("finalReview", forKey: .kind)
        case .completed: try c.encode("completed", forKey: .kind)
        case .stopped: try c.encode("stopped", forKey: .kind)
        }
    }
}

/// What made the planner get called again. Encoded as `{"kind": ..., "id": ...}`.
public enum ReplanTrigger: Codable, Equatable, Hashable, Sendable {
    case milestoneFinished(String)
    case taskFailed(String)
    case taskBlocked(String)
    case userRequested
    /// The user said in their own words what should change.
    case changesRequested(String)

    private enum CodingKeys: String, CodingKey { case kind, id, message }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        let id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        switch kind {
        case "milestoneFinished": self = .milestoneFinished(id)
        case "taskFailed": self = .taskFailed(id)
        case "taskBlocked": self = .taskBlocked(id)
        case "changesRequested": self = .changesRequested(try c.decodeIfPresent(String.self, forKey: .message) ?? "")
        // The one trigger that names nothing: the planner just reviews the whole plan.
        default: self = .userRequested
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .milestoneFinished(let id):
            try c.encode("milestoneFinished", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .taskFailed(let id):
            try c.encode("taskFailed", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .taskBlocked(let id):
            try c.encode("taskBlocked", forKey: .kind)
            try c.encode(id, forKey: .id)
        case .userRequested:
            try c.encode("userRequested", forKey: .kind)
        case .changesRequested(let message):
            try c.encode("changesRequested", forKey: .kind)
            try c.encode(message, forKey: .message)
        }
    }
}

/// Why a run is not advancing. A run with no hold is advancing.
/// Encoded as `{"kind": ..., ...fields}`.
public enum RunHold: Codable, Equatable, Hashable, Sendable {
    case userPaused
    /// The app quit while the run was going.
    case interrupted
    case blocker(taskID: String, question: String)
    case signOff(milestoneID: String)
    case stalled(taskID: String)
    case limit(RunLimitKind)
    case reviewCapReached(milestoneID: String?)
    case checkFailed(taskID: String)
    case checkpointFailed(taskID: String, message: String)
    case agentUnavailable(role: RunRole, message: String)
    case plannerNeedsUser(question: String)
    /// The worktree is on another branch than the one the run works on. `current` is empty when it is on none.
    case branchChanged(expected: String, current: String)

    private enum CodingKeys: String, CodingKey { case kind, taskID, question, milestoneID, limit, message, role, expected, current }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) throws -> String { try c.decodeIfPresent(String.self, forKey: key) ?? "" }
        switch try c.decode(String.self, forKey: .kind) {
        case "userPaused": self = .userPaused
        case "interrupted": self = .interrupted
        case "blocker": self = .blocker(taskID: try string(.taskID), question: try string(.question))
        case "signOff": self = .signOff(milestoneID: try string(.milestoneID))
        case "stalled": self = .stalled(taskID: try string(.taskID))
        case "limit": self = .limit(try c.decodeIfPresent(RunLimitKind.self, forKey: .limit) ?? .sessions)
        case "reviewCapReached": self = .reviewCapReached(milestoneID: try c.decodeIfPresent(String.self, forKey: .milestoneID))
        case "checkFailed": self = .checkFailed(taskID: try string(.taskID))
        case "checkpointFailed": self = .checkpointFailed(taskID: try string(.taskID), message: try string(.message))
        case "agentUnavailable":
            self = .agentUnavailable(
                role: try c.decodeIfPresent(RunRole.self, forKey: .role) ?? .worker,
                message: try string(.message)
            )
        case "plannerNeedsUser": self = .plannerNeedsUser(question: try string(.question))
        case "branchChanged": self = .branchChanged(expected: try string(.expected), current: try string(.current))
        // Never nil: a hold from a newer build means something stopped the run, and dropping it
        // would let this build resume past it. The user's pause is the one hold they can lift
        // without any context.
        default: self = .userPaused
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .userPaused: try c.encode("userPaused", forKey: .kind)
        case .interrupted: try c.encode("interrupted", forKey: .kind)
        case .blocker(let taskID, let question):
            try c.encode("blocker", forKey: .kind)
            try c.encode(taskID, forKey: .taskID)
            try c.encode(question, forKey: .question)
        case .signOff(let milestoneID):
            try c.encode("signOff", forKey: .kind)
            try c.encode(milestoneID, forKey: .milestoneID)
        case .stalled(let taskID):
            try c.encode("stalled", forKey: .kind)
            try c.encode(taskID, forKey: .taskID)
        case .limit(let limit):
            try c.encode("limit", forKey: .kind)
            try c.encode(limit, forKey: .limit)
        case .reviewCapReached(let milestoneID):
            try c.encode("reviewCapReached", forKey: .kind)
            try c.encodeIfPresent(milestoneID, forKey: .milestoneID)
        case .checkFailed(let taskID):
            try c.encode("checkFailed", forKey: .kind)
            try c.encode(taskID, forKey: .taskID)
        case .checkpointFailed(let taskID, let message):
            try c.encode("checkpointFailed", forKey: .kind)
            try c.encode(taskID, forKey: .taskID)
            try c.encode(message, forKey: .message)
        case .agentUnavailable(let role, let message):
            try c.encode("agentUnavailable", forKey: .kind)
            try c.encode(role, forKey: .role)
            try c.encode(message, forKey: .message)
        case .plannerNeedsUser(let question):
            try c.encode("plannerNeedsUser", forKey: .kind)
            try c.encode(question, forKey: .question)
        case .branchChanged(let expected, let current):
            try c.encode("branchChanged", forKey: .kind)
            try c.encode(expected, forKey: .expected)
            try c.encode(current, forKey: .current)
        }
    }
}

public enum RunLimitKind: String, LenientEnum {
    case sessions
    case replans
    case replansWithoutProgress
    case tasks

    /// Any limit holds the run the same way; which one only changes the wording shown.
    public static var fallback: RunLimitKind { .sessions }
}

public struct PlanRevisionNote: Codable, Equatable, Hashable, Sendable {
    public var revision: Int
    public var date: Date
    public var trigger: ReplanTrigger
    public var rationale: String
    public var addedTaskIDs: [String]
    public var droppedTaskIDs: [String]
    public var changedTaskIDs: [String]

    public init(
        revision: Int,
        date: Date = Date(),
        trigger: ReplanTrigger = .userRequested,
        rationale: String = "",
        addedTaskIDs: [String] = [],
        droppedTaskIDs: [String] = [],
        changedTaskIDs: [String] = []
    ) {
        self.revision = revision
        self.date = date
        self.trigger = trigger
        self.rationale = rationale
        self.addedTaskIDs = addedTaskIDs
        self.droppedTaskIDs = droppedTaskIDs
        self.changedTaskIDs = changedTaskIDs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        revision = try c.decode(Int.self, forKey: .revision)
        date = try c.decode(Date.self, forKey: .date)
        trigger = try c.decodeIfPresent(ReplanTrigger.self, forKey: .trigger) ?? .userRequested
        rationale = try c.decodeIfPresent(String.self, forKey: .rationale) ?? ""
        addedTaskIDs = try c.decodeArray(String.self, forKey: .addedTaskIDs)
        droppedTaskIDs = try c.decodeArray(String.self, forKey: .droppedTaskIDs)
        changedTaskIDs = try c.decodeArray(String.self, forKey: .changedTaskIDs)
    }
}

public struct RunAgentSession: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var role: RunRole
    public var taskID: String?
    public var agent: AgentKind
    public var agentSessionID: String?
    public var resolvedModel: String?
    public var resolvedMode: String?
    public var startedAt: Date
    public var endedAt: Date?
    /// The agent session this one was asked to reopen, so the engine knows not to send a first prompt.
    public var resumedAgentSessionID: String?
    /// Repair prompts sent since the last turn that was not a repair.
    public var repairPrompts: Int
    /// The engine asked for one of its own prompts to be sent and its reply has not arrived. Turns
    /// the user types into the chat never set it; the chat's own state shows those.
    public var awaitingReply: Bool
    /// The runtime reported the session started. A second report is ignored.
    public var isReady: Bool
    /// A prompt the run owes this session but held back while paused or interrupted; it is sent on
    /// the next advance.
    public var heldPrompt: PromptRequest?
    /// Replies processed from this session, the engine's turns and the user's alike.
    public var repliesReceived: Int

    public init(
        id: UUID = UUID(),
        role: RunRole,
        taskID: String? = nil,
        agent: AgentKind,
        agentSessionID: String? = nil,
        resolvedModel: String? = nil,
        resolvedMode: String? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        resumedAgentSessionID: String? = nil,
        repairPrompts: Int = 0,
        awaitingReply: Bool = false,
        isReady: Bool = false,
        heldPrompt: PromptRequest? = nil,
        repliesReceived: Int = 0
    ) {
        self.id = id
        self.role = role
        self.taskID = taskID
        self.agent = agent
        self.agentSessionID = agentSessionID
        self.resolvedModel = resolvedModel
        self.resolvedMode = resolvedMode
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.resumedAgentSessionID = resumedAgentSessionID
        self.repairPrompts = repairPrompts
        self.awaitingReply = awaitingReply
        self.isReady = isReady
        self.heldPrompt = heldPrompt
        self.repliesReceived = repliesReceived
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        role = try c.decodeIfPresent(RunRole.self, forKey: .role) ?? .worker
        taskID = try c.decodeIfPresent(String.self, forKey: .taskID)
        agent = try c.decode(AgentKind.self, forKey: .agent)
        agentSessionID = try c.decodeIfPresent(String.self, forKey: .agentSessionID)
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel)
        resolvedMode = try c.decodeIfPresent(String.self, forKey: .resolvedMode)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        resumedAgentSessionID = try c.decodeIfPresent(String.self, forKey: .resumedAgentSessionID)
        repairPrompts = try c.decodeIfPresent(Int.self, forKey: .repairPrompts) ?? 0
        awaitingReply = try c.decodeIfPresent(Bool.self, forKey: .awaitingReply) ?? false
        isReady = try c.decodeIfPresent(Bool.self, forKey: .isReady) ?? false
        // A prompt this build cannot read is dropped: the session is ended at the next relaunch anyway.
        heldPrompt = try? c.decodeIfPresent(PromptRequest.self, forKey: .heldPrompt)
        repliesReceived = try c.decodeIfPresent(Int.self, forKey: .repliesReceived) ?? 0
    }
}

public struct RunCounters: Codable, Equatable, Hashable, Sendable {
    public var sessionsStarted: Int
    public var replans: Int
    public var replansSinceProgress: Int
    public var reportedCost: Double?
    public var costCurrency: String?
    /// Tasks recorded as commits. A run can go over to snapshots after its first ones.
    /// Nil while there is none.
    public var commits: Int?

    public init(
        sessionsStarted: Int = 0,
        replans: Int = 0,
        replansSinceProgress: Int = 0,
        reportedCost: Double? = nil,
        costCurrency: String? = nil,
        commits: Int? = nil
    ) {
        self.sessionsStarted = sessionsStarted
        self.replans = replans
        self.replansSinceProgress = replansSinceProgress
        self.reportedCost = reportedCost
        self.costCurrency = costCurrency
        self.commits = commits
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionsStarted = try c.decodeIfPresent(Int.self, forKey: .sessionsStarted) ?? 0
        replans = try c.decodeIfPresent(Int.self, forKey: .replans) ?? 0
        replansSinceProgress = try c.decodeIfPresent(Int.self, forKey: .replansSinceProgress) ?? 0
        reportedCost = try c.decodeIfPresent(Double.self, forKey: .reportedCost)
        costCurrency = try c.decodeIfPresent(String.self, forKey: .costCurrency)
        commits = try c.decodeIfPresent(Int.self, forKey: .commits)
    }
}

public struct RunNote: Codable, Equatable, Hashable, Sendable {
    public var date: Date
    public var message: String
    /// The task the note is about, nil for one about the run.
    public var taskID: String?

    public init(date: Date = Date(), message: String, taskID: String? = nil) {
        self.date = date
        self.message = message
        self.taskID = taskID
    }
}
