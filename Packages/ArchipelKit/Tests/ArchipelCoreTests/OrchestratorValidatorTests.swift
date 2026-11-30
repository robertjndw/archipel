import Testing
@testable import ArchipelCore

struct OrchestratorValidatorTests {
    let limits = RunLimits()

    func task(_ id: String, deps: [String] = [], checks: [String] = ["check"], kind: TaskKind = .write) -> PlanTask {
        PlanTask(id: id, title: "Title \(id)", instructions: "Do \(id)", kind: kind, dependsOn: deps, acceptanceChecks: checks)
    }

    func plan(_ milestones: [Milestone]) -> Plan { Plan(milestones: milestones) }

    @Test func validPlanHasNoProblems() {
        let p = plan([
            Milestone(id: "M1", tasks: [task("T1"), task("T2", deps: ["T1"])]),
            Milestone(id: "M2", tasks: [task("T3", deps: ["T2", "T1"])]),
        ])
        #expect(PlanValidator.problems(in: p, limits: limits).isEmpty)
    }

    @Test func emptyPlan() {
        #expect(PlanValidator.problems(in: Plan(), limits: limits).count == 1)
        let noTasks = PlanValidator.problems(in: plan([Milestone(id: "M1")]), limits: limits)
        #expect(noTasks.contains { $0.contains("no tasks") })
    }

    @Test func duplicateIds() {
        let p = plan([
            Milestone(id: "M1", tasks: [task("T1"), task("T1")]),
            Milestone(id: "M1", tasks: [task("T2")]),
        ])
        let problems = PlanValidator.problems(in: p, limits: limits)
        #expect(problems.contains { $0.contains("Task id T1") })
        #expect(problems.contains { $0.contains("Milestone id M1") })
    }

    @Test func emptyIds() {
        let p = plan([Milestone(id: "", tasks: [task("")])])
        let problems = PlanValidator.problems(in: p, limits: limits)
        #expect(problems.contains { $0.contains("Milestone 1 has no id") })
        #expect(problems.contains { $0.contains("has no id") && $0.contains("Task 1") })
    }

    @Test func unknownAndSelfDependency() {
        let p = plan([Milestone(id: "M1", tasks: [task("T1", deps: ["T1", "T9"])])])
        let problems = PlanValidator.problems(in: p, limits: limits)
        #expect(problems.contains { $0.contains("T1 depends on itself") })
        #expect(problems.contains { $0.contains("T1 depends on T9") })
    }

    @Test func cycleIsReportedOnce() {
        let p = plan([Milestone(id: "M1", tasks: [task("T1", deps: ["T3"]), task("T2", deps: ["T1"]), task("T3", deps: ["T2"])])])
        let problems = PlanValidator.problems(in: p, limits: limits).filter { $0.contains("cycle") }
        #expect(problems.count == 1)
        #expect(problems[0].contains("T1 -> T3 -> T2 -> T1"))
    }

    @Test func dependencyOnALaterMilestone() {
        let p = plan([
            Milestone(id: "M1", tasks: [task("T1", deps: ["T2"])]),
            Milestone(id: "M2", tasks: [task("T2")]),
        ])
        let problems = PlanValidator.problems(in: p, limits: limits)
        #expect(problems.contains { $0.contains("T1") && $0.contains("T2") && $0.contains("later milestone") && $0.contains("M2") })
    }

    @Test func missingFields() {
        let bare = PlanTask(id: "T1")
        let problems = PlanValidator.problems(in: plan([Milestone(id: "M1", tasks: [bare])]), limits: limits)
        #expect(problems.contains { $0.contains("T1 has no title") })
        #expect(problems.contains { $0.contains("T1 has no instructions") })
        #expect(problems.contains { $0.contains("T1 has no acceptance checks") })
    }

    @Test func taskLimit() {
        var small = RunLimits()
        small.tasksPerPlan = 2
        let p = plan([Milestone(id: "M1", tasks: [task("T1"), task("T2"), task("T3")])])
        let problems = PlanValidator.problems(in: p, limits: small)
        #expect(problems.contains { $0.contains("3 tasks") && $0.contains("2") })
    }

    // MARK: Handoff

    let acceptance = ["swift build", "swift test"]

    func handoff(_ status: HandoffStatus = .done, summary: String = "ok", files: [String] = [], blocker: String? = nil, checks: [CheckResult]? = nil) -> Handoff {
        Handoff(
            status: status, summary: summary, filesTouched: files,
            checks: checks ?? acceptance.map { CheckResult(check: $0, outcome: .pass) },
            blocker: blocker
        )
    }

    func problems(_ h: Handoff, kind: TaskKind = .write, checks: [String] = ["swift build", "swift test"]) -> [String] {
        HandoffValidator.problems(in: h, for: PlanTask(id: "T7", kind: kind, acceptanceChecks: checks))
    }

    @Test func validHandoff() {
        #expect(problems(handoff()).isEmpty)
    }

    @Test func blockedNeedsBlocker() {
        #expect(problems(handoff(.blocked, blocker: "  ")).contains { $0.contains("T7") && $0.contains("blocker") })
        #expect(problems(handoff(.blocked, blocker: "Which API?", checks: [])).isEmpty)
    }

    @Test func doneNeedsSummary() {
        #expect(problems(handoff(summary: " ")).contains { $0.contains("summary") })
    }

    @Test func missingCheckResults() {
        let h = handoff(checks: [CheckResult(check: "swift build", outcome: .pass)])
        let found = problems(h)
        #expect(found.count == 1)
        #expect(found[0].contains("swift test"))
    }

    @Test func checksMatchByPositionWhenCountsMatch() {
        let h = handoff(checks: [CheckResult(check: "build passes", outcome: .pass), CheckResult(check: "tests pass", outcome: .pass)])
        #expect(problems(h).isEmpty)
    }

    @Test func checksMatchByTextInAnyOrderWithExtras() {
        let h = handoff(checks: [
            CheckResult(check: "extra", outcome: .pass),
            CheckResult(check: "swift test", outcome: .pass),
            CheckResult(check: "swift build", outcome: .pass),
        ])
        #expect(problems(h).isEmpty)
    }

    @Test func doneWithNotRunIsAProblem() {
        let h = handoff(checks: [CheckResult(check: "swift build", outcome: .pass), CheckResult(check: "swift test", outcome: .notRun)])
        #expect(problems(h).contains { $0.contains("swift test") && $0.contains("notRun") })
    }

    @Test func failedNeedsNothingMore() {
        #expect(problems(handoff(.failed, summary: "", checks: [])).isEmpty)
    }

    @Test func readOnlyTaskMustNotTouchFiles() {
        #expect(problems(handoff(files: ["a.swift"]), kind: .readOnly).contains { $0.contains("T7") && $0.contains("read-only") })
        #expect(problems(handoff(), kind: .readOnly).isEmpty)
    }
}
