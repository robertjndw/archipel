import ArchipelCore
import EditorUI
import Foundation
import GitKit
import Testing
@testable import Archipel

extension AppTests {
    struct UnsavedFilesTests {
        /// What a crash leaves behind: a copy of the edits, and the workspace as it was.
        private func leaveCopy(of text: String, for file: URL, in sandbox: Sandbox) throws {
            let copy: [String: Any] = [
                "version": 1, "url": file.absoluteString, "fileURL": file.absoluteString, "text": text,
                "encoding": String.Encoding.utf8.rawValue, "hasBOM": false, "lineEnding": "lf",
            ]
            let folder = sandbox.support.appending(path: "unsaved-files", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: copy).write(to: folder.appending(path: "copy.json"))
        }

        @Test func editsWithoutATabGetOneBackInTheirWorktree() async throws {
            try await withSandbox { sandbox in
                let file = sandbox.worktree.appending(path: "notes.md")
                try sandbox.write("one\n", to: file)
                try leaveCopy(of: "xone\n", for: file, in: sandbox)

                // The next run of the app, on the same folder.
                let model = AppModel(preview: sandbox.model.workspace, savingIn: sandbox.support)
                #expect(model.documents.isDirty(file))
                let tabs = model.workspace.worktree(id: sandbox.worktreeID)?.panes.flatMap(\.tabs) ?? []
                let tab = try #require(tabs.first { if case .file = $0.content { true } else { false } })
                #expect(model.isLastTab(tab, showing: file) && !tab.isPreview)
                #expect(try String(contentsOf: file, encoding: .utf8) == "one\n")
            }
        }

        /// As after a damaged workspace file. Quitting must not delete the copy either.
        @Test func editsWithNowhereToShowStayForALaterStart() async throws {
            try await withSandbox { sandbox in
                let file = sandbox.worktree.appending(path: "notes.md")
                try sandbox.write("one\n", to: file)
                try leaveCopy(of: "xone\n", for: file, in: sandbox)

                let model = AppModel(preview: Workspace(), savingIn: sandbox.support)
                #expect(model.documents.dirtyURLs.isEmpty)
                model.documents.forgetRecovered()
                #expect(FileManager.default.fileExists(atPath: sandbox.support.appending(path: "unsaved-files/copy.json").path))
            }
        }

        @Test func aWorktreeDeletedWithoutGitIsNoLongerOffered() async throws {
            try await withSandbox { sandbox in
                let model = sandbox.model
                let scratch = sandbox.base.appending(path: "scratch", directoryHint: .isDirectory)
                try await sandbox.git("worktree", "add", "-q", "-b", "scratch", scratch.path)
                let project = try #require(model.workspace.project(containingWorktree: sandbox.worktreeID))
                _ = try await model.availableWorktrees(for: project)
                #expect(model.suggestedWorktrees(for: project).map(\.branch) == ["scratch"])

                try FileManager.default.removeItem(at: scratch)
                model.refreshMissingWorktrees()
                try await waitUntil("it is gone from the list") { model.suggestedWorktrees(for: project).isEmpty }
            }
        }
    }
}
