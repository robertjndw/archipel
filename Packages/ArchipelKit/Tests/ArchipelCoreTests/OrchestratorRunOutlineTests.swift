import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorRunOutlineTests {
    func task(_ id: String, _ status: TaskStatus = .pending, kind: TaskKind = .write, origin: TaskOrigin = .plan) -> PlanTask {
        PlanTask(id: id, title: "Task \(id)", kind: kind, status: status, origin: origin)
    }

    func run(
        phase: RunPhase = .executing,
        hold: RunHold? = nil,
        milestones: [Milestone],
        reviews: [ReviewRound] = [],
        revisions: [PlanRevisionNote] = []
    ) -> OrchestratorRun {
        OrchestratorRun(goal: "g", phase: phase, hold: hold, plan: Plan(milestones: milestones), revisions: revisions, reviews: reviews)
    }

    func row(_ outline: RunOutline, _ id: RunItemID) -> RunOutline.Row? {
        outline.allRows.first { $0.id == id }
    }

    func statuses(_ tasks: [PlanTask]) -> [RunItemStatus?] {
        let outline = RunOutline(run(milestones: [Milestone(id: "M1", tasks: tasks)]))
        return tasks.map { t in row(outline, .task(t.id))?.status }
    }

    @Test func thePlannerRowRestsUntilThereIsAGoalAndNeedsTheUserWhileItAsks() {
        var new = OrchestratorRun(goal: "")
        #expect(RunOutline(new).allRows == [RunOutline.Row(id: .planner, title: "Planner", status: .queued, symbolName: "sparkles")])
        new.goal = "Add offline mode"
        #expect(row(RunOutline(new), .planner)?.status == .working)
        #expect(row(RunOutline(new, plannerAsks: true), .planner)?.status == .needsUser(.question))
        new.hold = .interrupted
        #expect(row(RunOutline(new), .planner)?.status == .interrupted)
    }

    @Test func taskStatusMapping() {
        let all: [(TaskStatus, RunItemStatus)] = [
            (.pending, .queued), (.running, .working), (.done, .done),
            (.failed, .failed), (.blocked, .blocked), (.interrupted, .interrupted),
        ]
        #expect(statuses(all.enumerated().map { task("T\($0.offset)", $0.element.0) }) == all.map { $0.1 })
    }

    @Test func droppedTasksAreHiddenAndNotCounted() {
        let outline = RunOutline(run(milestones: [
            Milestone(id: "M1", title: "First", tasks: [task("T1", .done), task("T2", .dropped), task("T3")]),
        ]))
        #expect(row(outline, .task("T2")) == nil)
        #expect(outline.sections[1].progress == "1/2")
    }

    @Test func holdMakesTheNamedTaskNeedUser() {
        let tasks = [task("T1", .running), task("T2", .blocked), task("T3")]
        let holds: [RunHold] = [
            .blocker(taskID: "T2", question: "q"), .stalled(taskID: "T2"),
            .checkFailed(taskID: "T2"), .checkpointFailed(taskID: "T2", message: "m"),
        ]
        for hold in holds {
            let outline = RunOutline(run(hold: hold, milestones: [Milestone(id: "M1", tasks: tasks)]))
            #expect(row(outline, .task("T2"))?.status == .needsUser(.question))
            #expect(row(outline, .task("T1"))?.status == .working)
            #expect(row(outline, .task("T3"))?.status == .queued)
        }
    }

    @Test func taskDetails() {
        let outline = RunOutline(run(milestones: [Milestone(id: "M1", tasks: [
            task("T1", origin: .fix(round: 1, findingIDs: ["F1"])),
            task("T2", kind: .readOnly),
            task("T3", origin: .user),
            task("T4"),
        ])]))
        #expect(row(outline, .task("T1"))?.detail == "fix")
        #expect(row(outline, .task("T2"))?.detail == "read-only")
        #expect(row(outline, .task("T3"))?.detail == nil)
        #expect(row(outline, .task("T4"))?.detail == nil)
        #expect(row(outline, .task("T1"))?.symbolName == nil)
    }

    @Test func sectionOrderAndTitles() {
        let outline = RunOutline(run(
            phase: .finalReview,
            milestones: [
                Milestone(id: "M1", title: "First", tasks: [task("T1", .done)]),
                Milestone(id: "M2", tasks: [task("T2")]),
            ],
            reviews: [
                ReviewRound(milestoneID: "M1", round: 1, verdict: .pass),
                ReviewRound(milestoneID: nil, round: 1),
            ],
            revisions: [PlanRevisionNote(revision: 1)]
        ))
        #expect(outline.sections.map(\.title) == [nil, "First", "M2", "Plan changes", "Wrap-up"])
        #expect(outline.sections[0].rows.map(\.id) == [.planner])
        #expect(outline.sections[1].rows.map(\.id) == [.task("T1"), .review(milestoneID: "M1", round: 1)])
        #expect(outline.sections[1].progress == "1/1")
        #expect(outline.sections[2].progress == "0/1")
        #expect(outline.sections[4].rows.map(\.id) == [.review(milestoneID: nil, round: 1)])
        #expect(outline.allRows.map(\.id).count == Set(outline.allRows.map(\.id)).count)
    }

    @Test func reviewMapping() {
        let findings = [
            ReviewFinding(id: "F1", severity: .blocker, title: "a", detail: ""),
            ReviewFinding(id: "F2", severity: .blocker, title: "b", detail: ""),
            ReviewFinding(id: "F3", severity: .blocker, title: "c", detail: ""),
        ]
        let reviews = [
            ReviewRound(milestoneID: "M1", round: 1, verdict: .changesRequested, findings: findings),
            ReviewRound(milestoneID: "M1", round: 2, verdict: .changesRequested, findings: [findings[0]]),
            ReviewRound(milestoneID: "M1", round: 3, verdict: .pass),
            ReviewRound(milestoneID: "M1", round: 4),
            ReviewRound(milestoneID: nil, round: 1, verdict: .pass),
        ]
        let outline = RunOutline(run(milestones: [Milestone(id: "M1", tasks: [task("T1", .done)])], reviews: reviews))
        let r1 = row(outline, .review(milestoneID: "M1", round: 1))
        #expect(r1?.title == "Review")
        #expect(r1?.status == .done)
        #expect(r1?.detail == "3 findings")
        #expect(r1?.symbolName == "checkmark.seal")
        #expect(row(outline, .review(milestoneID: "M1", round: 2))?.title == "Review, round 2")
        #expect(row(outline, .review(milestoneID: "M1", round: 2))?.detail == "1 finding")
        #expect(row(outline, .review(milestoneID: "M1", round: 3))?.status == .done)
        #expect(row(outline, .review(milestoneID: "M1", round: 3))?.detail == nil)
        #expect(row(outline, .review(milestoneID: "M1", round: 4))?.status == .working)
        #expect(row(outline, .review(milestoneID: nil, round: 1))?.title == "Final review")
    }

    @Test func pendingReviewIsInterruptedWhenTheRunIs() {
        let outline = RunOutline(run(hold: .interrupted, milestones: [Milestone(id: "M1")], reviews: [ReviewRound(milestoneID: "M1")]))
        #expect(row(outline, .review(milestoneID: "M1", round: 1))?.status == .interrupted)
    }

    @Test func openReviewOnlyWorksWhileTheRunCanMove() {
        func status(_ phase: RunPhase = .reviewing(milestoneID: "M1"), _ hold: RunHold? = nil, awaiting: Bool = false) -> RunItemStatus? {
            var r = run(phase: phase, hold: hold, milestones: [Milestone(id: "M1")], reviews: [ReviewRound(milestoneID: "M1")])
            r.agentSessions = [RunAgentSession(id: r.reviews[0].sessionID, role: .reviewer, agent: .claude, awaitingReply: awaiting)]
            return row(RunOutline(r), .review(milestoneID: "M1", round: 1))?.status
        }
        #expect(status() == .working)
        #expect(status(.reviewing(milestoneID: "M1"), .stalled(taskID: "")) == .working)
        #expect(status(.stopped) == .interrupted)
        #expect(status(.completed) == .interrupted)
        #expect(status(.reviewing(milestoneID: "M1"), .userPaused) == .interrupted)
        #expect(status(.reviewing(milestoneID: "M1"), .agentUnavailable(role: .reviewer, message: "gone")) == .interrupted)
        #expect(status(.reviewing(milestoneID: "M1"), .limit(.sessions)) == .interrupted)
        // A soft pause lets the turn at hand finish.
        #expect(status(.reviewing(milestoneID: "M1"), .userPaused, awaiting: true) == .working)
    }

    @Test func finalReviewRoundsAreNumberedLikeMilestoneReviews() {
        let reviews = [ReviewRound(milestoneID: nil, round: 1, verdict: .changesRequested), ReviewRound(milestoneID: nil, round: 2)]
        let outline = RunOutline(run(phase: .finalReview, milestones: [], reviews: reviews))
        #expect(row(outline, .review(milestoneID: nil, round: 1))?.title == "Final review")
        #expect(row(outline, .review(milestoneID: nil, round: 2))?.title == "Final review, round 2")
    }

    @Test func aMilestoneLeftWithNothingToShowHasNoSection() {
        let milestones = [
            Milestone(id: "M1", tasks: [task("T1", .done)]),
            Milestone(id: "M2", tasks: [task("T2", .dropped)]),
            Milestone(id: "M3", tasks: [task("T3")]),
        ]
        #expect(RunOutline(run(milestones: milestones)).sections.map(\.id) == ["planner", "M1", "M3"])
        // While editing a draft an empty milestone stays, for its Add Task row.
        #expect(RunOutline(run(phase: .awaitingPlanApproval, milestones: milestones)).sections.map(\.id) == ["planner", "M1", "M2", "M3"])
    }

    @Test func signOffAndCapHoldsNameTheLatestRound() {
        let reviews = [
            ReviewRound(milestoneID: "M1", round: 1, verdict: .changesRequested),
            ReviewRound(milestoneID: "M1", round: 2, verdict: .pass),
            ReviewRound(milestoneID: nil, round: 1, verdict: .pass),
        ]
        let milestones = [Milestone(id: "M1", tasks: [task("T1", .done)])]
        let signOff = RunOutline(run(hold: .signOff(milestoneID: "M1"), milestones: milestones, reviews: reviews))
        #expect(row(signOff, .review(milestoneID: "M1", round: 1))?.status == .done)
        #expect(row(signOff, .review(milestoneID: "M1", round: 2))?.status == .needsUser(.question))
        #expect(row(signOff, .review(milestoneID: nil, round: 1))?.status == .done)

        let cap = RunOutline(run(hold: .reviewCapReached(milestoneID: nil), milestones: milestones, reviews: reviews))
        #expect(row(cap, .review(milestoneID: nil, round: 1))?.status == .needsUser(.question))
        #expect(row(cap, .review(milestoneID: "M1", round: 2))?.status == .done)
    }

    @Test func plannerStatus() {
        func status(_ phase: RunPhase, _ hold: RunHold? = nil) -> RunItemStatus? {
            row(RunOutline(run(phase: phase, hold: hold, milestones: [])), .planner)?.status
        }
        #expect(status(.planning) == .working)
        #expect(status(.replanning(.userRequested)) == .working)
        #expect(status(.awaitingPlanApproval) == .needsUser(.question))
        #expect(status(.planning, .plannerNeedsUser(question: "q")) == .needsUser(.question))
        #expect(status(.planning, .agentUnavailable(role: .planner, message: "gone")) == .interrupted)
        #expect(status(.replanning(.userRequested), .limit(.sessions)) == .interrupted)
        #expect(status(.replanning(.userRequested), .stalled(taskID: "")) == .working)
        #expect(status(.executing) == .done)
        #expect(status(.completed) == .done)
    }

    @Test func revisionRows() {
        let note = PlanRevisionNote(revision: 2, addedTaskIDs: ["T5", "T6"], droppedTaskIDs: ["T3"])
        let outline = RunOutline(run(milestones: [], revisions: [note]))
        let revision = row(outline, .revision(2))
        #expect(revision?.title == "Plan revised")
        #expect(revision?.detail == "+2 -1")
        #expect(revision?.symbolName == "arrow.triangle.2.circlepath")
        #expect(revision?.status == nil)
    }

    @Test func summaryAppearsWhenFinished() {
        func summary(_ phase: RunPhase) -> RunOutline.Row? {
            row(RunOutline(run(phase: phase, milestones: [])), .summary)
        }
        #expect(summary(.executing) == nil)
        #expect(summary(.finalReview) == nil)
        #expect(summary(.completed)?.title == "Summary")
        #expect(summary(.completed)?.symbolName == "list.bullet.clipboard")
        #expect(summary(.completed)?.status == .done)
        #expect(summary(.stopped) != nil)
    }

    @Test func activeItem() {
        let milestones = [Milestone(id: "M1", tasks: [task("T1", .done), task("T2", .running), task("T3", .blocked)])]
        func active(_ phase: RunPhase = .executing, hold: RunHold? = nil, milestones: [Milestone] = milestones, reviews: [ReviewRound] = []) -> RunItemID? {
            RunOutline.activeItem(of: run(phase: phase, hold: hold, milestones: milestones, reviews: reviews))
        }
        // The hold's task beats the running one.
        #expect(active(hold: .blocker(taskID: "T3", question: "q")) == .task("T3"))
        #expect(active(hold: .stalled(taskID: "T3")) == .task("T3"))
        #expect(active(hold: .checkFailed(taskID: "T3")) == .task("T3"))
        #expect(active(hold: .checkpointFailed(taskID: "T3", message: "")) == .task("T3"))
        // A hold naming a task that is not shown falls through.
        #expect(active(hold: .stalled(taskID: "gone")) == .task("T2"))
        #expect(active() == .task("T2"))

        let reviews = [ReviewRound(milestoneID: "M1", round: 1, verdict: .changesRequested), ReviewRound(milestoneID: "M1", round: 2, verdict: .pass)]
        let done = [Milestone(id: "M1", tasks: [task("T1", .done)])]
        #expect(active(hold: .signOff(milestoneID: "M1"), milestones: done, reviews: reviews) == .review(milestoneID: "M1", round: 2))
        #expect(active(hold: .reviewCapReached(milestoneID: "M1"), milestones: done, reviews: reviews) == .review(milestoneID: "M1", round: 2))
        #expect(active(hold: .signOff(milestoneID: "M9"), milestones: done, reviews: reviews) == .planner)

        let running = [ReviewRound(milestoneID: nil, round: 1)]
        #expect(active(.finalReview, milestones: done, reviews: running) == .review(milestoneID: nil, round: 1))

        #expect(active(.planning, milestones: []) == .planner)
        #expect(active(.awaitingPlanApproval, milestones: done) == .planner)
        #expect(active(.replanning(.userRequested), milestones: done) == .planner)
        #expect(active(.executing, hold: .plannerNeedsUser(question: "q"), milestones: done) == .planner)
        #expect(active(.completed, milestones: done) == .summary)
        #expect(active(.stopped, milestones: done) == .summary)
        // Stopped during a review: the open round is dead, the summary is what there is to see.
        #expect(active(.stopped, milestones: done, reviews: running) == .summary)
        // Nothing at work and nothing run yet: the planner, so a row is always selected.
        #expect(active(.executing, milestones: done) == .planner)
    }

    @Test func activeItemAfterRelaunch() {
        // A relaunch holds the run as interrupted and marks what was running as interrupted.
        let cut = [Milestone(id: "M1", tasks: [task("T1", .done), task("T2", .interrupted), task("T3", .interrupted)])]
        #expect(RunOutline.activeItem(of: run(hold: .interrupted, milestones: cut)) == .task("T2"))
        // Nothing was cut off: the task that ran last, rather than the planner.
        var between = run(hold: .interrupted, milestones: [Milestone(id: "M1", tasks: [task("T1", .done), task("T2")])])
        between.attempts = [TaskAttempt(taskID: "T1")]
        #expect(RunOutline.activeItem(of: between) == .task("T1"))
        // A dropped task is not shown, so it is never the one that ran last.
        var dropped = run(milestones: [Milestone(id: "M1", tasks: [task("T1", .done), task("T2", .dropped)])])
        dropped.attempts = [TaskAttempt(taskID: "T1"), TaskAttempt(taskID: "T2")]
        #expect(RunOutline.activeItem(of: dropped) == .task("T1"))
    }

    @Test func textPreview() {
        let r = run(phase: .executing, hold: .blocker(taskID: "T3", question: "q"), milestones: [
            Milestone(id: "M1", tasks: [task("T1", .done), task("T2", .running), task("T3", .blocked), task("T4"), task("T5", .dropped)]),
        ], revisions: [PlanRevisionNote(revision: 1)])
        #expect(RunOutline.text(of: r, limit: 10) == """
            done  Planner
            done  Task T1
            working  Task T2
            needs you  Task T3
            queued  Task T4
            """)
        #expect(RunOutline.text(of: r, limit: 3) == "done  Planner\ndone  Task T1\nand 3 more")
        #expect(RunOutline.text(of: r, limit: 0) == "")
    }

    @Test func fullRunBuilds() {
        let outline = RunOutline(makeFullRun())
        #expect(!outline.allRows.isEmpty)
        #expect(outline.allRows.map(\.id).count == Set(outline.allRows.map(\.id)).count)
    }
}
