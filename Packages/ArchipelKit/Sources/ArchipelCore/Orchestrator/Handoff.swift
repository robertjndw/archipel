import Foundation

/// One try at running a task in a fresh agent session.
public struct TaskAttempt: Codable, Equatable, Hashable, Sendable {
    public var taskID: String
    public var number: Int
    public var sessionID: UUID
    public var startCheckpoint: String?
    public var endCheckpoint: String?
    public var handoff: Handoff?
    public var failure: AttemptFailure?
    public var startedAt: Date
    public var endedAt: Date?
    /// Picks up an earlier attempt that was cut off, so the worker gets the resume prompt and is told
    /// the tree may already hold part of its work.
    public var isContinuation: Bool
    /// The plan revision the attempt ran under. A continuation reopens the old conversation only
    /// when the plan has not been revised since, because that conversation holds the old instructions.
    public var planRevision: Int

    public init(
        taskID: String,
        number: Int = 1,
        sessionID: UUID = UUID(),
        startCheckpoint: String? = nil,
        endCheckpoint: String? = nil,
        handoff: Handoff? = nil,
        failure: AttemptFailure? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        isContinuation: Bool = false,
        planRevision: Int = 0
    ) {
        self.taskID = taskID
        self.number = number
        self.sessionID = sessionID
        self.startCheckpoint = startCheckpoint
        self.endCheckpoint = endCheckpoint
        self.handoff = handoff
        self.failure = failure
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.isContinuation = isContinuation
        self.planRevision = planRevision
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        taskID = try c.decode(String.self, forKey: .taskID)
        number = try c.decodeIfPresent(Int.self, forKey: .number) ?? 1
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        startCheckpoint = try c.decodeIfPresent(String.self, forKey: .startCheckpoint)
        endCheckpoint = try c.decodeIfPresent(String.self, forKey: .endCheckpoint)
        handoff = try c.decodeIfPresent(Handoff.self, forKey: .handoff)
        failure = try c.decodeIfPresent(AttemptFailure.self, forKey: .failure)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        endedAt = try c.decodeIfPresent(Date.self, forKey: .endedAt)
        isContinuation = try c.decodeIfPresent(Bool.self, forKey: .isContinuation) ?? false
        planRevision = try c.decodeIfPresent(Int.self, forKey: .planRevision) ?? 0
    }
}

/// Why an attempt ended without a usable handoff. Encoded as `{"kind": ..., "message": ...}`.
public enum AttemptFailure: Codable, Equatable, Hashable, Sendable {
    case processExited
    case turnFailed(String)
    case malformedOutput(String)
    case maxTokens
    case refusal
    case cancelled
    case timedOut
    case signInRequired
    /// The worker finished, but git refused to record what it did.
    case checkpointRejected(String)

    private enum CodingKeys: String, CodingKey { case kind, message }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        let message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        switch kind {
        case "processExited": self = .processExited
        case "turnFailed": self = .turnFailed(message)
        case "malformedOutput": self = .malformedOutput(message)
        case "maxTokens": self = .maxTokens
        case "refusal": self = .refusal
        case "cancelled": self = .cancelled
        case "timedOut": self = .timedOut
        case "signInRequired": self = .signInRequired
        case "checkpointRejected": self = .checkpointRejected(message)
        // A failure is still a failure: this keeps the attempt counted as failed and keeps the
        // original kind in view, rather than turning it into a success or dropping it.
        default: self = .turnFailed("Unknown failure: \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .processExited: try c.encode("processExited", forKey: .kind)
        case .turnFailed(let message):
            try c.encode("turnFailed", forKey: .kind)
            try c.encode(message, forKey: .message)
        case .malformedOutput(let message):
            try c.encode("malformedOutput", forKey: .kind)
            try c.encode(message, forKey: .message)
        case .maxTokens: try c.encode("maxTokens", forKey: .kind)
        case .refusal: try c.encode("refusal", forKey: .kind)
        case .cancelled: try c.encode("cancelled", forKey: .kind)
        case .timedOut: try c.encode("timedOut", forKey: .kind)
        case .signInRequired: try c.encode("signInRequired", forKey: .kind)
        case .checkpointRejected(let message):
            try c.encode("checkpointRejected", forKey: .kind)
            try c.encode(message, forKey: .message)
        }
    }
}

/// The structured report a worker ends its session with.
public struct Handoff: Codable, Equatable, Hashable, Sendable {
    public var status: HandoffStatus
    public var summary: String
    public var deviations: [String]
    public var concerns: [String]
    public var filesTouched: [String]
    public var checks: [CheckResult]
    public var blocker: String?

    public init(
        status: HandoffStatus,
        summary: String = "",
        deviations: [String] = [],
        concerns: [String] = [],
        filesTouched: [String] = [],
        checks: [CheckResult] = [],
        blocker: String? = nil
    ) {
        self.status = status
        self.summary = summary
        self.deviations = deviations
        self.concerns = concerns
        self.filesTouched = filesTouched
        self.checks = checks
        self.blocker = blocker
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(HandoffStatus.self, forKey: .status) ?? .blocked
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        deviations = try c.decodeArray(String.self, forKey: .deviations)
        concerns = try c.decodeArray(String.self, forKey: .concerns)
        filesTouched = try c.decodeArray(String.self, forKey: .filesTouched)
        checks = try c.decodeArray(CheckResult.self, forKey: .checks)
        blocker = try c.decodeIfPresent(String.self, forKey: .blocker)
    }

    public var hasFailingCheck: Bool { checks.contains { $0.outcome == .fail } }
}

public enum HandoffStatus: String, LenientEnum {
    case done
    case blocked
    case failed

    /// Never claims success: a worker status this build cannot read is treated as needing a person.
    public static var fallback: HandoffStatus { .blocked }
}

public struct CheckResult: Codable, Equatable, Hashable, Sendable {
    public var check: String
    public var command: String?
    public var outcome: CheckOutcome
    public var detail: String?

    public init(check: String, command: String? = nil, outcome: CheckOutcome, detail: String? = nil) {
        self.check = check
        self.command = command
        self.outcome = outcome
        self.detail = detail
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        check = try c.decode(String.self, forKey: .check)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        outcome = try c.decodeIfPresent(CheckOutcome.self, forKey: .outcome) ?? .notRun
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
    }
}

public enum CheckOutcome: String, LenientEnum {
    case pass
    case fail
    case notRun

    /// Neither a pass nor a failure is asserted that nobody observed.
    public static var fallback: CheckOutcome { .notRun }
}
