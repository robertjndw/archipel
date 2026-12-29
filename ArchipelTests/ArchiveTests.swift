import ArchipelCore
import Foundation
import GitKit
import Testing
@testable import Archipel

extension AppTests {
    struct ArchiveTests {
        @Test func aWorkspaceThatCannotBeSavedKeepsTheWorktree() async throws {
            try await withSandbox { sandbox in
                let new = sandbox.worktree.appending(path: "new.txt")
                try sandbox.write("new\n", to: new)
                try sandbox.blockSaving()

                await #expect(throws: GitError.self) { try await sandbox.model.archiveWorktree(sandbox.worktreeID) }

                try expectBack(sandbox)
                #expect(try String(contentsOf: new, encoding: .utf8) == "new\n")
                #expect(try await sandbox.git("for-each-ref", "refs/archipel") == "")
            }
        }

        /// git has deleted files by then, and the ref has the only copy.
        @Test func aFolderGitCannotDeleteKeepsWhatWasSaved() async throws {
            try await withSandbox { sandbox in
                try sandbox.write("new\n", to: sandbox.worktree.appending(path: "new.txt"))
                sandbox.keepFolder()

                let error = await #expect(throws: GitError.self) { try await sandbox.model.archiveWorktree(sandbox.worktreeID) }

                try expectBack(sandbox)
                let ref = GitClient.archiveRef(sandbox.worktreeID)
                #expect(error?.message.contains(ref) == true)
                #expect(try await sandbox.git("show", "\(ref):new.txt") == "new")
            }
        }

        @Test func anArchivedWorktreeComesBackWithItsChanges() async throws {
            try await withSandbox { sandbox in
                let new = sandbox.worktree.appending(path: "new.txt")
                try sandbox.write("new\n", to: new)

                try await sandbox.model.archiveWorktree(sandbox.worktreeID)

                #expect(!FileManager.default.fileExists(atPath: sandbox.worktree.path))
                // On disk before the folder went, or a crash would lose the way back.
                #expect(try sandbox.model.store.load().archivedWorktree(id: sandbox.worktreeID)?.head != nil)

                #expect(try await sandbox.model.restoreArchivedWorktree(sandbox.worktreeID) == nil)

                try expectBack(sandbox)
                #expect(try String(contentsOf: new, encoding: .utf8) == "new\n")
            }
        }

        private func expectBack(_ sandbox: Sandbox, sourceLocation: SourceLocation = #_sourceLocation) throws {
            let model = sandbox.model
            let worktree = try #require(model.workspace.worktree(id: sandbox.worktreeID), sourceLocation: sourceLocation)
            #expect(worktree.sessions.map(\.id) == [sandbox.sessionID], sourceLocation: sourceLocation)
            #expect(model.workspace.allArchivedWorktrees.isEmpty, sourceLocation: sourceLocation)
            #expect(model.archivingWorktrees.isEmpty, sourceLocation: sourceLocation)
            #expect(model.activeWindow.openWorktree?.id == sandbox.worktreeID, sourceLocation: sourceLocation)
        }
    }
}
