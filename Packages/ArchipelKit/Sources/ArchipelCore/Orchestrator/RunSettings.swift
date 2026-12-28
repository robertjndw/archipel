import Foundation

public enum RunRole: String, LenientEnum, Hashable {
    case planner
    case worker
    case reviewer

    /// The role with the least reach: a reviewer only reads.
    public static var fallback: RunRole { .reviewer }
}

public enum RunAutonomy: String, LenientEnum {
    case handsOff
    case milestoneSignOff
    case askEverything

    /// Unknown wording gets the most supervision, never less than the user asked for.
    public static var fallback: RunAutonomy { .askEverything }
}

public enum RunEffort: String, LenientEnum, Comparable {
    case economy
    case balanced
    case thorough

    public static var fallback: RunEffort { .balanced }

    private var rank: Int {
        switch self {
        case .economy: 0
        case .balanced: 1
        case .thorough: 2
        }
    }

    public static func < (lhs: RunEffort, rhs: RunEffort) -> Bool { lhs.rank < rhs.rank }
}

public enum CheckpointMode: String, LenientEnum {
    case snapshots
    case commits

    /// Snapshots never touch the user's branch history.
    public static var fallback: CheckpointMode { .snapshots }
}

public struct RoleAssignment: Codable, Equatable, Hashable, Sendable {
    public var agent: AgentKind
    public var model: String?
    /// Nil means the run's effort decides.
    public var thoughtLevel: String?

    public init(agent: AgentKind, model: String? = nil, thoughtLevel: String? = nil) {
        self.agent = agent
        self.model = model
        self.thoughtLevel = thoughtLevel
    }
}

public struct RunSettings: Codable, Equatable, Sendable {
    public var autonomy: RunAutonomy
    public var requiresPlanApproval: Bool
    public var roles: [RunRole: RoleAssignment]
    public var effort: RunEffort
    public var checkpointMode: CheckpointMode
    public var limits: RunLimits

    public init(
        autonomy: RunAutonomy = .milestoneSignOff,
        requiresPlanApproval: Bool = true,
        roles: [RunRole: RoleAssignment] = [:],
        effort: RunEffort = .balanced,
        checkpointMode: CheckpointMode = .snapshots,
        limits: RunLimits? = nil
    ) {
        self.autonomy = autonomy
        self.requiresPlanApproval = requiresPlanApproval
        self.roles = roles
        self.effort = effort
        self.checkpointMode = checkpointMode
        self.limits = limits ?? .defaults(for: effort)
    }

    private enum CodingKeys: String, CodingKey {
        case autonomy, requiresPlanApproval, roles, effort, checkpointMode, limits
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        autonomy = try c.decodeIfPresent(RunAutonomy.self, forKey: .autonomy) ?? .milestoneSignOff
        requiresPlanApproval = try c.decodeIfPresent(Bool.self, forKey: .requiresPlanApproval) ?? true
        effort = try c.decodeIfPresent(RunEffort.self, forKey: .effort) ?? .balanced
        checkpointMode = try c.decodeIfPresent(CheckpointMode.self, forKey: .checkpointMode) ?? .snapshots
        limits = try c.decodeIfPresent(RunLimits.self, forKey: .limits) ?? .defaults(for: effort)
        // Keyed by the raw role name here because Codable writes a dictionary with a non-String key
        // as a flat array of alternating keys and values. A role name this build does not know is
        // skipped: decoding it as the fallback role would overwrite that role's real assignment.
        let raw = try c.decodeIfPresent([String: RoleAssignment].self, forKey: .roles) ?? [:]
        roles = Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in
            RunRole(rawValue: key).map { ($0, value) }
        })
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(autonomy, forKey: .autonomy)
        try c.encode(requiresPlanApproval, forKey: .requiresPlanApproval)
        try c.encode(Dictionary(uniqueKeysWithValues: roles.map { ($0.key.rawValue, $0.value) }), forKey: .roles)
        try c.encode(effort, forKey: .effort)
        try c.encode(checkpointMode, forKey: .checkpointMode)
        try c.encode(limits, forKey: .limits)
    }
}

public struct RunLimits: Codable, Equatable, Hashable, Sendable {
    public var attemptsPerTask: Int
    public var repairPromptsPerTurn: Int
    public var reviewRounds: Int
    public var replansWithoutProgress: Int
    public var replansPerRun: Int
    public var tasksPerPlan: Int
    public var sessionsPerRun: Int
    public var parallelReaders: Int
    public var stallSeconds: Int
    public var taskSeconds: Int
    /// How long an agent may take to start a session before the start counts as failed.
    public var sessionStartSeconds: Int
    /// How long recording a checkpoint may take before it counts as failed.
    public var checkpointSeconds: Int

    public init(
        attemptsPerTask: Int = 2,
        repairPromptsPerTurn: Int = 2,
        reviewRounds: Int = 2,
        replansWithoutProgress: Int = 2,
        replansPerRun: Int = 10,
        tasksPerPlan: Int = 60,
        sessionsPerRun: Int = 80,
        parallelReaders: Int = 3,
        stallSeconds: Int = 900,
        taskSeconds: Int = 3600,
        sessionStartSeconds: Int = 120,
        checkpointSeconds: Int = 120
    ) {
        self.attemptsPerTask = attemptsPerTask
        self.repairPromptsPerTurn = repairPromptsPerTurn
        self.reviewRounds = reviewRounds
        self.replansWithoutProgress = replansWithoutProgress
        self.replansPerRun = replansPerRun
        self.tasksPerPlan = tasksPerPlan
        self.sessionsPerRun = sessionsPerRun
        self.parallelReaders = parallelReaders
        self.stallSeconds = stallSeconds
        self.taskSeconds = taskSeconds
        self.sessionStartSeconds = sessionStartSeconds
        self.checkpointSeconds = checkpointSeconds
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RunLimits()
        attemptsPerTask = try c.decodeIfPresent(Int.self, forKey: .attemptsPerTask) ?? d.attemptsPerTask
        repairPromptsPerTurn = try c.decodeIfPresent(Int.self, forKey: .repairPromptsPerTurn) ?? d.repairPromptsPerTurn
        reviewRounds = try c.decodeIfPresent(Int.self, forKey: .reviewRounds) ?? d.reviewRounds
        replansWithoutProgress = try c.decodeIfPresent(Int.self, forKey: .replansWithoutProgress) ?? d.replansWithoutProgress
        replansPerRun = try c.decodeIfPresent(Int.self, forKey: .replansPerRun) ?? d.replansPerRun
        tasksPerPlan = try c.decodeIfPresent(Int.self, forKey: .tasksPerPlan) ?? d.tasksPerPlan
        sessionsPerRun = try c.decodeIfPresent(Int.self, forKey: .sessionsPerRun) ?? d.sessionsPerRun
        parallelReaders = try c.decodeIfPresent(Int.self, forKey: .parallelReaders) ?? d.parallelReaders
        stallSeconds = try c.decodeIfPresent(Int.self, forKey: .stallSeconds) ?? d.stallSeconds
        taskSeconds = try c.decodeIfPresent(Int.self, forKey: .taskSeconds) ?? d.taskSeconds
        sessionStartSeconds = try c.decodeIfPresent(Int.self, forKey: .sessionStartSeconds) ?? d.sessionStartSeconds
        checkpointSeconds = try c.decodeIfPresent(Int.self, forKey: .checkpointSeconds) ?? d.checkpointSeconds
    }

    public static func defaults(for effort: RunEffort) -> RunLimits {
        var limits = RunLimits()
        switch effort {
        // Never one: what the first round finds would then stop the run before anything was fixed.
        case .economy: limits.reviewRounds = 2
        case .balanced: limits.reviewRounds = 2
        case .thorough: limits.reviewRounds = 3
        }
        return limits
    }
}
