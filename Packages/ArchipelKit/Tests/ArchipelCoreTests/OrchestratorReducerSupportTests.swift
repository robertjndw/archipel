import Foundation
import Testing
@testable import ArchipelCore

/// Steps a run through the reducer the way the engine would, checking the invariants after every step.
struct RunDriver {
    var run: OrchestratorRun
    var now = orchestratorEpoch
    private var agentCounter = 0

    init(_ run: OrchestratorRun) {
        self.run = run
    }

    init(goal: String = "Build the thing", settings: RunSettings = RunSettings(autonomy: .handsOff)) {
        run = OrchestratorRun(goal: goal, settings: settings, createdAt: orchestratorEpoch)
    }

    @discardableResult
    mutating func send(_ event: RunEvent, sourceLocation: SourceLocation = #_sourceLocation) -> [RunCommand] {
        let before = run
        let commands = run.reduce(event, now: now)
        now += 60
        #expect(RunInvariants.violations(in: run) == [], sourceLocation: sourceLocation)
        #expect(RunInvariants.violations(from: before, to: run) == [], sourceLocation: sourceLocation)
        if run != before {
            #expect(commands.first == .persist, "state changed without persist first", sourceLocation: sourceLocation)
        } else {
            #expect(!commands.contains(.persist), sourceLocation: sourceLocation)
        }
        #expect(commands.filter { $0 == .persist }.count <= 1, sourceLocation: sourceLocation)
        return commands
    }

    /// Reports every session the commands start as started, with an agent session id unless
    /// `agentIDs` is false. Returns what those events produced.
    @discardableResult
    mutating func startSessions(_ commands: [RunCommand], agentIDs: Bool = true, sourceLocation: SourceLocation = #_sourceLocation) -> [RunCommand] {
        var out: [RunCommand] = []
        for launch in commands.launches {
            agentCounter += 1
            let agentID = agentIDs ? (launch.resumeAgentSessionID ?? "agent-\(agentCounter)") : nil
            out += send(.sessionStarted(launch.sessionID, AgentSessionInfo(agentSessionID: agentID)), sourceLocation: sourceLocation)
        }
        return out
    }

    func session(of taskID: String) -> UUID {
        run.attempts(for: taskID).last!.sessionID
    }

    var plannerSession: UUID? {
        run.agentSessions.last { $0.role == .planner && $0.endedAt == nil }?.id
    }

    var reviewerSession: UUID? {
        run.agentSessions.last { $0.role == .reviewer && $0.endedAt == nil }?.id
    }

    func task(_ id: String) -> PlanTask { run.plan.task(id: id)! }

    /// Ends the task's turn with a handoff (passing by default); a write task's checkpoint follows.
    @discardableResult
    mutating func finish(_ taskID: String, _ handoff: Handoff? = nil, sourceLocation: SourceLocation = #_sourceLocation) -> [RunCommand] {
        let handoff = handoff ?? passing(task(taskID))
        var out = send(.turnEnded(session(of: taskID), .handoff(handoff)), sourceLocation: sourceLocation)
        if out.contains(where: { if case .recordCheckpoint(taskID, _, _) = $0 { true } else { false } }) {
            out += send(.checkpointRecorded(taskID: taskID, sha: "sha-\(taskID)"), sourceLocation: sourceLocation)
        }
        return out
    }

    /// From a new run to execution, through a proposal, approval and the base checkpoint. Returns the
    /// commands that started the first tasks, with their sessions already reported started.
    @discardableResult
    mutating func approve(_ plan: Plan, sourceLocation: SourceLocation = #_sourceLocation) -> [RunCommand] {
        startSessions(send(.start, sourceLocation: sourceLocation), sourceLocation: sourceLocation)
        send(.turnEnded(plannerSession!, .plan(PlanProposal(plan: plan))), sourceLocation: sourceLocation)
        send(.approvePlan, sourceLocation: sourceLocation)
        let started = send(.checkpointRecorded(taskID: nil, sha: "base"), sourceLocation: sourceLocation)
        startSessions(started, sourceLocation: sourceLocation)
        return started
    }

    /// Ends the open reviewer's turn with a report.
    @discardableResult
    mutating func review(_ report: ReviewReport, sourceLocation: SourceLocation = #_sourceLocation) -> [RunCommand] {
        send(.turnEnded(reviewerSession!, .review(report)), sourceLocation: sourceLocation)
    }
}

func passing(_ task: PlanTask, deviations: [String] = [], concerns: [String] = []) -> Handoff {
    Handoff(
        status: .done,
        summary: "Did \(task.id)",
        deviations: deviations,
        concerns: concerns,
        checks: task.acceptanceChecks.map { CheckResult(check: $0, outcome: .pass) }
    )
}

func failingCheck(_ task: PlanTask) -> Handoff {
    Handoff(
        status: .done,
        summary: "Did \(task.id)",
        checks: task.acceptanceChecks.map { CheckResult(check: $0, command: "make test", outcome: .fail, detail: "1 failure") }
    )
}

func settings(_ autonomy: RunAutonomy, approval: Bool = true, _ adjust: (inout RunLimits) -> Void = { _ in }) -> RunSettings {
    var limits = RunLimits()
    adjust(&limits)
    return RunSettings(autonomy: autonomy, requiresPlanApproval: approval, limits: limits)
}

extension Array where Element == RunCommand {
    var launches: [SessionLaunch] {
        compactMap { if case .startSession(let launch) = $0 { launch } else { nil } }
    }

    var prompts: [PromptRequest] {
        compactMap { if case .sendPrompt(_, let prompt) = $0 { prompt } else { nil } }
    }

    var startedTasks: [String] {
        launches.compactMap(\.taskID)
    }

    var ended: [UUID] {
        compactMap { if case .endSession(let id) = $0 { id } else { nil } }
    }

    var cancelled: [UUID] {
        compactMap { if case .cancelTurn(let id) = $0 { id } else { nil } }
    }

    var checkpoints: [String] {
        compactMap { if case .recordCheckpoint(let taskID, _, _) = $0 { taskID } else { nil } }
    }
}

struct OrchestratorReducerSupportTests {
    @Test func sessionIDsAreDeterministicAndDistinct() {
        let run = OrchestratorRun(goal: "g")
        let ids = (1...200).map { run.sessionID(ordinal: $0) }
        #expect(Set(ids).count == 200)
        #expect(!ids.contains(run.id))
        #expect(run.sessionID(ordinal: 7) == run.sessionID(ordinal: 7))
    }

    @Test func invariantsCatchBrokenRuns() {
        var run = executingRun(makePlan(("M1", [makeTask("T1", status: .done), makeTask("T2", status: .running)])))
        let problems = RunInvariants.violations(in: run)
        #expect(problems.contains { $0.contains("T1") && $0.contains("checkpoint") })
        #expect(problems.contains { $0.contains("T2") && $0.contains("running") })

        let before = run
        run.plan.milestones[0].tasks[0].status = .pending
        #expect(RunInvariants.violations(from: before, to: run).contains { $0.contains("T1") })
    }
}
