import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorModelTests {
    func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }

    func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try decoder().decode(type, from: Data(json.utf8))
    }

    @Test func aRunHoldsItsConversationsUntilItIsOver() {
        var run = OrchestratorRun(goal: "g")
        run.phase = .executing
        run.agentSessions = [
            RunAgentSession(role: .planner, agent: .claude, agentSessionID: "plan", endedAt: orchestratorEpoch),
            RunAgentSession(role: .worker, agent: .codex, agentSessionID: "work"),
            RunAgentSession(role: .reviewer, agent: .claude),
        ]
        #expect(run.conversationsInUse(by: .claude) == ["plan"])
        #expect(run.conversationsInUse(by: .codex) == ["work"])
        run.phase = .completed
        #expect(run.conversationsInUse(by: .claude).isEmpty)
    }

    @Test func fullRunRoundTrips() throws {
        let run = makeFullRun()
        let back = try decoder().decode(OrchestratorRun.self, from: encoder().encode(run))
        #expect(back == run)
    }

    @Test func everyPayloadCaseRoundTrips() throws {
        let phases: [RunPhase] = [
            .planning, .awaitingPlanApproval, .executing, .reviewing(milestoneID: "M1"),
            .replanning(.milestoneFinished("M1")), .replanning(.taskFailed("T1")), .replanning(.taskBlocked("T1")),
            .replanning(.userRequested), .finalReview, .completed, .stopped,
        ]
        let holds: [RunHold] = [
            .userPaused, .interrupted, .blocker(taskID: "T1", question: "q"), .signOff(milestoneID: "M1"),
            .stalled(taskID: "T1"), .limit(.sessions), .limit(.replans), .limit(.replansWithoutProgress), .limit(.tasks),
            .reviewCapReached(milestoneID: "M1"), .reviewCapReached(milestoneID: nil), .checkFailed(taskID: "T1"),
            .checkpointFailed(taskID: "T1", message: "m"),
            .agentUnavailable(role: .planner, message: "m"), .agentUnavailable(role: .worker, message: "m"),
            .plannerNeedsUser(question: "q"),
        ]
        for phase in phases {
            #expect(try decoder().decode(RunPhase.self, from: encoder().encode(phase)) == phase)
        }
        for hold in holds {
            #expect(try decoder().decode(RunHold.self, from: encoder().encode(hold)) == hold)
        }
    }

    @Test func whatNewerRunsKeepRoundTrips() throws {
        for trigger in [ReplanTrigger.userRequested, .changesRequested("Use SQLite\nnot JSON")] {
            #expect(try decoder().decode(ReplanTrigger.self, from: encoder().encode(trigger)) == trigger)
        }
        let hold = RunHold.branchChanged(expected: "feature", current: "")
        #expect(try decoder().decode(RunHold.self, from: encoder().encode(hold)) == hold)
        let failure = AttemptFailure.checkpointRejected("lint failed")
        #expect(try decoder().decode(AttemptFailure.self, from: encoder().encode(failure)) == failure)
        var run = OrchestratorRun(goal: "g", notes: [RunNote(date: orchestratorEpoch, message: "m", taskID: "T1")], createdAt: orchestratorEpoch, branch: "feature")
        run.counters.commits = 2
        #expect(try decoder().decode(OrchestratorRun.self, from: encoder().encode(run)) == run)
    }

    @Test func aRunFromBeforeBranchesAndNotesOfTasksStillLoads() throws {
        let run = try decode(OrchestratorRun.self, """
        {"id":"\(UUID())","createdAt":"2025-01-01T00:00:00Z","counters":{"replans":1},"notes":[{"date":"2025-01-01T00:00:00Z","message":"old"}]}
        """)
        #expect(run.branch == nil && run.counters.commits == nil)
        #expect(run.notes.map(\.taskID) == [nil])
    }

    @Test func rolesEncodeAsObjectKeyedByRoleName() throws {
        let settings = RunSettings(roles: [.planner: RoleAssignment(agent: .claude, model: "opus")])
        let object = try #require(JSONSerialization.jsonObject(with: encoder().encode(settings)) as? [String: Any])
        let roles = try #require(object["roles"] as? [String: Any])
        #expect(Set(roles.keys) == ["planner"])
        let planner = try #require(roles["planner"] as? [String: Any])
        #expect(planner["agent"] as? String == "claude")
        #expect(try decoder().decode(RunSettings.self, from: encoder().encode(settings)) == settings)
    }

    @Test func unknownRoleKeyIsSkipped() throws {
        let json = #"{"roles": {"planner": {"agent": "claude"}, "architect": {"agent": "codex"}}}"#
        let settings = try decode(RunSettings.self, json)
        #expect(settings.roles.keys.sorted { $0.rawValue < $1.rawValue } == [.planner])
    }

    @Test func unknownStringEnumsUseTheirFallbacks() throws {
        #expect(try decode(TaskKind.self, #""wat""#) == .readOnly)
        #expect(try decode(TaskStatus.self, #""wat""#) == .blocked)
        #expect(try decode(HandoffStatus.self, #""wat""#) == .blocked)
        #expect(try decode(CheckOutcome.self, #""wat""#) == .notRun)
        #expect(try decode(ReviewVerdict.self, #""wat""#) == .changesRequested)
        #expect(try decode(FindingSeverity.self, #""wat""#) == .major)
        #expect(try decode(RunRole.self, #""wat""#) == .reviewer)
        #expect(try decode(RunAutonomy.self, #""wat""#) == .askEverything)
        #expect(try decode(RunEffort.self, #""wat""#) == .balanced)
        #expect(try decode(CheckpointMode.self, #""wat""#) == .snapshots)
        #expect(try decode(RunLimitKind.self, #""wat""#) == .sessions)
        #expect(try decode(TaskStatus.self, #""done""#) == .done)
    }

    @Test func unknownKindsUseTheirFallbacks() throws {
        #expect(try decode(RunPhase.self, #"{"kind": "teleporting"}"#) == .stopped)
        #expect(try decode(ReplanTrigger.self, #"{"kind": "teleporting", "id": "T1"}"#) == .userRequested)
        #expect(try decode(RunHold.self, #"{"kind": "teleporting", "taskID": "T1"}"#) == .userPaused)
        #expect(try decode(TaskOrigin.self, #"{"kind": "teleporting"}"#) == .user)
        #expect(try decode(AttemptFailure.self, #"{"kind": "teleporting"}"#) == .turnFailed("Unknown failure: teleporting"))
    }

    @Test func holdFromNewerBuildStillHoldsTheRun() throws {
        let json = """
        {"id": "\(UUID().uuidString)", "createdAt": "2023-11-14T22:13:20Z", "hold": {"kind": "needsCoffee"}}
        """
        let run = try decode(OrchestratorRun.self, json)
        #expect(run.hold != nil)
    }

    @Test func fileMissingOptionalFieldsDecodes() throws {
        let id = UUID()
        let json = """
        {"id": "\(id.uuidString)", "goal": "g", "createdAt": "2023-11-14T22:13:20Z",
         "phase": {"kind": "executing"},
         "plan": {"milestones": [{"id": "M1", "tasks": [{"id": "T1"}]}]},
         "attempts": [{"taskID": "T1", "sessionID": "\(UUID().uuidString)", "startedAt": "2023-11-14T22:13:20Z"}]}
        """
        let run = try decode(OrchestratorRun.self, json)
        #expect(run.id == id)
        #expect(run.formatVersion == OrchestratorRun.baseFormatVersion)
        #expect(run.phase == .executing)
        #expect(run.hold == nil)
        #expect(run.revisions.isEmpty && run.reviews.isEmpty && run.agentSessions.isEmpty && run.notes.isEmpty)
        #expect(run.plan.milestones[0].tasks[0].status == .pending)
        #expect(run.plan.milestones[0].tasks[0].dependsOn.isEmpty)
        #expect(run.settings.requiresPlanApproval)
        #expect(run.settings.limits == .defaults(for: .balanced))
        #expect(run.attempts[0].handoff == nil)
    }

    @Test func engineFieldsRoundTripAndDefaultWhenAbsent() throws {
        var run = makeFullRun()
        run.planProblems = ["p"]
        run.draftEdited = true
        run.newerProposalAvailable = true
        run.pendingCheckpoint = PendingCheckpoint(taskID: "T1", index: 2, message: "T1: Model")
        run.plan.milestones[0].awaitsSignOff = true
        run.plan.milestones[1].isFinalFixes = true
        run.attempts[0].isContinuation = true
        run.agentSessions[0].resumedAgentSessionID = "old"
        run.agentSessions[0].repairPrompts = 1
        run.agentSessions[0].awaitingReply = true
        run.agentSessions[0].isReady = true
        run.agentSessions[0].heldPrompt = .repair(.handoff, problems: ["p"])
        run.agentSessions[0].repliesReceived = 3
        run.attempts[0].planRevision = 2
        #expect(try decoder().decode(OrchestratorRun.self, from: encoder().encode(run)) == run)

        let json = """
        {"id": "\(UUID().uuidString)", "createdAt": "2023-11-14T22:13:20Z",
         "plan": {"milestones": [{"id": "M1"}]},
         "attempts": [{"taskID": "T1", "sessionID": "\(UUID().uuidString)", "startedAt": "2023-11-14T22:13:20Z"}],
         "agentSessions": [{"id": "\(UUID().uuidString)", "agent": "claude", "startedAt": "2023-11-14T22:13:20Z"}],
         "pendingCheckpoint": {"taskID": "T1"}}
        """
        let old = try decode(OrchestratorRun.self, json)
        #expect(old.planProblems.isEmpty && !old.draftEdited && !old.newerProposalAvailable)
        // A request read back from disk is never assumed to still be out.
        #expect(old.pendingCheckpoint == PendingCheckpoint(taskID: "T1", index: 0, message: "", isRequested: false))
        #expect(!old.plan.milestones[0].awaitsSignOff && !old.plan.milestones[0].isFinalFixes)
        #expect(!old.attempts[0].isContinuation)
        #expect(old.agentSessions[0].resumedAgentSessionID == nil)
        #expect(old.agentSessions[0].repairPrompts == 0 && !old.agentSessions[0].awaitingReply)
        #expect(!old.agentSessions[0].isReady && old.agentSessions[0].heldPrompt == nil && old.agentSessions[0].repliesReceived == 0)
        #expect(old.attempts[0].planRevision == 0)
    }

    @Test func everyPromptRequestRoundTrips() throws {
        let prompts: [PromptRequest] = [
            .planner, .worker(taskID: "T1"), .reviewer(milestoneID: "M1", from: "a", to: "b"),
            .reviewer(milestoneID: nil, from: "a", to: "b"), .replanner(.taskFailed("T1")),
            .repair(.findings, problems: ["x", "y"]), .resume(taskID: "T1", sameSession: true, startCheckpoint: "a"),
            .resume(taskID: "T2", sameSession: false, startCheckpoint: nil),
        ]
        for prompt in prompts {
            #expect(try decoder().decode(PromptRequest.self, from: encoder().encode(prompt)) == prompt)
        }
        // A held prompt this build cannot read is dropped rather than guessed.
        let json = #"{"id": "\#(UUID().uuidString)", "agent": "claude", "startedAt": "2023-11-14T22:13:20Z", "heldPrompt": {"kind": "teleport"}}"#
        #expect(try decode(RunAgentSession.self, json).heldPrompt == nil)
    }

    @Test func severityIsOrdered() {
        #expect(FindingSeverity.blocker > .major)
        #expect(FindingSeverity.major >= .major)
        #expect(FindingSeverity.nit < .minor)
        #expect(RunEffort.economy < .balanced && RunEffort.balanced < .thorough)
    }

    @Test func limitDefaults() throws {
        let limits = RunLimits()
        #expect(limits.attemptsPerTask == 2)
        #expect(limits.repairPromptsPerTurn == 2)
        #expect(limits.reviewRounds == 2)
        #expect(limits.replansWithoutProgress == 2)
        #expect(limits.replansPerRun == 10)
        #expect(limits.tasksPerPlan == 60)
        #expect(limits.sessionsPerRun == 80)
        #expect(limits.parallelReaders == 3)
        #expect(limits.stallSeconds == 900)
        #expect(limits.taskSeconds == 3600)
        #expect(limits.sessionStartSeconds == 120)
        #expect(limits.checkpointSeconds == 120)
        #expect(try decode(RunLimits.self, "{}") == limits)
        #expect(RunLimits.defaults(for: .economy).reviewRounds == 2)
        #expect(RunLimits.defaults(for: .balanced).reviewRounds == 2)
        #expect(RunLimits.defaults(for: .thorough).reviewRounds == 3)
        #expect(RunSettings(effort: .thorough).limits.reviewRounds == 3)
    }

    @Test func displayTitle() {
        #expect(OrchestratorRun(title: "Mine", goal: "g").displayTitle == "Mine")
        #expect(OrchestratorRun(title: "  ", goal: "  first line \nsecond").displayTitle == "first line")
        #expect(OrchestratorRun(goal: "\n\n  later line").displayTitle == "later line")
        #expect(OrchestratorRun(goal: "  ").displayTitle == "New Run")
        let long = OrchestratorRun(goal: String(repeating: "word ", count: 40)).displayTitle
        #expect(long.hasSuffix("…") && long.count <= 61)
    }

    @Test func progressIgnoresDroppedTasks() {
        let run = makeFullRun()
        // T1 done; T2..T5 and T7 live; T6 dropped.
        #expect(run.progress.done == 1)
        #expect(run.progress.total == 6)
        #expect(OrchestratorRun(goal: "g").progress.total == 0)
    }

    @Test func isActive() {
        var run = OrchestratorRun(goal: "g")
        #expect(run.isActive)
        run.hold = .userPaused
        #expect(run.isActive)
        for phase in [RunPhase.completed, .stopped] {
            run.phase = phase
            #expect(!run.isActive)
        }
        run.phase = .reviewing(milestoneID: "M1")
        #expect(run.isActive)
    }

    @Test func latestHandoffSkipsAttemptsWithoutOne() {
        var run = OrchestratorRun(goal: "g")
        run.attempts = [
            TaskAttempt(taskID: "T1", number: 1, handoff: Handoff(status: .failed, summary: "first")),
            TaskAttempt(taskID: "T1", number: 2, handoff: Handoff(status: .done, summary: "second")),
            TaskAttempt(taskID: "T1", number: 3, failure: .timedOut),
            TaskAttempt(taskID: "T2", number: 1, handoff: Handoff(status: .done, summary: "other")),
        ]
        #expect(run.attempts(for: "T1").count == 3)
        #expect(run.latestHandoff(for: "T1")?.summary == "second")
        #expect(run.latestHandoff(for: "T9") == nil)
    }

    @Test func planLookupsAndHandoffChecks() {
        let plan = makeFullRun().plan
        #expect(plan.allTasks.count == 7)
        #expect(plan.task(id: "T2")?.kind == .readOnly)
        #expect(plan.milestone(containing: "T3")?.id == "M1")
        #expect(plan.milestone(containing: "nope") == nil)
        #expect(!plan.isEmpty)
        #expect(Plan().isEmpty)
        #expect(Plan(milestones: [Milestone(id: "M")]).isEmpty)
        #expect(!Handoff(status: .done, checks: [CheckResult(check: "a", outcome: .pass)]).hasFailingCheck)
        #expect(Handoff(status: .done, checks: [CheckResult(check: "a", outcome: .fail)]).hasFailingCheck)
    }
}
