import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorStructuredReplyTests {
    let limits = RunLimits()

    func extracted(_ text: String, _ kind: StructuredReplyKind = .plan) throws -> String {
        String(decoding: try StructuredReply.extract(kind, from: text), as: UTF8.self)
    }

    func problems(_ body: () throws -> Any) -> [String] {
        do {
            _ = try body()
            return []
        } catch let error as ReplyProblems {
            return error.messages
        } catch {
            return ["unexpected \(error)"]
        }
    }

    // MARK: Extraction

    @Test func taggedBlockAmongProse() throws {
        let text = "Here is the plan.\n\n```archipel-plan\n{\"a\": 1}\n```\n\nThanks."
        #expect(try extracted(text).trimmingCharacters(in: .whitespacesAndNewlines) == "{\"a\": 1}")
    }

    @Test func takesTheLastTaggedBlock() throws {
        let text = "```archipel-plan\n{\"v\": 1}\n```\nrevised:\n```archipel-plan\n{\"v\": 2}\n```\n```archipel-handoff\n{\"v\": 3}\n```"
        #expect(try extracted(text, .plan).contains("2"))
        #expect(try extracted(text, .handoff).contains("3"))
    }

    @Test func longerFenceMayContainTripleBackticks() throws {
        let text = "````archipel-plan\n{\"s\": \"```\\nnot a fence\"}\n````"
        #expect(try extracted(text).contains("not a fence"))
        let inner = "````archipel-plan\n{\"a\": 1}\n```\nstill inside\n````"
        #expect(try extracted(inner).contains("still inside"))
    }

    @Test func tildeFences() throws {
        #expect(try extracted("~~~archipel-plan\n{\"t\": 1}\n~~~").contains("\"t\""))
        #expect(try extracted("~~~~archipel-plan\n{\"t\": 1}\n~~~\n~~~~").contains("~~~"))
    }

    @Test func indentedFence() throws {
        let text = "  - item\n    ```archipel-plan\n    {\"i\": 1}\n    ```\n"
        #expect(try extracted(text).contains("\"i\""))
    }

    @Test func infoStringWithTrailingTextAndSpaces() throws {
        #expect(try extracted("``` archipel-plan   \n{\"x\": 1}\n```").contains("\"x\""))
        #expect(try extracted("```archipel-plan title=\"Plan\"\n{\"x\": 1}\n```").contains("\"x\""))
        #expect(try extracted("```Archipel-Plan\n{\"x\": 1}\n```").contains("\"x\""))
    }

    @Test func unclosedFenceIsReported() {
        let text = "```archipel-plan\n{\"a\": 1, \"b\": {\"c\": 2}}"
        let messages = problems { try StructuredReply.extract(.plan, from: text) }
        #expect(messages.count == 1)
        #expect(messages[0].contains("is not closed"))
    }

    @Test func fallsBackToJSONBlock() throws {
        let text = "```swift\nlet x = 1\n```\n```json\n{\"j\": 1}\n```"
        #expect(try extracted(text).contains("\"j\""))
    }

    @Test func taggedBlockBeatsJSONBlock() throws {
        let text = "```archipel-plan\n{\"tag\": 1}\n```\n```json\n{\"j\": 1}\n```"
        #expect(try extracted(text).contains("\"tag\""))
    }

    @Test func fallsBackToBracesRespectingStrings() throws {
        let text = "Sure. {\"s\": \"a } brace and \\\" quote {\", \"n\": {\"k\": 1}} Done."
        let json = try extracted(text)
        #expect(json.hasPrefix("{\"s\""))
        #expect(json.hasSuffix("\"k\": 1}}"))
        #expect(try JSONSerialization.jsonObject(with: Data(json.utf8)) is [String: Any])
    }

    @Test func nothingFound() {
        let messages = problems { try StructuredReply.extract(.findings, from: "I looked and all is fine.") }
        #expect(messages.count == 1)
        #expect(messages[0].contains("archipel-findings"))
    }

    @Test func emptyBlockIsReported() {
        let messages = problems { try StructuredReply.extract(.plan, from: "```archipel-plan\n\n```") }
        #expect(messages[0].contains("empty"))
    }

    // MARK: Blocks

    @Test func blocksAndStripping() {
        let text = "Intro.\n```archipel-plan\n{\"a\": 1}\n```\nMiddle.\n```swift\nlet x = 1\n```\n```archipel-handoff\n{}\n```\nEnd."
        let blocks = StructuredReply.blocks(in: text)
        #expect(blocks.map(\.kind) == [.plan, .handoff])
        #expect(text[blocks[0].range].hasPrefix("```archipel-plan"))
        #expect(text[blocks[0].range].hasSuffix("```"))
        let stripped = StructuredReply.strippingBlocks(from: text)
        #expect(stripped == "Intro.\nMiddle.\n```swift\nlet x = 1\n```\nEnd.")
    }

    @Test func strippingAnUnclosedBlockDropsTheTail() {
        #expect(StructuredReply.strippingBlocks(from: "Hi\n```archipel-plan\n{\"a\":") == "Hi")
    }

    // MARK: Plan decoding

    static let planJSON = """
    {
      "summary": "Add a client",
      "context": "Swift 6",
      "needsUser": null,
      "rationale": null,
      "milestones": [
        {"id": "M1", "title": "Core", "goal": "It builds", "tasks": [
          {"id": "T1", "title": "Model", "instructions": "Write the model", "kind": "write", "dependsOn": [], "acceptanceChecks": ["swift build"]},
          {"id": "T2", "title": "Survey", "instructions": "Look around", "kind": "read_only", "dependsOn": ["T1"], "acceptanceChecks": ["a list exists"], "status": "done", "origin": {"kind": "user"}}
        ]}
      ]
    }
    """

    @Test func planRoundTrip() throws {
        let text = "Plan below.\n```archipel-plan\n\(Self.planJSON)\n```"
        let proposal = try StructuredReply.plan(from: text, limits: limits)
        let expected = Plan(summary: "Add a client", context: "Swift 6", milestones: [
            Milestone(id: "M1", title: "Core", goal: "It builds", tasks: [
                PlanTask(id: "T1", title: "Model", instructions: "Write the model", kind: .write, acceptanceChecks: ["swift build"]),
                PlanTask(id: "T2", title: "Survey", instructions: "Look around", kind: .readOnly, dependsOn: ["T1"], acceptanceChecks: ["a list exists"]),
            ]),
        ])
        #expect(proposal.plan == expected)
        #expect(proposal.needsUser == nil)
        #expect(proposal.rationale == nil)
    }

    @Test func agentCannotSetStatusOrOrigin() throws {
        let proposal = try StructuredReply.plan(from: Data(Self.planJSON.utf8), limits: limits)
        let t2 = try #require(proposal.plan.task(id: "T2"))
        #expect(t2.status == .pending)
        #expect(t2.origin == .plan)
    }

    @Test func kindSpellingsAreAccepted() throws {
        for spelling in ["readOnly", "read_only", "read-only", "readonly", "ReadOnly", "READONLY"] {
            let json = Self.planJSON.replacingOccurrences(of: "read_only", with: spelling)
            let proposal = try StructuredReply.plan(from: Data(json.utf8), limits: limits)
            #expect(proposal.plan.task(id: "T2")?.kind == .readOnly)
        }
    }

    @Test func unknownKindIsAProblem() {
        let json = Self.planJSON.replacingOccurrences(of: "read_only", with: "execute")
        let messages = problems { try StructuredReply.plan(from: Data(json.utf8), limits: limits) }
        #expect(messages.contains { $0.contains("T2") && $0.contains("execute") })
    }

    @Test func planIgnoresUnknownKeysAndMissingArrays() throws {
        let json = """
        {"milestones": [{"id": "M1", "extra": true, "tasks": [
          {"id": "T1", "title": "t", "instructions": "i", "acceptanceChecks": ["c"], "priority": 3}]}], "whatever": {}}
        """
        let proposal = try StructuredReply.plan(from: Data(json.utf8), limits: limits)
        #expect(proposal.plan.task(id: "T1")?.dependsOn == [])
        #expect(proposal.plan.task(id: "T1")?.kind == .write)
    }

    @Test func missingIdsAreReported() {
        let json = """
        {"milestones": [{"title": "m", "tasks": [{"title": "t", "instructions": "i", "acceptanceChecks": ["c"]}]}]}
        """
        let messages = problems { try StructuredReply.plan(from: Data(json.utf8), limits: limits) }
        #expect(messages.contains { $0.contains("Milestone 1 has no id") })
        #expect(messages.contains { $0.contains("has no id") && $0.contains("Task 1") })
    }

    @Test func needsUserAllowsAnEmptyPlan() throws {
        let json = #"{"needsUser": "Which database?", "milestones": []}"#
        let proposal = try StructuredReply.plan(from: Data(json.utf8), limits: limits)
        #expect(proposal.needsUser == "Which database?")
        #expect(proposal.plan.isEmpty)
    }

    @Test func needsUserFalseIsIgnored() throws {
        let json = Self.planJSON.replacingOccurrences(of: "\"needsUser\": null", with: "\"needsUser\": false")
        #expect(try StructuredReply.plan(from: Data(json.utf8), limits: limits).needsUser == nil)
    }

    @Test func rationaleIsKept() throws {
        let json = Self.planJSON.replacingOccurrences(of: "\"rationale\": null", with: "\"rationale\": \"T3 failed\"")
        #expect(try StructuredReply.plan(from: Data(json.utf8), limits: limits).rationale == "T3 failed")
    }

    @Test func invalidJSONIsReported() {
        let messages = problems { try StructuredReply.plan(from: "```archipel-plan\n{\"summary\": }\n```", limits: limits) }
        #expect(messages.count == 1)
        #expect(messages[0].contains("not valid JSON"))
    }

    @Test func wrongTopLevelTypeIsReported() {
        let messages = problems { try StructuredReply.plan(from: Data("[1, 2]".utf8), limits: limits) }
        #expect(messages.count == 1)
    }

    // MARK: Handoff decoding

    let task = PlanTask(id: "T1", title: "t", instructions: "i", kind: .write, acceptanceChecks: ["swift build", "swift test"])

    func handoffJSON(status: String = "done", extra: String = "") -> String {
        """
        {"status": "\(status)", "summary": "Did it", "deviations": [], "concerns": [], "filesTouched": ["a.swift"],
         "blocker": null, "checks": [
           {"check": "swift build", "command": "swift build", "outcome": "pass", "detail": "ok"},
           {"check": "swift test", "outcome": "PASS"}] \(extra)}
        """
    }

    @Test func handoffDecodes() throws {
        let handoff = try StructuredReply.handoff(from: "```archipel-handoff\n\(handoffJSON())\n```", for: task)
        #expect(handoff.status == .done)
        #expect(handoff.summary == "Did it")
        #expect(handoff.filesTouched == ["a.swift"])
        #expect(handoff.checks == [
            CheckResult(check: "swift build", command: "swift build", outcome: .pass, detail: "ok"),
            CheckResult(check: "swift test", outcome: .pass),
        ])
    }

    @Test func unknownStatusIsAProblem() {
        let messages = problems { try StructuredReply.handoff(from: Data(handoffJSON(status: "finished").utf8), for: task) }
        #expect(messages.count == 1)
        #expect(messages[0].contains("finished"))
    }

    @Test func missingStatusIsAProblem() {
        let messages = problems { try StructuredReply.handoff(from: Data(#"{"summary": "x"}"#.utf8), for: task) }
        #expect(messages.count == 1)
        #expect(messages[0].contains("missing"))
    }

    @Test func notRunOutcomeSpellings() throws {
        let json = #"{"status": "blocked", "blocker": "q?", "checks": [{"check": "a", "outcome": "not_run"}, {"check": "b"}]}"#
        let handoff = try StructuredReply.handoff(from: Data(json.utf8), for: task)
        #expect(handoff.checks.map(\.outcome) == [.notRun, .notRun])
    }

    @Test func repeatedFilesAreListedOnceInTheirFirstPlace() throws {
        let json = #"{"status": "failed", "filesTouched": ["b.swift", "a.swift", " b.swift ", "a.swift", "c.swift"]}"#
        let handoff = try StructuredReply.handoff(from: Data(json.utf8), for: task)
        #expect(handoff.filesTouched == ["b.swift", "a.swift", "c.swift"])
    }

    @Test func unknownOutcomeIsAProblem() {
        let json = #"{"status": "failed", "checks": [{"check": "a", "outcome": "maybe"}]}"#
        let messages = problems { try StructuredReply.handoff(from: Data(json.utf8), for: task) }
        #expect(messages.contains { $0.contains("maybe") })
    }

    // MARK: Findings decoding

    @Test func findingsDecode() throws {
        let json = """
        {"verdict": "changesRequested", "summary": "Two issues", "findings": [
          {"id": "F1", "severity": "Blocker", "title": "Leak", "detail": "d", "file": "a.swift", "line": "42", "taskID": "T1", "verify": "run it"},
          {"id": "F2", "severity": "nit", "title": "Name", "line": 7, "taskId": "T2"}]}
        """
        let report = try StructuredReply.findings(from: "```archipel-findings\n\(json)\n```")
        #expect(report.verdict == .changesRequested)
        #expect(report.findings[0] == ReviewFinding(id: "F1", severity: .blocker, title: "Leak", detail: "d", file: "a.swift", line: 42, taskID: "T1", verify: "run it"))
        #expect(report.findings[1].taskID == "T2")
        #expect(report.findings[1].line == 7)
        #expect(report.findings[1].severity == .nit)
    }

    @Test func passNeedsNoFindings() throws {
        let report = try StructuredReply.findings(from: Data(#"{"verdict": "pass", "summary": "Clean"}"#.utf8))
        #expect(report == ReviewReport(verdict: .pass, summary: "Clean", findings: []))
    }

    @Test func changesRequestedWithoutFindingsIsAProblem() {
        let messages = problems { try StructuredReply.findings(from: Data(#"{"verdict": "changes_requested", "findings": []}"#.utf8)) }
        #expect(messages.count == 1)
        #expect(messages[0].contains("no findings"))
    }

    @Test func missingIdsAreNumberedWhenAllAreMissing() throws {
        let json = #"{"verdict": "changesRequested", "findings": [{"title": "a"}, {"title": "b"}]}"#
        let report = try StructuredReply.findings(from: Data(json.utf8))
        #expect(report.findings.map(\.id) == ["F1", "F2"])
    }

    @Test func someMissingIdsAreAProblem() {
        let json = #"{"verdict": "changesRequested", "findings": [{"id": "F1", "title": "a"}, {"title": "b"}]}"#
        let messages = problems { try StructuredReply.findings(from: Data(json.utf8)) }
        #expect(messages.contains { $0.contains("Finding 2 has no id") })
    }

    @Test func duplicateIdsAndMissingTitlesAreProblems() {
        let json = #"{"verdict": "changesRequested", "findings": [{"id": "F1", "title": "a"}, {"id": "F1"}]}"#
        let messages = problems { try StructuredReply.findings(from: Data(json.utf8)) }
        #expect(messages.contains { $0.contains("F1 is used more than once") })
        #expect(messages.contains { $0.contains("Finding F1 has no title") })
    }

    @Test func unknownVerdictAndSeverityAreProblems() {
        let json = #"{"verdict": "lgtm", "findings": [{"id": "F1", "title": "a", "severity": "huge"}]}"#
        let messages = problems { try StructuredReply.findings(from: Data(json.utf8)) }
        #expect(messages.contains { $0.contains("lgtm") })
        #expect(messages.contains { $0.contains("huge") })
    }
}
