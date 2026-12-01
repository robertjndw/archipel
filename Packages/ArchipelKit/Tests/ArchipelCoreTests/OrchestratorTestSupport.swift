import Foundation
@testable import ArchipelCore

/// Whole seconds only: the store writes ISO-8601 dates, which drop fractions.
let orchestratorEpoch = Date(timeIntervalSince1970: 1_700_000_000)

func makeFullRun() -> OrchestratorRun {
    let sessionID = UUID()
    let tasks = [
        PlanTask(id: "T1", title: "Model", instructions: "Write it", dependsOn: [], acceptanceChecks: ["builds"], status: .done),
        PlanTask(id: "T2", title: "Survey", kind: .readOnly, dependsOn: ["T1"], status: .running),
        PlanTask(id: "T3", status: .interrupted, origin: .fix(round: 1, findingIDs: ["F1", "F2"])),
        PlanTask(id: "T4", status: .failed, origin: .user),
        PlanTask(id: "T5", status: .blocked),
        PlanTask(id: "T6", status: .dropped),
        PlanTask(id: "T7"),
    ]
    let plan = Plan(
        summary: "Do it",
        context: "Use Swift 6",
        milestones: [
            Milestone(id: "M1", title: "First", goal: "g", tasks: tasks, checkpoint: MilestoneCheckpoint(base: "a", head: "b"), isReviewed: true),
            Milestone(id: "M2"),
        ]
    )
    let handoff = Handoff(
        status: .done,
        summary: "ok",
        deviations: ["d"],
        concerns: ["c"],
        filesTouched: ["a.swift"],
        checks: [
            CheckResult(check: "builds", command: "swift build", outcome: .pass, detail: "fine"),
            CheckResult(check: "lint", outcome: .notRun),
        ],
        blocker: nil
    )
    let failures: [AttemptFailure] = [
        .processExited, .turnFailed("t"), .malformedOutput("m"), .maxTokens, .refusal, .cancelled, .timedOut, .signInRequired,
    ]
    var attempts = [TaskAttempt(taskID: "T1", number: 1, sessionID: sessionID, startCheckpoint: "a", endCheckpoint: "b", handoff: handoff, startedAt: orchestratorEpoch, endedAt: orchestratorEpoch)]
    attempts += failures.enumerated().map {
        TaskAttempt(taskID: "T2", number: $0.offset + 1, sessionID: UUID(), failure: $0.element, startedAt: orchestratorEpoch)
    }
    return OrchestratorRun(
        title: "Custom",
        goal: "Ship the thing\nwith details",
        settings: RunSettings(
            autonomy: .handsOff,
            requiresPlanApproval: false,
            roles: [
                .planner: RoleAssignment(agent: .claude, model: "opus", thoughtLevel: "high"),
                .worker: RoleAssignment(agent: .codex),
            ],
            effort: .thorough,
            checkpointMode: .commits
        ),
        phase: .replanning(.taskBlocked("T5")),
        hold: .agentUnavailable(role: .reviewer, message: "gone"),
        plan: plan,
        proposedPlan: Plan(summary: "orig"),
        planRevision: 2,
        revisions: [PlanRevisionNote(revision: 1, date: orchestratorEpoch, trigger: .milestoneFinished("M1"), rationale: "r", addedTaskIDs: ["T7"], droppedTaskIDs: ["T6"], changedTaskIDs: ["T3"])],
        attempts: attempts,
        reviews: [ReviewRound(
            milestoneID: "M1", round: 1, sessionID: UUID(), fromCheckpoint: "a", toCheckpoint: "b",
            verdict: .changesRequested, summary: "s",
            findings: [ReviewFinding(id: "F1", severity: .blocker, title: "t", detail: "d", file: "a.swift", line: 3, taskID: "T1", verify: "run", fixTaskID: "T3")]
        ), ReviewRound(milestoneID: nil, verdict: .pass)],
        agentSessions: [RunAgentSession(role: .planner, agent: .claude, agentSessionID: "x", resolvedModel: "opus", resolvedMode: "plan", startedAt: orchestratorEpoch, endedAt: orchestratorEpoch)],
        baseCheckpoint: "base",
        counters: RunCounters(sessionsStarted: 3, replans: 1, replansSinceProgress: 1, reportedCost: 1.5, costCurrency: "USD"),
        notes: [RunNote(date: orchestratorEpoch, message: "used default model")],
        createdAt: orchestratorEpoch,
        finishedAt: orchestratorEpoch
    )
}
