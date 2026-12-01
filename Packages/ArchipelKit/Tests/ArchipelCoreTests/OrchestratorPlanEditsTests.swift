import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorPlanEditsTests {
    func task(_ id: String, deps: [String] = []) -> PlanTask {
        PlanTask(id: id, title: "Title \(id)", instructions: "Do \(id)", dependsOn: deps, acceptanceChecks: ["check"])
    }

    func plan() -> Plan {
        Plan(milestones: [
            Milestone(id: "M1", title: "One", tasks: [task("T1"), task("T2", deps: ["T1"]), task("T3", deps: ["T1", "T2"])]),
            Milestone(id: "M2", title: "Two", tasks: [task("T4", deps: ["T3"])]),
        ])
    }

    func ids(_ plan: Plan, _ milestone: Int = 0) -> [String] { plan.milestones[milestone].tasks.map(\.id) }

    func valid(_ plan: Plan) -> Bool { PlanValidator.problems(in: plan, limits: RunLimits()).isEmpty }

    @Test func fieldEdits() {
        var p = plan()
        PlanEdits.renameTask("T2", to: "Renamed", in: &p)
        PlanEdits.setInstructions("New text", ofTask: "T2", in: &p)
        PlanEdits.setKind(.readOnly, ofTask: "T2", in: &p)
        let t = p.task(id: "T2")
        #expect(t?.title == "Renamed")
        #expect(t?.instructions == "New text")
        #expect(t?.kind == .readOnly)
        #expect(p.task(id: "T1") == plan().task(id: "T1"))
        #expect(valid(p))
    }

    @Test func setChecksTrimsAndDropsEmpty() {
        var p = plan()
        PlanEdits.setChecks(["  swift build \n", "", "   ", "tests pass"], ofTask: "T1", in: &p)
        #expect(p.task(id: "T1")?.acceptanceChecks == ["swift build", "tests pass"])
        PlanEdits.setChecks(["", " "], ofTask: "T1", in: &p)
        #expect(p.task(id: "T1")?.acceptanceChecks == [])
    }

    @Test func unknownIDsAreNoOps() {
        var p = plan()
        PlanEdits.renameTask("nope", to: "x", in: &p)
        PlanEdits.setInstructions("x", ofTask: "nope", in: &p)
        PlanEdits.setKind(.readOnly, ofTask: "nope", in: &p)
        PlanEdits.setChecks(["x"], ofTask: "nope", in: &p)
        PlanEdits.deleteTask("nope", in: &p)
        PlanEdits.moveTasks(inMilestone: "nope", fromOffsets: IndexSet(integer: 0), toOffset: 2, in: &p)
        PlanEdits.renameMilestone("nope", to: "x", in: &p)
        #expect(PlanEdits.addTask(toMilestone: "nope", title: "x", usedIDs: [], in: &p) == nil)
        #expect(p == plan())
    }

    @Test func deleteRemovesDependenciesAcrossMilestones() {
        var p = plan()
        PlanEdits.deleteTask("T3", in: &p)
        #expect(ids(p) == ["T1", "T2"])
        #expect(p.task(id: "T4")?.dependsOn == [])
        #expect(p.task(id: "T2")?.dependsOn == ["T1"])
        #expect(valid(p))

        PlanEdits.deleteTask("T1", in: &p)
        #expect(p.task(id: "T2")?.dependsOn == [])
        #expect(valid(p))
    }

    @Test func addTaskAppendsUserTask() {
        var p = plan()
        let id = PlanEdits.addTask(toMilestone: "M2", title: "Extra", usedIDs: ["T5", "T6"], in: &p)
        // T1 to T4 are in the plan and T5, T6 are used elsewhere, so the lowest free id is T7.
        #expect(id == "T7")
        #expect(ids(p, 1) == ["T4", "T7"])
        let added = p.task(id: "T7")
        #expect(added?.title == "Extra")
        #expect(added?.origin == .user)
        #expect(added?.kind == .write)
        #expect(added?.status == .pending)
        #expect(added?.instructions == "")
        #expect(added?.acceptanceChecks == [])
        #expect(added?.dependsOn == [])
        #expect(!valid(p))

        PlanEdits.setInstructions("Do it", ofTask: "T7", in: &p)
        PlanEdits.setChecks(["builds"], ofTask: "T7", in: &p)
        #expect(valid(p))
    }

    @Test func addedIDsStayUniqueAcrossAdds() {
        var p = plan()
        let a = PlanEdits.addTask(toMilestone: "M1", title: "a", usedIDs: [], in: &p)
        let b = PlanEdits.addTask(toMilestone: "M1", title: "b", usedIDs: [], in: &p)
        #expect(a == "T5")
        #expect(b == "T6")
    }

    @Test func freshTaskIDFillsTheLowestGap() {
        #expect(PlanEdits.freshTaskID(usedIDs: []) == "T1")
        #expect(PlanEdits.freshTaskID(usedIDs: ["T1", "T2", "T4"]) == "T3")
        #expect(PlanEdits.freshTaskID(usedIDs: ["X1", "t1"]) == "T1")
    }

    @Test func renameMilestone() {
        var p = plan()
        PlanEdits.renameMilestone("M2", to: "Second", in: &p)
        #expect(p.milestones[1].title == "Second")
        #expect(p.milestones[0].title == "One")
    }

    // Expected results are SwiftUI's `move(fromOffsets:toOffset:)` computed by hand.
    @Test func moveSemantics() {
        let abcde = ["A", "B", "C", "D", "E"]
        func move(_ source: [Int], _ destination: Int) -> [String] {
            PlanEdits.moved(abcde, fromOffsets: IndexSet(source), toOffset: destination)
        }
        #expect(move([0], 3) == ["B", "C", "A", "D", "E"])
        #expect(move([3], 1) == ["A", "D", "B", "C", "E"])
        #expect(move([1], 1) == abcde)
        #expect(move([1], 2) == abcde)
        #expect(move([0, 1], 4) == ["C", "D", "A", "B", "E"])
        #expect(move([1, 3], 0) == ["B", "D", "A", "C", "E"])
        #expect(move([0, 4], 2) == ["B", "A", "E", "C", "D"])
        #expect(move([0], 5) == ["B", "C", "D", "E", "A"])
        #expect(move([3, 4], 9) == abcde)
        #expect(move([1, 2], 5) == ["A", "D", "E", "B", "C"])
        #expect(move([], 2) == abcde)
        #expect(move([7], 2) == abcde)
    }

    @Test func moveWithinMilestoneKeepsPlanValid() {
        var p = plan()
        PlanEdits.moveTasks(inMilestone: "M1", fromOffsets: IndexSet(integer: 0), toOffset: 3, in: &p)
        #expect(ids(p) == ["T2", "T3", "T1"])
        #expect(ids(p, 1) == ["T4"])
        #expect(valid(p))
    }
}
