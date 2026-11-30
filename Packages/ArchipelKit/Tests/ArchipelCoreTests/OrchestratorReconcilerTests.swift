import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorReconcilerTests {
    let limits = RunLimits()

    func merge(_ current: Plan, _ revised: Plan, retired: Set<String> = []) throws -> (plan: Plan, note: (added: [String], dropped: [String], changed: [String])) {
        try PlanReconciler.merge(current: current, revised: revised, limits: limits, retiredIDs: retired)
    }

    func problems(_ current: Plan, _ revised: Plan, retired: Set<String> = []) -> [String] {
        do {
            _ = try merge(current, revised, retired: retired)
            return []
        } catch let error as ReplyProblems {
            return error.messages
        } catch {
            return ["\(error)"]
        }
    }

    func status(_ plan: Plan, _ id: String) -> TaskStatus? { plan.task(id: id)?.status }

    @Test func doneTasksAreKeptEvenWhenOmittedOrAltered() throws {
        let current = makePlan(("M1", [makeTask("T1", status: .done), makeTask("T2", status: .done), makeTask("T3")]))
        var altered = makeTask("T1")
        altered.instructions = "Something else"
        let revised = makePlan(("M1", [altered, makeTask("T3")]))
        let result = try merge(current, revised)
        #expect(result.plan.task(id: "T1") == current.task(id: "T1"))
        #expect(result.plan.task(id: "T2") == current.task(id: "T2"))
        #expect(result.plan.milestones[0].tasks.map(\.id) == ["T1", "T2", "T3"])
        #expect(result.note.changed.isEmpty && result.note.added.isEmpty && result.note.dropped.isEmpty)
    }

    @Test func unfinishedTasksAreReplacedResetOrDropped() throws {
        var fix = makeTask("T4", status: .failed)
        fix.origin = .fix(round: 1, findingIDs: ["F1"])
        let current = makePlan(("M1", [
            makeTask("T1", status: .done),
            makeTask("T2", status: .failed),
            makeTask("T3", status: .blocked),
            fix,
            makeTask("T5", status: .interrupted),
            makeTask("T6"),
        ]))
        var t6 = makeTask("T6")
        t6.instructions = "Better"
        let revised = makePlan(("M1", [makeTask("T2"), t6, makeTask("T4"), makeTask("T7", deps: ["T1"])]))
        let result = try merge(current, revised)
        #expect(status(result.plan, "T2") == .pending)
        #expect(status(result.plan, "T3") == .dropped)
        #expect(status(result.plan, "T4") == .pending)
        #expect(result.plan.task(id: "T4")?.origin == .fix(round: 1, findingIDs: ["F1"]))
        #expect(status(result.plan, "T5") == .dropped)
        #expect(result.plan.task(id: "T6")?.instructions == "Better")
        #expect(status(result.plan, "T7") == .pending)
        #expect(result.note.added == ["T7"])
        #expect(result.note.dropped.sorted() == ["T3", "T5"])
        // T2 and T4 were failed and are reset; T6 changed its instructions.
        #expect(result.note.changed.sorted() == ["T2", "T4", "T6"])
        #expect(result.plan.milestones[0].tasks.map(\.id) == ["T1", "T2", "T6", "T4", "T7", "T3", "T5"])
    }

    @Test func interruptedWriteTaskKeepsItsSignalOfPartialWork() throws {
        let current = makePlan(("M1", [makeTask("T1", status: .interrupted), makeTask("R1", .readOnly, status: .interrupted)]))
        let result = try merge(current, makePlan(("M1", [makeTask("T1"), makeTask("R1", .readOnly)])))
        #expect(status(result.plan, "T1") == .interrupted)
        // A reader leaves nothing behind, so it simply starts again.
        #expect(status(result.plan, "R1") == .pending)
    }

    @Test func idsOfDroppedOrRetiredTasksCannotBeReused() {
        let current = makePlan(("M1", [makeTask("T1", status: .done), makeTask("T2", status: .dropped), makeTask("T3")]))
        #expect(problems(current, makePlan(("M1", [makeTask("T2"), makeTask("T3")]))).contains { $0.contains("T2") && $0.contains("dropped") })
        #expect(problems(current, makePlan(("M1", [makeTask("T9")])), retired: ["T9"]).contains { $0.contains("T9") && $0.contains("used earlier") })
    }

    @Test func reviewedMilestonesAreFrozen() throws {
        var m1 = Milestone(id: "M1", title: "One", tasks: [makeTask("T1", status: .done), makeTask("T2", status: .dropped)], isReviewed: true)
        m1.checkpoint = MilestoneCheckpoint(base: "a", head: "b")
        let current = Plan(milestones: [m1, Milestone(id: "M2", title: "Two", tasks: [makeTask("T3")])])

        // Echoing the frozen milestone, even renamed and with its dropped task, changes nothing.
        let echo = Plan(milestones: [
            Milestone(id: "M1", title: "Renamed", tasks: [makeTask("T1"), makeTask("T2")]),
            Milestone(id: "M2", title: "Two", tasks: [makeTask("T3")]),
        ])
        let result = try merge(current, echo)
        #expect(result.plan.milestones[0] == m1)

        let sneaky = Plan(milestones: [
            Milestone(id: "M1", tasks: [makeTask("T1"), makeTask("T9")]),
            Milestone(id: "M2", tasks: [makeTask("T3")]),
        ])
        #expect(problems(current, sneaky).contains { $0.contains("M1") && $0.contains("T9") })

        // A revision that lists new milestones first still keeps the frozen one first.
        let reordered = Plan(milestones: [Milestone(id: "M3", title: "Three", tasks: [makeTask("T4")]), Milestone(id: "M2", tasks: [makeTask("T3")])])
        let merged = try merge(current, reordered)
        #expect(merged.plan.milestones.map(\.id) == ["M1", "M3", "M2"])
    }

    @Test func dependenciesMustBeLiveKnownAndAcyclic() {
        let current = makePlan(("M1", [makeTask("T1", status: .dropped), makeTask("T2")]))
        #expect(problems(current, makePlan(("M1", [makeTask("T2", deps: ["T1"])]))).contains { $0.contains("T1") && $0.contains("dropped") })
        #expect(problems(current, makePlan(("M1", [makeTask("T2", deps: ["T8"])]))).contains { $0.contains("T8") })
        #expect(problems(current, makePlan(("M1", [makeTask("T2", deps: ["T3"]), makeTask("T3", deps: ["T2"])]))).contains { $0.contains("cycle") })
        // A pending task the revision omits is dropped, so depending on it fails too.
        #expect(problems(makePlan(("M1", [makeTask("T1"), makeTask("T2")])), makePlan(("M1", [makeTask("T2", deps: ["T1"])]))).contains { $0.contains("dropped") })
    }

    @Test func runningTasksAreRefusedNotCrashed() {
        let current = makePlan(("M1", [makeTask("T1", status: .running), makeTask("T2")]))
        #expect(problems(current, makePlan(("M1", [makeTask("T2")]))).contains { $0.contains("T1") && $0.contains("running") })
    }

    @Test func duplicateIdsAndEmptyRevisionsAreRefused() {
        let current = makePlan(("M1", [makeTask("T1")]))
        #expect(problems(current, makePlan(("M1", [makeTask("T2")]), ("M2", [makeTask("T2")]))).contains { $0.contains("more than once") })
        #expect(!problems(current, Plan()).isEmpty)
    }

    @Test func omittedMilestonesKeepTheirHistory() throws {
        let current = makePlan(
            ("M1", [makeTask("T1", status: .done), makeTask("T2")]),
            ("M2", [makeTask("T3"), makeTask("T4")])
        )
        let revised = makePlan(("M9", [makeTask("T4"), makeTask("T5")]))
        let result = try merge(current, revised)
        // M1 has done work, so it stays ahead of the new milestones; M2 had none and goes last.
        #expect(result.plan.milestones.map(\.id) == ["M1", "M9", "M2"])
        #expect(result.plan.milestones[0].tasks.map(\.id) == ["T1", "T2"])
        #expect(status(result.plan, "T2") == .dropped)
        // T4 moved to M9 and is no longer listed in M2.
        #expect(result.plan.milestones[1].tasks.map(\.id) == ["T4", "T5"])
        #expect(result.plan.milestones[2].tasks.map(\.id) == ["T3"])
        #expect(status(result.plan, "T3") == .dropped)
        #expect(result.note.changed == ["T4"])
        #expect(result.note.dropped.sorted() == ["T2", "T3"])
    }

    @Test func movedDoneTaskStaysWhereItRan() throws {
        let current = makePlan(("M1", [makeTask("T1", status: .done), makeTask("T2")]), ("M2", [makeTask("T3")]))
        let revised = makePlan(("M1", [makeTask("T2")]), ("M2", [makeTask("T1"), makeTask("T3")]))
        let result = try merge(current, revised)
        #expect(result.plan.milestone(containing: "T1")?.id == "M1")
        #expect(result.plan.milestones[1].tasks.map(\.id) == ["T3"])
    }

    @Test func summaryAndContextFallBackToCurrent() throws {
        var current = makePlan(("M1", [makeTask("T1")]))
        current.context = "Keep this"
        var revised = makePlan(("M1", [makeTask("T1")]))
        revised.summary = "New summary"
        revised.context = ""
        let result = try merge(current, revised)
        #expect(result.plan.summary == "New summary")
        #expect(result.plan.context == "Keep this")
    }

    @Test func droppedTasksDoNotCountTowardTheTaskLimit() throws {
        var small = RunLimits()
        small.tasksPerPlan = 2
        let current = makePlan(("M1", [makeTask("T1", status: .dropped), makeTask("T2", status: .dropped), makeTask("T3")]))
        let result = try PlanReconciler.merge(current: current, revised: makePlan(("M1", [makeTask("T3"), makeTask("T4")])), limits: small)
        #expect(result.plan.allTasks.count == 4)
    }
}
