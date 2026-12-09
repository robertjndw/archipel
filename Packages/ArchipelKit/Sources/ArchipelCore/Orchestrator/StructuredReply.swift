import Foundation

/// The info string an agent tags its final fenced block with.
public enum StructuredReplyKind: String, Sendable, CaseIterable {
    case plan = "archipel-plan"
    case handoff = "archipel-handoff"
    case findings = "archipel-findings"
}

/// What the planner's block decodes to.
public struct PlanProposal: Equatable, Sendable {
    public var plan: Plan
    /// Set when the planner cannot go on without the user; the plan may then be empty.
    public var needsUser: String?
    /// Why the plan changed, on a revision.
    public var rationale: String?

    public init(plan: Plan, needsUser: String? = nil, rationale: String? = nil) {
        self.plan = plan
        self.needsUser = needsUser
        self.rationale = rationale
    }
}

/// What the reviewer's block decodes to.
public struct ReviewReport: Equatable, Sendable {
    public var verdict: ReviewVerdict
    public var summary: String
    public var findings: [ReviewFinding]

    public init(verdict: ReviewVerdict, summary: String = "", findings: [ReviewFinding] = []) {
        self.verdict = verdict
        self.summary = summary
        self.findings = findings
    }
}

/// Why a reply could not be used, phrased so the messages can be sent back to the agent as they are.
public struct ReplyProblems: Error, Equatable, Sendable {
    public var messages: [String]

    public init(messages: [String]) {
        self.messages = messages
    }
}

public enum StructuredReply {
    /// The JSON of the last block tagged for `kind`. Falls back to the last ```json block, then to the
    /// outermost braces of the text. Throws `ReplyProblems` when there is none.
    public static func extract(_ kind: StructuredReplyKind, from text: String) throws -> Data {
        let fences = FenceScanner.fences(in: text)
        if let fence = fences.last(where: { $0.tag == kind.rawValue }) {
            return try content(of: fence, named: kind.rawValue, in: text)
        }
        if let fence = fences.last(where: { $0.tag == "json" }) {
            return try content(of: fence, named: "json", in: text)
        }
        if let candidate = braceObjects(in: text).last(where: isJSONObject) {
            return Data(candidate.utf8)
        }
        throw ReplyProblems(messages: [
            "The reply has no `\(kind.rawValue)` block. End the reply with one fenced code block whose info string is `\(kind.rawValue)` and whose content is the JSON."
        ])
    }

    public static func plan(from text: String, limits: RunLimits) throws -> PlanProposal {
        try plan(from: extract(.plan, from: text), limits: limits)
    }

    public static func handoff(from text: String, for task: PlanTask) throws -> Handoff {
        try handoff(from: extract(.handoff, from: text), for: task)
    }

    public static func findings(from text: String) throws -> ReviewReport {
        try findings(from: extract(.findings, from: text))
    }

    public static func plan(from data: Data, limits: RunLimits) throws -> PlanProposal {
        let wire = try decode(PlanWire.self, from: data)
        var problems: [String] = []
        var milestones: [Milestone] = []
        for (mIndex, m) in (wire.milestones ?? []).enumerated() {
            let milestoneID = m.id?.value?.trimmed ?? ""
            var tasks: [PlanTask] = []
            for (tIndex, t) in (m.tasks ?? []).enumerated() {
                let taskID = t.id?.value?.trimmed ?? ""
                let kind = taskKind(t.kind)
                if kind == nil {
                    let label = taskID.isEmpty ? "Task \(tIndex + 1) of milestone \(milestoneLabel(milestoneID, mIndex))" : "Task \(taskID)"
                    problems.append("\(label) has kind \"\(t.kind ?? "")\"; use \"write\" when the task edits files and \"readOnly\" otherwise.")
                }
                tasks.append(PlanTask(
                    id: taskID,
                    title: t.title?.trimmed ?? "",
                    instructions: t.instructions?.trimmed ?? "",
                    kind: kind ?? .write,
                    dependsOn: (t.dependsOn ?? []).compactMap { $0.value?.trimmed }.filter { !$0.isEmpty },
                    acceptanceChecks: (t.acceptanceChecks ?? []).map(\.trimmed).filter { !$0.isEmpty }
                ))
            }
            milestones.append(Milestone(id: milestoneID, title: m.title?.trimmed ?? "", goal: m.goal?.trimmed ?? "", tasks: tasks))
        }
        let plan = Plan(summary: wire.summary?.trimmed ?? "", context: wire.context?.trimmed ?? "", milestones: milestones)
        let needsUser = wire.needsUser?.value?.trimmed.nilIfEmpty
        // A planner that stops to ask a question has nothing to validate yet.
        if needsUser == nil || !plan.isEmpty {
            problems += PlanValidator.problems(in: plan, limits: limits)
        }
        guard problems.isEmpty else { throw ReplyProblems(messages: problems) }
        return PlanProposal(plan: plan, needsUser: needsUser, rationale: wire.rationale?.value?.trimmed.nilIfEmpty)
    }

    public static func handoff(from data: Data, for task: PlanTask) throws -> Handoff {
        let wire = try decode(HandoffWire.self, from: data)
        var problems: [String] = []
        let status = wire.status.flatMap { handoffStatus($0) }
        if status == nil {
            let given = wire.status.map { "\"\($0)\"" } ?? "missing"
            problems.append("The handoff status is \(given); use \"done\", \"blocked\" or \"failed\".")
        }
        var checks: [CheckResult] = []
        for (index, c) in (wire.checks ?? []).enumerated() {
            let outcome = c.outcome.map { checkOutcome($0) } ?? .some(.notRun)
            if outcome == nil {
                problems.append("Check \(index + 1) has outcome \"\(c.outcome ?? "")\"; use \"pass\", \"fail\" or \"notRun\".")
            }
            checks.append(CheckResult(
                check: c.check?.trimmed ?? "",
                command: c.command?.trimmed.nilIfEmpty,
                outcome: outcome ?? .notRun,
                detail: c.detail?.trimmed.nilIfEmpty
            ))
        }
        let handoff = Handoff(
            status: status ?? .blocked,
            summary: wire.summary?.trimmed ?? "",
            deviations: (wire.deviations ?? []).map(\.trimmed).filter { !$0.isEmpty },
            concerns: (wire.concerns ?? []).map(\.trimmed).filter { !$0.isEmpty },
            // Agents repeat a path they touched twice, and the paths identify the handoff's file rows.
            filesTouched: (wire.filesTouched ?? []).map(\.trimmed).filter { !$0.isEmpty }.withoutRepeats,
            checks: checks,
            blocker: wire.blocker?.value?.trimmed.nilIfEmpty
        )
        // Without a readable status the status rules would only add noise.
        if status != nil {
            problems += HandoffValidator.problems(in: handoff, for: task)
        }
        guard problems.isEmpty else { throw ReplyProblems(messages: problems) }
        return handoff
    }

    public static func findings(from data: Data) throws -> ReviewReport {
        let wire = try decode(FindingsWire.self, from: data)
        var problems: [String] = []
        let verdict = wire.verdict.flatMap { reviewVerdict($0) }
        if verdict == nil {
            let given = wire.verdict.map { "\"\($0)\"" } ?? "missing"
            problems.append("The verdict is \(given); use \"pass\" or \"changesRequested\".")
        }
        var findings: [ReviewFinding] = []
        let rawFindings = wire.findings ?? []
        // Agents that skip ids skip them everywhere; numbering them is safe, guessing which are missing is not.
        let numberAll = !rawFindings.isEmpty && rawFindings.allSatisfy { ($0.id?.value?.trimmed ?? "").isEmpty }
        for (index, f) in rawFindings.enumerated() {
            let given = f.id?.value?.trimmed ?? ""
            let id = numberAll ? "F\(index + 1)" : given
            let severity = f.severity.map { findingSeverity($0) } ?? .some(.major)
            if severity == nil {
                problems.append("Finding \(id.isEmpty ? String(index + 1) : id) has severity \"\(f.severity ?? "")\"; use \"blocker\", \"major\", \"minor\" or \"nit\".")
            }
            findings.append(ReviewFinding(
                id: id,
                severity: severity ?? .major,
                title: f.title?.trimmed ?? "",
                detail: f.detail?.trimmed ?? "",
                file: f.file?.trimmed.nilIfEmpty,
                line: f.line?.value,
                taskID: (f.taskId ?? f.taskID)?.value?.trimmed.nilIfEmpty,
                verify: f.verify?.trimmed.nilIfEmpty
            ))
        }
        let report = ReviewReport(verdict: verdict ?? .changesRequested, summary: wire.summary?.trimmed ?? "", findings: findings)
        problems += findingsProblems(in: report, requireFindings: verdict == .changesRequested)
        guard problems.isEmpty else { throw ReplyProblems(messages: problems) }
        return report
    }

    /// `text` with every tagged block removed, for showing a reply to the user without the raw JSON.
    public static func strippingBlocks(from text: String) -> String {
        var result = text
        for block in blocks(in: text).reversed() {
            var range = block.range
            if range.upperBound < result.endIndex, result[range.upperBound].isNewline {
                range = range.lowerBound..<result.index(after: range.upperBound)
            }
            result.removeSubrange(range)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The ranges of tagged blocks in `text`, with their kind, for a view that folds them.
    public static func blocks(in text: String) -> [(kind: StructuredReplyKind, range: Range<String.Index>)] {
        FenceScanner.fences(in: text).compactMap { fence in
            StructuredReplyKind(rawValue: fence.tag).map { ($0, fence.openStart..<fence.end) }
        }
    }

    // MARK: Extraction

    private static func content(of fence: Fence, named name: String, in text: String) throws -> Data {
        guard fence.isClosed else {
            throw ReplyProblems(messages: [
                "The `\(name)` block is not closed. Close it with a fence at least as long as the one that opened it, and keep the whole block in one reply."
            ])
        }
        let body = String(text[fence.contentStart..<fence.contentEnd])
        guard !body.trimmed.isEmpty else {
            throw ReplyProblems(messages: ["The `\(name)` block is empty. Put the JSON between the fences."])
        }
        return Data(body.utf8)
    }

    /// Top-level `{...}` spans, honouring strings so a brace inside a value does not end the object.
    private static func braceObjects(in text: String) -> [Substring] {
        var result: [Substring] = []
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false
        for index in text.indices {
            let ch = text[index]
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            switch ch {
            case "{":
                if depth == 0 { start = index }
                depth += 1
            case "}":
                guard depth > 0 else { break }
                depth -= 1
                if depth == 0, let s = start { result.append(text[s...index]) }
            case "\"":
                if depth > 0 { inString = true }
            default:
                break
            }
        }
        return result
    }

    private static func isJSONObject(_ text: Substring) -> Bool {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [String: Any]
    }

    // MARK: Decoding

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw ReplyProblems(messages: [describe(error)])
        }
    }

    private static func describe(_ error: any Error) -> String {
        func path(_ context: DecodingError.Context) -> String {
            var result = ""
            for key in context.codingPath {
                if let i = key.intValue { result += "[\(i)]" } else { result += (result.isEmpty ? "" : ".") + key.stringValue }
            }
            return result
        }
        guard let error = error as? DecodingError else { return "The JSON could not be read: \(error.localizedDescription)" }
        switch error {
        case .dataCorrupted(let context):
            let detail = ((context.underlyingError as NSError?)?.userInfo["NSDebugDescription"] as? String) ?? context.debugDescription
            return "The block is not valid JSON: \(detail)"
        case .keyNotFound(let key, let context):
            return "The JSON is missing \"\(key.stringValue)\" at \(path(context).nilIfEmpty ?? "the top level")."
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            return "The JSON has the wrong type at \(path(context).nilIfEmpty ?? "the top level"): \(context.debugDescription)"
        @unknown default:
            return "The JSON could not be read."
        }
    }

    private static func normalized(_ raw: String) -> String {
        raw.lowercased().filter { $0 != "_" && $0 != "-" && $0 != " " }
    }

    private static func taskKind(_ raw: String?) -> TaskKind? {
        guard let raw else { return .write }
        switch normalized(raw) {
        case "write": return .write
        case "readonly": return .readOnly
        default: return nil
        }
    }

    private static func handoffStatus(_ raw: String) -> HandoffStatus? {
        HandoffStatus.allCases.first { normalized($0.rawValue) == normalized(raw) }
    }

    private static func checkOutcome(_ raw: String) -> CheckOutcome? {
        CheckOutcome.allCases.first { normalized($0.rawValue) == normalized(raw) }
    }

    private static func reviewVerdict(_ raw: String) -> ReviewVerdict? {
        ReviewVerdict.allCases.first { normalized($0.rawValue) == normalized(raw) }
    }

    private static func findingSeverity(_ raw: String) -> FindingSeverity? {
        FindingSeverity.allCases.first { normalized($0.rawValue) == normalized(raw) }
    }

    private static func milestoneLabel(_ id: String, _ index: Int) -> String {
        id.isEmpty ? String(index + 1) : id
    }

    private static func findingsProblems(in report: ReviewReport, requireFindings: Bool) -> [String] {
        var problems: [String] = []
        if requireFindings, report.findings.isEmpty {
            problems.append("The verdict is \"changesRequested\" but there are no findings. List what must change, or use \"pass\".")
        }
        var seen = Set<String>()
        var reported = Set<String>()
        for (index, finding) in report.findings.enumerated() {
            if finding.id.isEmpty {
                problems.append("Finding \(index + 1) has no id; give every finding a unique id such as \"F1\".")
            } else if !seen.insert(finding.id).inserted, reported.insert(finding.id).inserted {
                problems.append("Finding id \(finding.id) is used more than once.")
            }
            if finding.title.isEmpty {
                let label = finding.id.isEmpty ? String(index + 1) : finding.id
                problems.append("Finding \(label) has no title.")
            }
        }
        return problems
    }
}

// MARK: Fence scanning

private struct Fence {
    /// Lowercased first word of the info string.
    var tag: String
    var openStart: String.Index
    var contentStart: String.Index
    var contentEnd: String.Index
    /// End of the closing fence line without its newline, or the end of the text when unclosed.
    var end: String.Index
    var isClosed: Bool
}

private enum FenceScanner {
    static func fences(in text: String) -> [Fence] {
        var fences: [Fence] = []
        var open: (char: Character, length: Int, tag: String, start: String.Index, contentStart: String.Index)?
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let lineEnd = text[cursor...].firstIndex(where: \.isNewline) ?? text.endIndex
            let next = lineEnd < text.endIndex ? text.index(after: lineEnd) : text.endIndex
            let line = text[cursor..<lineEnd]
            if let current = open {
                if isClosing(line, char: current.char, length: current.length) {
                    fences.append(Fence(tag: current.tag, openStart: current.start, contentStart: current.contentStart, contentEnd: cursor, end: lineEnd, isClosed: true))
                    open = nil
                }
            } else if let opening = opening(line) {
                open = (opening.char, opening.length, opening.tag, cursor, next)
            }
            cursor = next
        }
        if let current = open {
            fences.append(Fence(tag: current.tag, openStart: current.start, contentStart: current.contentStart, contentEnd: text.endIndex, end: text.endIndex, isClosed: false))
        }
        return fences
    }

    private static func opening(_ line: Substring) -> (char: Character, length: Int, tag: String)? {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        guard let char = trimmed.first, char == "`" || char == "~" else { return nil }
        let run = trimmed.prefix { $0 == char }
        guard run.count >= 3 else { return nil }
        let info = trimmed.dropFirst(run.count)
        // An info string with a backtick is inline code that happens to start a line, not a fence.
        if char == "`", info.contains("`") { return nil }
        let tag = info.drop { $0 == " " || $0 == "\t" }
            .prefix { !$0.isWhitespace && $0 != "{" && $0 != "," && $0 != "=" }
        return (char, run.count, tag.lowercased())
    }

    private static func isClosing(_ line: Substring, char: Character, length: Int) -> Bool {
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        let run = trimmed.prefix { $0 == char }
        return run.count >= length && trimmed.dropFirst(run.count).allSatisfy { $0 == " " || $0 == "\t" }
    }
}

// MARK: Wire format

/// Accepts a string, a number or a boolean where the prompt asks for a string, so an agent that
/// writes `"needsUser": false` or `"id": 3` is understood instead of rejected.
private struct LooseText: Decodable {
    var value: String?

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            value = nil
        } else if let s = try? c.decode(String.self) {
            value = s
        } else if let i = try? c.decode(Int.self) {
            value = String(i)
        } else if let d = try? c.decode(Double.self) {
            value = String(d)
        } else {
            value = nil
        }
    }
}

private struct LooseInt: Decodable {
    var value: Int?

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) {
            value = i
        } else if let d = try? c.decode(Double.self), d == d.rounded() {
            value = Int(d)
        } else if let s = try? c.decode(String.self) {
            value = Int(s.trimmed)
        } else {
            value = nil
        }
    }
}

private struct PlanWire: Decodable {
    var summary: String?
    var context: String?
    var needsUser: LooseText?
    var rationale: LooseText?
    var milestones: [MilestoneWire]?
}

private struct MilestoneWire: Decodable {
    var id: LooseText?
    var title: String?
    var goal: String?
    var tasks: [TaskWire]?
}

private struct TaskWire: Decodable {
    var id: LooseText?
    var title: String?
    var instructions: String?
    var kind: String?
    var dependsOn: [LooseText]?
    var acceptanceChecks: [String]?
}

private struct HandoffWire: Decodable {
    var status: String?
    var summary: String?
    var deviations: [String]?
    var concerns: [String]?
    var filesTouched: [String]?
    var blocker: LooseText?
    var checks: [CheckWire]?
}

private struct CheckWire: Decodable {
    var check: String?
    var command: String?
    var outcome: String?
    var detail: String?
}

private struct FindingsWire: Decodable {
    var verdict: String?
    var summary: String?
    var findings: [FindingWire]?
}

private struct FindingWire: Decodable {
    var id: LooseText?
    var severity: String?
    var title: String?
    var detail: String?
    var file: String?
    var line: LooseInt?
    var taskId: LooseText?
    var taskID: LooseText?
    var verify: String?
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension Array where Element: Hashable {
    /// Each element once, where it first appears.
    var withoutRepeats: [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
