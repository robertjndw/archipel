import Foundation
import Testing
import TestSupport
@testable import GitKit

/// Removing and archiving a worktree on real repositories, with the app's part played by closures
/// that note when they ran. Each test gets a repository with a linked worktree on `feature`.
@MainActor
final class WorktreeRemovalTests {
    let base: URL
    let repo: URL
    let worktree: URL
    let trash: URL
    let client: GitClient
    let id = UUID()
    var ref: String { GitClient.archiveRef(id) }
    var steps: [String] = []

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "WorktreeRemovalTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        worktree = base.appending(path: "feature")
        let trash = base.appending(path: "trash")
        self.trash = trash
        client = GitClient(moveToTrash: { try GitProcess.move($0, into: trash) })
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git(repo, "init", "-q", "-b", "main")
        for (key, value) in [
            ("user.name", "Tests"), ("user.email", "tests@example.invalid"), ("commit.gpgsign", "false"),
            ("core.hooksPath", "/dev/null"), ("protocol.file.allow", "always"),
        ] {
            try await git(repo, "config", key, value)
        }
        try write(repo, "tracked.txt", "one\n")
        try write(repo, "stuck/inner.txt", "inner\n")
        try write(repo, ".gitignore", ".env*\n*.log\n*.sqlite\nnode_modules/\ndata/\nframeworks/\n")
        try await git(repo, "add", "-A")
        try await git(repo, "commit", "-q", "-m", "first")
        try await git(repo, "worktree", "add", "-q", "-b", "feature", worktree.path)
    }

    deinit {
        chmod(worktree.appending(path: "stuck").path, 0o755)
        chmod(trash.appending(path: "feature/stuck").path, 0o755)
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: Removing

    @Test func sessionsEndBeforeTheFolderGoes() async throws {
        try await remove(whenEnding: { #expect(self.exists(self.worktree)) })

        #expect(steps == ["end"])
        #expect(!exists(worktree))
    }

    @Test func aLockedWorktreeIsRefusedBeforeItsSessionsEnd() async throws {
        try await git(repo, "worktree", "lock", "--reason", "in use by CI", worktree.path)

        let error = await #expect(throws: GitError.self) { try await self.remove(force: true) }
        #expect(error?.message.contains("in use by CI") == true)
        #expect(steps.isEmpty)
        #expect(await client.removalSurvey(of: worktree, in: repo) == GitRemovalSurvey(isLocked: true, lockReason: "in use by CI"))

        try await client.unlockWorktree(repository: repo, path: worktree)
        try await remove()
        #expect(!exists(worktree))
    }

    @Test func changesNobodyAgreedToLoseAreRefusedBeforeSessionsEnd() async throws {
        try write(worktree, "tracked.txt", "two\n")

        await #expect(throws: GitError.self) { try await self.remove() }
        #expect(steps.isEmpty)
        #expect(exists(worktree))

        try await remove(force: true)
        #expect(!exists(worktree))
    }

    @Test func aWorktreeGitRefusesAfterAllIsPutBack() async throws {
        await #expect(throws: GitError.self) {
            try await self.remove(whenEnding: { try? self.write(self.worktree, "late.txt", "written while stopping\n") })
        }
        #expect(steps == ["end", "put back"])
        #expect(exists(worktree.appending(path: "late.txt")))
    }

    /// The state an agent leaves behind by writing while git deletes: git has forgotten the
    /// worktree, and refuses it from then on.
    @Test func theRestOfAFolderGitCouldNotEmptyGoesToTheTrash() async throws {
        #expect(chmod(worktree.appending(path: "stuck").path, 0o555) == 0)

        try await remove()

        #expect(steps == ["end"])
        #expect(!exists(worktree))
        #expect(exists(trash.appending(path: "feature/stuck/inner.txt")))
    }

    @Test func aHalfRemovedFolderCanBeRemovedLater() async throws {
        #expect(chmod(worktree.appending(path: "stuck").path, 0o555) == 0)
        await #expect(throws: GitError.self) { try await self.client.removeWorktree(repository: self.repo, path: self.worktree, force: true) }
        #expect(try await client.worktrees(of: repo).count == 1)
        #expect(exists(worktree))

        try await remove()
        #expect(!exists(worktree))
    }

    @Test func anotherRepositoryAtThePathIsLeftAlone() async throws {
        try await git(repo, "worktree", "remove", worktree.path)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        try await git(worktree, "init", "-q")
        try write(worktree, "mine.txt", "mine\n")

        await #expect(throws: GitError.self) { try await self.remove(force: true) }
        #expect(exists(worktree.appending(path: "mine.txt")))
        #expect(!exists(trash))
    }

    @Test func aCheckedOutSubmoduleNeedsTheUsersWord() async throws {
        try await addSubmodule()
        #expect(await client.removalSurvey(of: worktree, in: repo).hasSubmodules == false)
        try await git(worktree, "-c", "protocol.file.allow=always", "submodule", "update", "-q", "--init")
        #expect(await client.removalSurvey(of: worktree, in: repo).hasSubmodules)

        await #expect(throws: GitError.self) { try await self.remove() }
        #expect(steps.isEmpty)

        try write(worktree, "tracked.txt", "two\n")
        await #expect(throws: GitError.self, "Agreeing to the submodule is not agreeing to lose changes.") {
            try await self.remove(includingSubmodules: true)
        }
        try write(worktree, "tracked.txt", "one\n")
        try await remove(includingSubmodules: true)
        #expect(!exists(worktree))
    }

    // MARK: Ignored files

    @Test func ignoredFilesSomebodyWroteAreNamed() async throws {
        for file in [".env.local", "dev.sqlite", "debug.log", "node_modules/a/index.js", "data/seed.json", "data/.DS_Store"] {
            try write(worktree, file, "text\n")
        }
        for number in 0...IgnoredItem.smallFolderLimit { try write(worktree, "frameworks/\(number).bin", "text\n") }
        try write(worktree, "untracked.txt", "not ignored\n")

        let named = await client.removalSurvey(of: worktree, in: repo).ignoredFiles
        #expect(named == [".env.local", "data/seed.json", "dev.sqlite"])
    }

    @Test func anEnvFileIsNamedInAFolderThatSoundsLikeBuildOutput() async throws {
        try write(worktree, "bin/setup", "tracked\n")
        try await git(worktree, "add", "bin/setup")
        try write(worktree, "bin/.env.local", "KEY=1\n")
        try write(worktree, "node_modules/a/.env", "KEY=1\n")

        #expect(await client.removalSurvey(of: worktree, in: repo).ignoredFiles == ["bin/.env.local"])
    }

    @Test func aCopyOfWhatTheProjectHasIsNotNamed() async throws {
        try write(repo, ".env", "KEY=1\n")
        try write(repo, ".env.local", "KEY=1\n")
        try write(worktree, ".env", "KEY=1\n")
        try write(worktree, ".env.local", "KEY=2\n")
        try FileManager.default.createSymbolicLink(at: worktree.appending(path: ".env.shared"), withDestinationURL: repo.appending(path: ".env"))

        #expect(await client.removalSurvey(of: worktree, in: repo).ignoredFiles == [".env.local"])
    }

    // MARK: Archiving

    @Test func archivingSavesBeforeItDeletes() async throws {
        try write(worktree, "new.txt", "new\n")

        try await archive(record: { record, branch in
            #expect(branch == "feature")
            #expect(record.snapshot != nil)
            #expect(self.exists(self.worktree.appending(path: "new.txt")))
            return true
        })

        #expect(steps == ["end", "record", "delete"])
        #expect(!exists(worktree))
        #expect(try await git(repo, "show", "\(ref):new.txt") == "new")
    }

    @Test func aLockedWorktreeIsNotArchivedAndKeepsItsSessions() async throws {
        try await git(repo, "worktree", "lock", worktree.path)

        await #expect(throws: GitError.self) { try await self.archive() }
        #expect(steps.isEmpty)
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    @Test func aWorkspaceThatCannotBeSavedKeepsTheFolder() async throws {
        try write(worktree, "new.txt", "new\n")

        await #expect(throws: GitError.self) { try await self.archive(record: { _, _ in false }) }

        #expect(steps == ["end", "record", "put back"])
        #expect(exists(worktree.appending(path: "new.txt")))
        #expect(try await git(repo, "for-each-ref", "refs/archipel") == "")
    }

    /// Files may be missing by then, and the ref has the only copy.
    @Test func aFolderGitCouldNotDeleteKeepsTheRef() async throws {
        try write(worktree, "new.txt", "new\n")

        let error = await #expect(throws: GitError.self) {
            try await self.archive(record: { _, _ in chmod(self.worktree.appending(path: "stuck").path, 0o555) == 0 })
        }

        #expect(error?.message.contains(ref) == true)
        #expect(steps == ["end", "record", "delete", "put back"])
        #expect(try await git(repo, "show", "\(ref):new.txt") == "new")
    }

    @Test(arguments: [false, true])
    func anEntryThatWentLeavesTheFolder(isInArchivedIsland: Bool) async throws {
        await #expect(throws: CancellationError.self) {
            try await self.archive(repository: { nil }, isReferenced: { isInArchivedIsland })
        }

        #expect(steps == ["end"])
        #expect(exists(worktree))
        #expect(try await git(repo, "for-each-ref", "refs/archipel").isEmpty == !isInArchivedIsland)
    }

    @Test func aWorktreeThatCannotBePutBackIsSaidToStayInTheArchive() async throws {
        let error = await #expect(throws: GitError.self) {
            try await self.archive(record: { _, _ in false }, isReferenced: { true }, putBack: { false })
        }
        #expect(error?.message.contains("stays in the archive") == true)
        #expect(try await git(repo, "for-each-ref", "refs/archipel") != "")
    }

    // MARK: Helpers

    private func remove(force: Bool = false, includingSubmodules: Bool = false, whenEnding: () -> Void = {}) async throws {
        try await client.removeWorktree(
            repository: repo, path: worktree, force: force, includingSubmodules: includingSubmodules,
            endSessions: {
                steps.append("end")
                whenEnding()
            },
            putBack: { steps.append("put back") }
        )
    }

    private func archive(
        record: @escaping (GitArchiveRecord, String?) -> Bool = { _, _ in true },
        repository: (() -> URL?)? = nil,
        isReferenced: @escaping () -> Bool = { false },
        putBack: @escaping () -> Bool = { true }
    ) async throws {
        let archiver = WorktreeArchiver(git: client, steps: .init(
            endSessions: { self.steps.append("end") },
            record: {
                self.steps.append("record")
                return record($0, $1)
            },
            repository: repository ?? { self.repo },
            isReferenced: isReferenced,
            willDelete: { self.steps.append("delete") },
            putBack: {
                self.steps.append("put back")
                return putBack()
            }
        ))
        try await archiver.archive(id: id, at: worktree, in: repo)
    }

    private func addSubmodule() async throws {
        let library = base.appending(path: "library")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try await git(library, "init", "-q", "-b", "main")
        try await git(library, "-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "--allow-empty", "-m", "lib")
        try await git(worktree, "-c", "protocol.file.allow=always", "submodule", "add", "-q", library.path, "lib")
        try await git(worktree, "commit", "-q", "-m", "submodule")
        try await git(repo, "worktree", "remove", "--force", worktree.path)
        try await git(repo, "worktree", "add", "-q", worktree.path, "feature")
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func write(_ folder: URL, _ name: String, _ text: String) throws {
        let file = folder.appending(path: name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: false, encoding: .utf8)
    }

    @discardableResult
    private func git(_ folder: URL, _ arguments: String...) async throws -> String {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", folder.path] + arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed: \(String(decoding: result.stderr, as: UTF8.self))")
        }
        return result.text
    }
}
