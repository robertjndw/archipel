import Foundation

/// What the planner proposed and the user approved: milestones that each hold tasks. The plan is the
/// only part of a run the user edits, and task IDs stay stable across re-plans so attempts, findings
/// and notes keep pointing at the right task.
public struct Plan: Codable, Equatable, Sendable {
    public var summary: String
    /// Constraints and answers that later sessions need, since each task runs in a fresh session.
    public var context: String
    public var milestones: [Milestone]

    public init(summary: String = "", context: String = "", milestones: [Milestone] = []) {
        self.summary = summary
        self.context = context
        self.milestones = milestones
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        context = try c.decodeIfPresent(String.self, forKey: .context) ?? ""
        milestones = try c.decodeArray(Milestone.self, forKey: .milestones)
    }

    public var allTasks: [PlanTask] { milestones.flatMap(\.tasks) }

    public var isEmpty: Bool { milestones.allSatisfy { $0.tasks.isEmpty } }

    public func task(id: String) -> PlanTask? {
        allTasks.first { $0.id == id }
    }

    public func milestone(containing taskID: String) -> Milestone? {
        milestones.first { $0.tasks.contains { $0.id == taskID } }
    }
}

public struct Milestone: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var goal: String
    public var tasks: [PlanTask]
    public var checkpoint: MilestoneCheckpoint?
    public var isReviewed: Bool
    /// Reviewed under milestone sign-off and waiting for the user; the run holds until it is cleared.
    public var awaitsSignOff: Bool
    /// Added by the engine for the final review's fix tasks. The final review covers it, so it gets
    /// no milestone review and no sign-off of its own.
    public var isFinalFixes: Bool

    public init(
        id: String,
        title: String = "",
        goal: String = "",
        tasks: [PlanTask] = [],
        checkpoint: MilestoneCheckpoint? = nil,
        isReviewed: Bool = false,
        awaitsSignOff: Bool = false,
        isFinalFixes: Bool = false
    ) {
        self.id = id
        self.title = title
        self.goal = goal
        self.tasks = tasks
        self.checkpoint = checkpoint
        self.isReviewed = isReviewed
        self.awaitsSignOff = awaitsSignOff
        self.isFinalFixes = isFinalFixes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        goal = try c.decodeIfPresent(String.self, forKey: .goal) ?? ""
        tasks = try c.decodeArray(PlanTask.self, forKey: .tasks)
        checkpoint = try c.decodeIfPresent(MilestoneCheckpoint.self, forKey: .checkpoint)
        isReviewed = try c.decodeIfPresent(Bool.self, forKey: .isReviewed) ?? false
        awaitsSignOff = try c.decodeIfPresent(Bool.self, forKey: .awaitsSignOff) ?? false
        isFinalFixes = try c.decodeIfPresent(Bool.self, forKey: .isFinalFixes) ?? false
    }
}

/// The checkpoints a milestone's review diffs between.
public struct MilestoneCheckpoint: Codable, Equatable, Hashable, Sendable {
    public var base: String
    /// Nil until the milestone's last task has finished.
    public var head: String?

    public init(base: String, head: String? = nil) {
        self.base = base
        self.head = head
    }
}

public struct PlanTask: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// Assigned by the planner, such as "T3".
    public var id: String
    public var title: String
    public var instructions: String
    public var kind: TaskKind
    public var dependsOn: [String]
    public var acceptanceChecks: [String]
    public var status: TaskStatus
    public var origin: TaskOrigin

    public init(
        id: String,
        title: String = "",
        instructions: String = "",
        kind: TaskKind = .write,
        dependsOn: [String] = [],
        acceptanceChecks: [String] = [],
        status: TaskStatus = .pending,
        origin: TaskOrigin = .plan
    ) {
        self.id = id
        self.title = title
        self.instructions = instructions
        self.kind = kind
        self.dependsOn = dependsOn
        self.acceptanceChecks = acceptanceChecks
        self.status = status
        self.origin = origin
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
        kind = try c.decodeIfPresent(TaskKind.self, forKey: .kind) ?? .write
        dependsOn = try c.decodeArray(String.self, forKey: .dependsOn)
        acceptanceChecks = try c.decodeArray(String.self, forKey: .acceptanceChecks)
        status = try c.decodeIfPresent(TaskStatus.self, forKey: .status) ?? .pending
        origin = try c.decodeIfPresent(TaskOrigin.self, forKey: .origin) ?? .plan
    }
}

public enum TaskKind: String, LenientEnum {
    case write
    case readOnly

    /// A task from a newer build that this one cannot classify must not be allowed to edit files.
    public static var fallback: TaskKind { .readOnly }
}

public enum TaskStatus: String, LenientEnum {
    case pending
    case running
    case interrupted
    case done
    case failed
    case blocked
    case dropped

    /// Not `pending` or `interrupted`, which would make the engine run it again, and not `done`,
    /// which would let dependents start on work that may not exist. Blocked waits for the user.
    public static var fallback: TaskStatus { .blocked }
}

/// Where a task came from. Encoded as `{"kind": ..., ...fields}`.
public enum TaskOrigin: Codable, Equatable, Hashable, Sendable {
    case plan
    case fix(round: Int, findingIDs: [String])
    case user

    private enum CodingKeys: String, CodingKey { case kind, round, findingIDs }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "plan": self = .plan
        case "fix":
            self = .fix(
                round: try c.decodeIfPresent(Int.self, forKey: .round) ?? 0,
                findingIDs: try c.decodeArray(String.self, forKey: .findingIDs)
            )
        // An origin from a newer build is treated as user-made: it carries no review round or
        // finding links that the engine would act on.
        default: self = .user
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .plan:
            try c.encode("plan", forKey: .kind)
        case .fix(let round, let findingIDs):
            try c.encode("fix", forKey: .kind)
            try c.encode(round, forKey: .round)
            try c.encode(findingIDs, forKey: .findingIDs)
        case .user:
            try c.encode("user", forKey: .kind)
        }
    }
}
