import Foundation

/// One review of a milestone (or of the whole run, when `milestoneID` is nil) over a checkpoint range.
public struct ReviewRound: Codable, Equatable, Hashable, Sendable {
    /// Nil for the final review of the whole run.
    public var milestoneID: String?
    public var round: Int
    public var sessionID: UUID
    public var fromCheckpoint: String?
    public var toCheckpoint: String?
    /// Nil while the reviewer is still working.
    public var verdict: ReviewVerdict?
    public var summary: String
    public var findings: [ReviewFinding]

    public init(
        milestoneID: String?,
        round: Int = 1,
        sessionID: UUID = UUID(),
        fromCheckpoint: String? = nil,
        toCheckpoint: String? = nil,
        verdict: ReviewVerdict? = nil,
        summary: String = "",
        findings: [ReviewFinding] = []
    ) {
        self.milestoneID = milestoneID
        self.round = round
        self.sessionID = sessionID
        self.fromCheckpoint = fromCheckpoint
        self.toCheckpoint = toCheckpoint
        self.verdict = verdict
        self.summary = summary
        self.findings = findings
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        milestoneID = try c.decodeIfPresent(String.self, forKey: .milestoneID)
        round = try c.decodeIfPresent(Int.self, forKey: .round) ?? 1
        sessionID = try c.decode(UUID.self, forKey: .sessionID)
        fromCheckpoint = try c.decodeIfPresent(String.self, forKey: .fromCheckpoint)
        toCheckpoint = try c.decodeIfPresent(String.self, forKey: .toCheckpoint)
        verdict = try c.decodeIfPresent(ReviewVerdict.self, forKey: .verdict)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        findings = try c.decodeArray(ReviewFinding.self, forKey: .findings)
    }
}

public enum ReviewVerdict: String, LenientEnum {
    case pass
    case changesRequested

    /// An unreadable verdict must not wave a milestone through.
    public static var fallback: ReviewVerdict { .changesRequested }
}

public struct ReviewFinding: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var severity: FindingSeverity
    public var title: String
    public var detail: String
    public var file: String?
    public var line: Int?
    public var taskID: String?
    /// How to confirm the fix.
    public var verify: String?
    /// Set once the finding became a fix task.
    public var fixTaskID: String?

    public init(
        id: String,
        severity: FindingSeverity = .major,
        title: String = "",
        detail: String = "",
        file: String? = nil,
        line: Int? = nil,
        taskID: String? = nil,
        verify: String? = nil,
        fixTaskID: String? = nil
    ) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.file = file
        self.line = line
        self.taskID = taskID
        self.verify = verify
        self.fixTaskID = fixTaskID
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        severity = try c.decodeIfPresent(FindingSeverity.self, forKey: .severity) ?? .major
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = try c.decodeIfPresent(String.self, forKey: .detail) ?? ""
        file = try c.decodeIfPresent(String.self, forKey: .file)
        line = try c.decodeIfPresent(Int.self, forKey: .line)
        taskID = try c.decodeIfPresent(String.self, forKey: .taskID)
        verify = try c.decodeIfPresent(String.self, forKey: .verify)
        fixTaskID = try c.decodeIfPresent(String.self, forKey: .fixTaskID)
    }
}

/// Ordered from least to most severe, so `severity >= .major` reads as "major or above".
public enum FindingSeverity: String, LenientEnum, Comparable {
    case nit
    case minor
    case major
    case blocker

    /// Neither dropped as a nit nor escalated to a blocker: a finding of unknown weight still gets a fix task.
    public static var fallback: FindingSeverity { .major }

    private var rank: Int {
        switch self {
        case .nit: 0
        case .minor: 1
        case .major: 2
        case .blocker: 3
        }
    }

    public static func < (lhs: FindingSeverity, rhs: FindingSeverity) -> Bool { lhs.rank < rhs.rank }
}
