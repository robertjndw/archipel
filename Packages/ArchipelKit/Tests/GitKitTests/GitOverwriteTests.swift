import Foundation
import Testing
import TestSupport
@testable import GitKit

/// Discards, unstaging and status where something git doesn't have, or hasn't finished, is at stake.
final class GitOverwriteTests {
    let base: URL
    let repo: URL
    let trash: TestTrash
    let git: GitClient

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitOverwriteTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        trash = TestTrash(in: base)
        git = trash.client()
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await sh("""
            git init -q -b main
            git config user.name 'GitKit Tests'; git config user.email tests@example.invalid; git config commit.gpgsign false
            echo a > a.txt; mkdir d; echo f > d/f; git add .; git commit -q -m first
            """)
    }

    deinit { try? FileManager.default.removeItem(at: base) }

    @discardableResult
    private func sh(_ script: String) async throws -> String {
        try await runProcess(URL(filePath: "/bin/sh"), ["-c", "cd '\(repo.path)' || exit\n" + script]).text
    }

    // MARK: Discarding

    @Test func aFileAtTheOldNameOfARenameIsNotOverwritten() async throws {
        try await sh("git mv a.txt b.txt; echo precious > a.txt")
        let staged = try await git.status(in: repo).staged
        #expect(staged.map(\.kind) == [.renamed])
        let error = await #expect(throws: GitError.self) { try await git.discardStaged(staged, in: repo) }
        #expect(error?.message == "Nothing was discarded: a.txt is in the way and would be overwritten. Move it away first.")
        #expect(try await sh("cat a.txt b.txt") == "precious\na")
        #expect(try await git.status(in: repo).staged == staged)
        #expect(trash.paths.isEmpty)
    }

    @Test func aFileAtThePathOfAStagedDeletionIsNotOverwritten() async throws {
        try await sh("git rm -q a.txt; echo precious > a.txt")
        await #expect(throws: GitError.self) { try await git.discardStaged(git.status(in: repo).staged, in: repo) }
        #expect(try await sh("cat a.txt") == "precious")
    }

    @Test func aFolderInPlaceOfAFileIsNotDeleted() async throws {
        try await sh("rm a.txt; mkdir a.txt; echo precious > a.txt/new; echo a.txt/ignored > .git/info/exclude; echo x > a.txt/ignored")
        let changes = try await git.status(in: repo).unstaged
        let deletion = try #require(changes.first { $0.kind == .deleted })
        let error = await #expect(throws: GitError.self) { try await git.discardUnstaged([deletion], in: repo) }
        #expect(error?.message == "Nothing was discarded: a.txt is a folder now, and bringing the file back would delete what is in it. Move the folder away first.")
        // Discard All trashes the files it lists. The ignored one is not among them.
        await #expect(throws: GitError.self) { try await git.discardUnstaged(changes, in: repo) }
        #expect(try await sh("cat a.txt/new a.txt/ignored") == "precious\nx")

        try await sh("rm a.txt/ignored")
        try await git.discardUnstaged(changes, in: repo)
        #expect(try await sh("cat a.txt") == "a")
        #expect(trash.contents(of: repo.appending(path: "a.txt/new")) == "precious\n")
    }

    @Test func aNestedRepositoryInPlaceOfAFileIsNotDeleted() async throws {
        try await sh("rm a.txt; git init -q a.txt; cd a.txt; git -c user.name=a -c user.email=a@b.invalid commit -q --allow-empty -m x")
        let changes = try await git.status(in: repo).unstaged
        #expect(changes.map(\.kind) == [.typeChanged])
        await #expect(throws: GitError.self) { try await git.discardUnstaged(changes, in: repo) }
        #expect(try await sh("git -C a.txt log --format=%s") == "x")
    }

    @Test(arguments: ["echo precious > d", "ln -s /nowhere d"])
    func whatTookThePlaceOfAFolderIsNotOverwritten(_ replacing: String) async throws {
        try await sh("rm -r d; " + replacing)
        let changes = try await git.status(in: repo).unstaged
        let deletion = try #require(changes.first { $0.path == "d/f" })
        await #expect(throws: GitError.self) { try await git.discardUnstaged([deletion], in: repo) }
        #expect(try await git.status(in: repo).unstaged == changes)
        try await git.discardUnstaged(changes, in: repo)
        #expect(try await sh("cat d/f") == "f")
        #expect(trash.paths == [repo.appending(path: "d").path])
    }

    @Test func aFileThatCannotBeTrashedIsNotOverwrittenEither() async throws {
        let git = GitClient(moveToTrash: { _ in throw CocoaError(.featureUnsupported) })
        try await sh("rm a.txt; mkdir a.txt; echo precious > a.txt/new; rm d/f")
        await #expect(throws: GitError.self) { try await git.discardUnstaged(git.status(in: repo).unstaged, in: repo) }
        #expect(try await sh("cat a.txt/new") == "precious")
        // What was not in the way of anything came back.
        #expect(try await sh("cat d/f") == "f")
    }

    @Test func aRenameOnlyInCaseIsDiscarded() async throws {
        try await sh("git mv a.txt A.txt; echo more >> A.txt")
        try await git.discardStaged(git.status(in: repo).staged, in: repo)
        #expect(try await sh("ls; cat a.txt") == "a.txt\nd\na")
        #expect(trash.contents(of: repo.appending(path: "A.txt")) == "a\nmore\n")
    }

    // MARK: Submodules

    @Test func aSubmoduleSaysWhetherThereIsAnythingToStage() async throws {
        try await sh("""
            git init -q ../lib; cd ../lib; echo 1 > f; git add .; git -c user.name=a -c user.email=a@b.invalid commit -q -m 1
            cd ../repo; git -c protocol.file.allow=always submodule --quiet add ../lib lib 2>/dev/null; git commit -q -m sub; echo 2 > lib/f
            """)
        #expect(try await git.status(in: repo).unstaged == [GitFileChange(path: "lib", kind: .modified, submodule: .content)])
        let error = await #expect(throws: GitError.self) { try await git.commit(message: "m", in: repo) }
        #expect(error?.message.contains("no changes added to commit") == true)

        try await sh("cd lib; git -c user.name=a -c user.email=a@b.invalid commit -q -am 2; echo 3 > f")
        let moved = GitFileChange(path: "lib", kind: .modified, submodule: .commit)
        #expect(try await git.status(in: repo).unstaged == [moved])
        try await git.stage(["lib"], in: repo)
        let status = try await git.status(in: repo)
        #expect(status.staged == [moved])
        #expect(status.unstaged == [GitFileChange(path: "lib", kind: .modified, submodule: .content)])
    }

    // MARK: Unfinished operations

    private func startMerge() async throws {
        try await sh("""
            git switch -q -c side; echo theirs > a.txt; echo n > new; git add .; git commit -q -m theirs
            git switch -q main; echo ours > a.txt; git commit -q -am ours; git merge -q side
            """)
    }

    @Test func unstagingAllKeepsAMerge() async throws {
        try await startMerge()
        try await git.unstageAll(in: repo)
        let status = try await git.status(in: repo)
        #expect(status.unfinishedOperation == .merge)
        #expect(status.staged.isEmpty)
        #expect(status.unstaged.contains(GitFileChange(path: "a.txt", kind: .conflicted)))
    }

    @Test func aMergeIsReportedEvenWithNothingChanged() async throws {
        try await startMerge()
        try await sh("git rm -qf new; git checkout -q --ours a.txt; git add a.txt")
        for folder in [repo, repo.appending(path: "d")] {
            let status = try await git.status(in: folder)
            #expect(status.changedFiles == 0)
            #expect(status.unfinishedOperation == .merge)
            #expect(status.mergeMessage == "Merge branch 'side'")
        }
        try await git.commit(message: "merged", in: repo)
        #expect(try await git.status(in: repo).unfinishedOperation == nil)
    }

    @Test(arguments: [("rebase side", GitUnfinishedOperation.rebase), ("cherry-pick side", .cherryPick), ("revert HEAD~1", .revert)])
    func reportsWhatElseIsUnfinishedAlsoInALinkedWorktree(_ command: String, _ operation: GitUnfinishedOperation) async throws {
        try await sh("""
            git switch -q -c side; echo theirs > a.txt; git commit -q -am theirs
            git switch -q main; echo ours > a.txt; git commit -q -am ours; echo again > a.txt; git commit -q -am again
            git worktree add -q -b linked ../linked; cd ../linked; git \(command)
            """)
        #expect(try await git.status(in: base.appending(path: "linked")).unfinishedOperation == operation)
        #expect(try await git.status(in: repo).unfinishedOperation == nil)
    }

    @Test func thePreparedMessageLosesTheListOfConflicts() {
        #expect(GitParser.preparedMessage("Merge branch 'x'\n\n#12 is in the body\n\n# Conflicts:\n#\ta\n") == "Merge branch 'x'\n\n#12 is in the body")
        #expect(GitParser.preparedMessage("Merge\n\n; Conflicts:\n;\ta\n") == "Merge")
        #expect(GitParser.preparedMessage("Merge\n# ------------------------ >8 ------------------------\n# Do not modify\n") == "Merge")
        #expect(GitParser.preparedMessage("\n") == nil)
    }

    // MARK: Telling a refusal from no repository

    @Test func onlyAMissingRepositoryIsNoRepository() async throws {
        #expect(try await git.checkIsRepository(repo))
        #expect(try await !git.checkIsRepository(base))
        #expect(try await !git.checkIsRepository(base.appending(path: "nowhere")))
        // Any other refusal has a reason the user should read. This one is easy to bring about.
        try await sh("git config core.repositoryformatversion 99")
        let error = await #expect(throws: GitError.self) { try await git.checkIsRepository(repo) }
        #expect(error?.message.contains("99") == true)
        #expect(await !git.isRepository(repo))
    }

    @Test func aRepositoryGitRefusesShowsWhy() async throws {
        try await sh("git config core.repositoryformatversion 99")
        let state = await GitWorktreeState(root: repo)
        await state.refresh()
        #expect(await state.isRepository != false)
        #expect(await state.refreshError?.contains("99") == true)
    }

    @Test func aRefusalReplacesTheAnswerFromWhenTheFolderWasMissing() async throws {
        try await sh("git config core.repositoryformatversion 99; mv ../repo ../away")
        let state = await GitWorktreeState(root: repo)
        await state.refresh()
        #expect(await state.isRepository == false)
        try FileManager.default.moveItem(at: base.appending(path: "away"), to: repo)
        await state.refresh()
        #expect(await state.isRepository == nil)
        #expect(await state.refreshError?.contains("99") == true)
    }
}
