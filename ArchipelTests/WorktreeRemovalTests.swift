import ArchipelCore
import EditorUI
import Foundation
import Testing
@testable import Archipel

extension AppTests {
    struct WorktreeRemovalTests {
        @Test func aWorktreeGitCannotDeleteComesBackAsItWas() async throws {
            try await withSandbox { sandbox in
                let model = sandbox.model
                let comment = ReviewComment(path: "tracked.txt", staged: false, side: .new, line: 1, lineText: "one", body: "Why?")
                model.reviewComments.add(comment, in: sandbox.worktree)
                sandbox.keepFolder()

                await #expect(throws: (any Error).self) {
                    try await model.removeWorktree(sandbox.worktreeID, deleteFolder: true, deleteBranch: "feature", force: false)
                }

                let worktree = try #require(model.workspace.worktree(id: sandbox.worktreeID))
                #expect(worktree.sessions.map(\.id) == [sandbox.sessionID])
                #expect(model.activeWindow.openWorktree?.id == sandbox.worktreeID)
                #expect(model.reviewComments.comments(in: sandbox.worktree).map(\.body) == ["Why?"])
                #expect(model.removingWorktreePaths.isEmpty)
                #expect(try await sandbox.git("branch", "--list", "feature").contains("feature"))
            }
        }

        @Test func removingTakesTheFolderAndTheBranch() async throws {
            try await withSandbox { sandbox in
                let outcome = try await sandbox.model.removeWorktree(sandbox.worktreeID, deleteFolder: true, deleteBranch: "feature", force: false)

                #expect(outcome == .deleted("feature"))
                #expect(sandbox.model.workspace.worktree(id: sandbox.worktreeID) == nil)
                #expect(!FileManager.default.fileExists(atPath: sandbox.worktree.path))
            }
        }

        /// The branch the user agreed to delete is no longer the one that is checked out.
        @Test func aBranchSwitchedInTheTerminalIsKept() async throws {
            try await withSandbox { sandbox in
                try await sandbox.git("-C", sandbox.worktree.path, "switch", "-q", "-c", "other")

                let outcome = try await sandbox.model.removeWorktree(sandbox.worktreeID, deleteFolder: true, deleteBranch: "feature", force: false)

                guard case .failed("feature", _) = outcome else {
                    Issue.record("\(outcome)")
                    return
                }
                #expect(try await sandbox.git("branch", "--format=%(refname:short)").split(separator: "\n") == ["feature", "main", "other"])
            }
        }
    }
}
