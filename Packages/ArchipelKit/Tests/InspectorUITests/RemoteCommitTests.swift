import Foundation
import GitKit
import RemoteFolderKit
import Testing
import TestSupport
@testable import InspectorUI

@MainActor
struct RemoteCommitTests {
    /// The containers these tests also run in have no git.
    private nonisolated static let hasGit = PretendMachine.container == nil

    private func repository() async throws -> PretendMachine {
        let machine = try await PretendMachine()
        try await machine.sh("""
            git config --global user.name Tests; git config --global user.email tests@example.invalid; git config --global commit.gpgsign false
            mkdir repo; cd repo; git init -q -b main; echo zero > a; git add a; git commit -q -m first; echo one > a
            """)
        return machine
    }

    private func finished(_ model: ChangesModel) async throws {
        while model.activity != nil { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// The commit was made and only the answer got lost.
    @Test(.enabled(if: hasGit)) func aCommitWithoutAnAnswerIsNotCalledAFailure() async throws {
        let machine = try await repository()
        let id = ScriptedMachine.register { command in
            let output = try await RemoteCommandRunners.run(command, on: machine.id)
            if command.argv.contains("commit") { throw RemoteCommandError.timedOut }
            return output
        }
        let root = try #require(RemotePath(machine: id, absolutePath: machine.home + "/repo")).url(isDirectory: true)
        let model = ChangesModel(state: GitWorktreeState(root: root))
        await model.refresh()
        #expect(model.status.unstaged.map(\.path) == ["a"])
        model.message = "second"
        model.commit()
        try await finished(model)
        #expect(model.actionError == GitCommitOutcomeUnknownError(reason: RemoteCommandError.timedOut.localizedDescription).localizedDescription)
        // Read again right away, so the list shows that it was made after all.
        #expect(model.status.unstaged.isEmpty && model.status.staged.isEmpty)
        #expect(try await machine.sh("cd repo; git log -1 --format=%s") == "second\n")
        model.actionError = nil
        model.message = ""
    }

    @Test(.enabled(if: hasGit)) func aCommitThatFailedStillSaysWhatWasStaged() async throws {
        let machine = try await repository()
        try await machine.sh("cd repo; printf '#!/bin/sh\\necho no >&2; exit 1\\n' > .git/hooks/pre-commit; chmod +x .git/hooks/pre-commit")
        let model = ChangesModel(state: GitWorktreeState(root: try machine.url("repo")))
        await model.refresh()
        model.message = "second"
        model.commit()
        try await finished(model)
        #expect(model.actionError?.hasPrefix("All changes were staged, but the commit failed.") == true)
        model.actionError = nil
        model.message = ""
    }

    @Test(.enabled(if: hasGit)) func discardingWorksFromTheQuestionOn() async throws {
        let machine = try await repository()
        let model = ChangesModel(state: GitWorktreeState(root: try machine.url("repo")))
        await model.refresh()
        let changes = model.status.unstaged
        let seen = Task { try await model.remoteStamps(of: changes) }
        await model.discardRemotely(.allUnstaged(changes), seen: seen)
        while !model.status.unstaged.isEmpty, model.actionError == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.actionError == nil)
        #expect(try await machine.sh("cat repo/a") == "zero\n")
    }

    /// The closure the app passes to `InspectorView(onTrashRemotely:)`.
    @Test func trashingGoesThroughRemoteTrash() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p repo/d; echo x > repo/d/f; echo x > repo/keep")
        let root = try machine.url("repo")
        let model = FileTreeModel(root: root)
        await model.refresh()
        let folder = try #require(model.nodes(in: root)?.first { $0.name == "d" }?.url)
        let result = await FileActions.trashRemotely([folder]) { try await RemoteTrash.trash($0, in: root) }
        #expect(result.trashed == [folder] && result.failures.isEmpty)
        #expect(try await machine.sh("ls repo") == "keep\n")
    }
}
