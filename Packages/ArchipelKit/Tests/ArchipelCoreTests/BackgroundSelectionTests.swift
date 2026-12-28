import Foundation
import Testing
@testable import ArchipelCore

struct BackgroundSelectionTests {
    /// Two islands so a selection that moved would show as the other island.
    private func fixture() -> (ws: Workspace, project: Project, main: Worktree, other: Island, otherProject: Project) {
        var ws = Workspace()
        let project = Project(name: "p", folderURL: URL(fileURLWithPath: "/tmp/p"))
        ws.addProject(project, to: ws.islands[0].id)
        let main = makeWorktree("p", isMain: true)
        ws.addWorktree(main, to: project.id)
        let other = ws.addIsland(name: "other")
        let otherProject = Project(name: "q", folderURL: URL(fileURLWithPath: "/tmp/q"))
        ws.addProject(otherProject, to: other)
        ws.selectWorktree(main.id)
        return (ws, project, main, ws.island(id: other)!, otherProject)
    }

    @Test func addingAWorktreeSelectsItByDefault() {
        var (ws, project, _, _, _) = fixture()
        let added = makeWorktree("p-new", branch: "new")
        let ok1 = ws.addWorktree(added, to: project.id)
        #expect(ok1)
        #expect(ws.selectedWorktreeID == added.id)
    }

    @Test func selectingAnotherWorktreeOpensItsProject() throws {
        var (ws, project, main, other, _) = fixture()
        let feature = makeWorktree("p-feature", branch: "feature")
        ws.updateProject(id: project.id) { $0.isExpanded = false }
        ws.addWorktree(feature, to: project.id, select: false)
        #expect(ws.project(id: project.id)?.isExpanded == false)

        // Closed around the selected worktree, it stays closed when that is picked again.
        ws.selectWorktree(main.id)
        #expect(ws.project(id: project.id)?.isExpanded == false)

        ws.selectWorktree(feature.id)
        #expect(ws.project(id: project.id)?.isExpanded == true)

        // Going to the island is not going to the worktree it remembers; a jump to that one is.
        ws.updateProject(id: project.id) { $0.isExpanded = false }
        ws.selectIsland(other.id)
        ws.selectIsland(ws.islands[0].id)
        #expect(ws.project(id: project.id)?.isExpanded == false)
        ws.selectIsland(other.id)
        ws.selectWorktree(feature.id)
        #expect(ws.project(id: project.id)?.isExpanded == true)
    }

    @Test func addingAWorktreeOpensItsProject() {
        var (ws, project, _, _, _) = fixture()
        ws.updateProject(id: project.id) { $0.isExpanded = false }
        ws.addWorktree(makeWorktree("p-new", branch: "new"), to: project.id)
        #expect(ws.project(id: project.id)?.isExpanded == true)
    }

    @Test func addingWithoutSelectingChangesNoSelection() {
        var (ws, project, main, other, otherProject) = fixture()
        ws.selectIsland(other.id)
        let before = ws
        let added = makeWorktree("p-new", branch: "new")

        let ok2 = ws.addWorktree(added, to: project.id, select: false)
        #expect(ok2)

        #expect(ws.selectedIslandID == other.id)
        #expect(ws.selectedWorktreeIDByIsland == before.selectedWorktreeIDByIsland)
        #expect(ws.selectedWorktreeIDByIsland[ws.islands[0].id] == main.id)
        #expect(ws.worktree(id: added.id) != nil)
        #expect(ws.project(id: otherProject.id) == before.project(id: otherProject.id))
    }

    @Test func anIslandWithoutARememberedWorktreeKeepsHavingNone() {
        var ws = Workspace()
        let project = Project(name: "p", folderURL: URL(fileURLWithPath: "/tmp/p"))
        ws.addProject(project, to: ws.islands[0].id)
        #expect(ws.selectedWorktreeID == nil)

        ws.addWorktree(makeWorktree("p", isMain: true), to: project.id, select: false)

        #expect(ws.selectedWorktreeID == nil)
    }

    @Test func aRefusedAddStaysRefusedWithoutSelecting() {
        var (ws, project, main, _, _) = fixture()
        let duplicate = ws.addWorktree(makeWorktree("p"), to: project.id, select: false)
        let unknown = ws.addWorktree(makeWorktree("x"), to: UUID(), select: false)
        #expect(!duplicate && !unknown)
        #expect(ws.selectedWorktreeID == main.id)
    }

    @Test func aSessionAddedWithoutSelectingKeepsTheSelectedTabAndFocus() throws {
        var (ws, _, main, _, _) = fixture()
        let a = makeSession("a"), b = makeSession("b")
        ws.addSession(a, to: main.id)
        ws.addSession(b, to: main.id)
        let tabID = try #require(ws.tab(showing: b.id)?.id)
        let pane = ws.splitTab(id: tabID)
        #expect(pane != nil)
        let worktree = ws.worktree(id: main.id)!
        let selected = worktree.panes.map(\.selectedTabID)
        let focused = worktree.focusedPaneID

        let c = makeSession("c")
        ws.addSession(c, to: main.id, select: false)

        let after = ws.worktree(id: main.id)!
        #expect(after.panes.map(\.selectedTabID) == selected)
        #expect(after.focusedPaneID == focused)
        #expect(after.sessions.map(\.id).contains(c.id))
        #expect(ws.tab(showing: c.id) != nil)
    }

    @Test func aSessionAddedWithoutSelectingJoinsTheGivenPaneUnselected() throws {
        var (ws, _, main, _, _) = fixture()
        let a = makeSession("a"), b = makeSession("b"), c = makeSession("c")
        ws.addSession(a, to: main.id)
        ws.addSession(b, to: main.id)
        let paneID = try #require(ws.worktree(id: main.id)?.panes.first?.id)
        let selected = ws.worktree(id: main.id)!.panes[0].selectedTabID

        ws.addSession(c, to: main.id, pane: paneID, select: false)

        let pane = ws.worktree(id: main.id)!.panes[0]
        #expect(pane.tabs.count == 3)
        #expect(pane.selectedTabID == selected)
        #expect(pane.tabs.last?.content == .session(c.id))
    }

    @Test func anEmptyPaneSelectsTheSessionEvenWhenNotSelecting() {
        var (ws, _, main, _, _) = fixture()
        let a = makeSession("a")
        ws.addSession(a, to: main.id, select: false)

        let pane = ws.worktree(id: main.id)!.panes[0]
        #expect(pane.tabs.count == 1)
        #expect(pane.selectedTabID == pane.tabs[0].id)
    }

    @Test func addSessionSelectsByDefaultAsBefore() {
        var (ws, _, main, _, _) = fixture()
        let a = makeSession("a"), b = makeSession("b")
        ws.addSession(a, to: main.id)
        ws.addSession(b, to: main.id)

        let pane = ws.worktree(id: main.id)!.panes[0]
        #expect(pane.selectedTabID == ws.tab(showing: b.id)?.id)
        #expect(ws.worktree(id: main.id)!.focusedPaneID == pane.id)
    }

    @Test func aSessionAddedWithoutSelectingDoesNotMoveTheWorkspaceSelection() {
        var (ws, _, main, other, _) = fixture()
        ws.selectIsland(other.id)
        let before = ws.selectedWorktreeIDByIsland

        ws.addSession(makeSession(), to: main.id, select: false)

        #expect(ws.selectedIslandID == other.id)
        #expect(ws.selectedWorktreeIDByIsland == before)
    }
}
