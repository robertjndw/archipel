import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorRolePromptsTests {
    let limits = RunLimits()
    let worktree = "/tmp/work tree"

    static let t1 = PlanTask(id: "T1", title: "Model", instructions: "Write the model", acceptanceChecks: ["swift build"], status: .done)
    static let t2 = PlanTask(id: "T2", title: "Add the API client", instructions: "Write the client", dependsOn: ["T1"], acceptanceChecks: ["swift test --filter Client", "no warnings"])
    static let t3 = PlanTask(id: "T3", title: "Survey", instructions: "Look", kind: .readOnly, acceptanceChecks: ["a list"])

    func makeRun() -> OrchestratorRun {
        let plan = Plan(summary: "Build a client", context: "Swift 6 only", milestones: [
            Milestone(id: "M1", title: "Core", goal: "Core compiles", tasks: [Self.t1, Self.t2]),
            Milestone(id: "M2", title: "Extras", goal: "Extras", tasks: [Self.t3]),
        ])
        var run = OrchestratorRun(goal: "Ship the API client", plan: plan)
        run.attempts = [TaskAttempt(
            taskID: "T1",
            handoff: Handoff(status: .done, summary: "Model written\nsecond line", deviations: ["used a struct"], checks: [CheckResult(check: "swift build", outcome: .pass)]),
            endedAt: orchestratorEpoch
        )]
        run.reviews = [ReviewRound(milestoneID: "M1", findings: [ReviewFinding(id: "F1", severity: .major, title: "Leaky cache", file: "Cache.swift", line: 9)])]
        return run
    }

    func assertClean(_ prompt: String) {
        #expect(!prompt.contains("\u{2014}"))
        #expect(!prompt.contains("\u{2013}"))
    }

    @Test func markers() {
        #expect(RolePrompts.marker(for: .planner) == "[archipel:planner]")
        #expect(RolePrompts.marker(for: .worker) == "[archipel:worker]")
        #expect(RolePrompts.marker(for: .reviewer) == "[archipel:reviewer]")
    }

    @Test func planner() {
        let prompt = RolePrompts.planner(goal: "Ship the API client", worktreePath: worktree, branch: "feat/x", limits: limits)
        #expect(prompt.hasPrefix("[archipel:planner]\n"))
        #expect(prompt.contains("Ship the API client"))
        #expect(prompt.contains(worktree))
        #expect(prompt.contains("feat/x"))
        #expect(prompt.contains("```archipel-plan"))
        #expect(prompt.contains("at most \(limits.tasksPerPlan) tasks") || prompt.contains("At most \(limits.tasksPerPlan) tasks"))
        #expect(prompt.contains("needsUser"))
        assertClean(prompt)
        #expect(!RolePrompts.planner(goal: "g", worktreePath: worktree, branch: nil, limits: limits).contains("Branch:"))
    }

    @Test func replanner() {
        let run = makeRun()
        let prompt = RolePrompts.replanner(run: run, trigger: .taskFailed("T2"), worktreePath: worktree, headCheckpoint: "abc123")
        #expect(prompt.hasPrefix("[archipel:planner]\n"))
        #expect(prompt.contains("T2 (Add the API client) failed"))
        #expect(prompt.contains("abc123"))
        #expect(prompt.contains("T1: Model"))
        #expect(prompt.contains("[done, write]"))
        #expect(prompt.contains("used a struct"))
        #expect(prompt.contains("F1"))
        #expect(prompt.contains("Leaky cache"))
        #expect(prompt.contains("Swift 6 only"))
        #expect(prompt.contains("rationale"))
        #expect(prompt.contains("```archipel-plan"))
        assertClean(prompt)
    }

    @Test func replannerSummarisesOlderHandoffs() {
        var run = makeRun()
        run.revisions = [PlanRevisionNote(revision: 1, date: orchestratorEpoch.addingTimeInterval(60))]
        let prompt = RolePrompts.replanner(run: run, trigger: .userRequested, worktreePath: worktree, headCheckpoint: nil)
        #expect(prompt.contains("Earlier handoffs, in brief"))
        #expect(prompt.contains("T1: Model: Model written"))
        #expect(!prompt.contains("used a struct"))
    }

    @Test func worker() {
        let run = makeRun()
        let prompt = RolePrompts.worker(task: Self.t2, run: run, worktreePath: worktree)
        #expect(prompt.hasPrefix("[archipel:worker]\n"))
        #expect(prompt.contains("T2: Add the API client"))
        #expect(prompt.contains("Write the client"))
        #expect(prompt.contains("1. swift test --filter Client"))
        #expect(prompt.contains("2. no warnings"))
        #expect(prompt.contains("Swift 6 only"))
        #expect(prompt.contains("- T1 (Model): Model written"))
        #expect(!prompt.contains("second line"))
        #expect(prompt.contains("Do not commit, push, switch branches or open pull requests"))
        #expect(prompt.contains("```archipel-handoff"))
        #expect(prompt.contains("blocked"))
        #expect(!prompt.contains("read-only task"))
        assertClean(prompt)
    }

    @Test func readOnlyWorker() {
        let prompt = RolePrompts.worker(task: Self.t3, run: makeRun(), worktreePath: worktree)
        #expect(prompt.contains("read-only task: change no files"))
    }

    @Test func reviewerForAMilestone() {
        let run = makeRun()
        let prompt = RolePrompts.reviewer(milestone: run.plan.milestones[0], run: run, worktreePath: worktree, fromCheckpoint: "aaa", toCheckpoint: "bbb")
        #expect(prompt.hasPrefix("[archipel:reviewer]\n"))
        #expect(prompt.contains("git diff aaa bbb"))
        #expect(prompt.contains("Core compiles"))
        #expect(prompt.contains("T1: Model"))
        #expect(prompt.contains("T2: Add the API client"))
        #expect(prompt.contains("Model written"))
        #expect(!prompt.contains("T3: Survey"))
        #expect(prompt.contains("```archipel-findings"))
        assertClean(prompt)
    }

    @Test func finalReviewCoversEveryTask() {
        let run = makeRun()
        let prompt = RolePrompts.reviewer(milestone: nil, run: run, worktreePath: worktree, fromCheckpoint: "aaa", toCheckpoint: "bbb")
        #expect(prompt.contains("final review"))
        #expect(prompt.contains("T1: Model"))
        #expect(prompt.contains("T3: Survey"))
        assertClean(prompt)
    }

    @Test func repair() {
        let prompt = RolePrompts.repair(kind: .handoff, problems: ["Task T2 has no summary.", "Second problem."])
        #expect(prompt.hasPrefix("Your last reply could not be used:"))
        #expect(prompt.contains("- Task T2 has no summary."))
        #expect(prompt.contains("- Second problem."))
        #expect(prompt.hasSuffix("Reply again with only the corrected `archipel-handoff` block."))
        assertClean(prompt)
    }

    @Test func resume() {
        let run = makeRun()
        let same = RolePrompts.resume(task: Self.t2, run: run, sameSession: true, startCheckpoint: "ccc")
        #expect(same.hasPrefix("[archipel:worker]\n"))
        #expect(same.contains("interrupted"))
        #expect(same.contains("git diff ccc"))
        #expect(same.contains("archipel-handoff"))
        #expect(!same.contains("Write the client"))
        let fresh = RolePrompts.resume(task: Self.t2, run: run, sameSession: false, startCheckpoint: nil)
        #expect(fresh.contains("Write the client"))
        #expect(fresh.contains("1. swift test --filter Client"))
        #expect(!fresh.contains("git diff ccc"))
        assertClean(same)
        assertClean(fresh)
    }

    @Test func displayLines() {
        #expect(RolePrompts.displayLine(for: .worker, task: Self.t2, milestone: nil) == "Task T2: Add the API client")
        #expect(RolePrompts.displayLine(for: .reviewer, task: nil, milestone: Milestone(id: "M1", title: "Core")) == "Review M1: Core")
        #expect(RolePrompts.displayLine(for: .reviewer, task: nil, milestone: nil) == "Final review")
        #expect(!RolePrompts.displayLine(for: .planner, task: nil, milestone: nil).isEmpty)
    }
}
