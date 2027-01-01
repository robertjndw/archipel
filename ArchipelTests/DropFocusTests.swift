import ArchipelCore
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    /// Dropping something on a terminal or a chat moves the keyboard there without a click.
    @MainActor
    struct DropFocusTests {
        @Test func aDropOnTheOtherPaneGivesItTheFocus() {
            let agent = Session(title: "Agent", agent: .claude), shell = Session(title: "Shell", agent: .shell)
            let left = Pane(tabs: [Tab(content: .session(agent.id))]), right = Pane(tabs: [Tab(content: .session(shell.id))])
            var worktree = Worktree(path: URL(filePath: "/tmp/repo"), branch: "main", isMain: true, sessions: [agent, shell])
            worktree.panes = [left, right]
            worktree.focusedPaneID = left.id
            let project = Project(name: "Repo", folderURL: worktree.path, worktrees: [worktree])
            let island = Island(name: "Work", projects: [project])
            let model = AppModel(preview: Workspace(islands: [island], selectedWorktreeIDByIsland: [island.id: worktree.id]))
            #expect(model.activeWindow.openWorktree?.focusedPaneID == left.id)

            model.focusDropTarget(showing: shell.id)
            #expect(model.activeWindow.openWorktree?.focusedPaneID == right.id)
            // What Command-W closes.
            #expect(model.activeWindow.focusedTab?.id == right.tabs[0].id)
        }
    }
}
