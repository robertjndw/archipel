import Foundation
import Testing
import TestSupport
@testable import GitKit

/// What a commit message suggestion reads from the repository: the diff, capped, and recent subjects.
final class GitClientSuggestionInputTests {
    let base: URL
    let repo: URL
    let git = GitClient()

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitKitSuggestionTests-\(UUID().uuidString)")
        repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await sh("init", "-q", "-b", "main")
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    @Test func stagedDiffHoldsOnlyTheIndex() async throws {
        try write("a.txt", "one\n")
        try await commit("first")
        try write("a.txt", "two\n")
        try await sh("add", "a.txt")
        try write("a.txt", "three\n")

        let staged = try await git.diffText(staged: true, maxBytes: 10_000, in: repo)

        #expect(staged.contains("+two"))
        #expect(!staged.contains("+three"))
    }

    @Test func unstagedDiffIsTheWorkingTreeAgainstHeadWithoutUntrackedFiles() async throws {
        try write("a.txt", "one\n")
        try write("b.txt", "b\n")
        try await commit("first")
        try write("a.txt", "two\n")
        try await sh("add", "a.txt")
        try write("b.txt", "bee\n")
        try write("new.txt", "untracked\n")

        let all = try await git.diffText(staged: false, maxBytes: 10_000, in: repo)

        #expect(all.contains("+two"))
        #expect(all.contains("+bee"))
        #expect(!all.contains("untracked"))
    }

    @Test func contextLinesAreHonored() async throws {
        try write("a.txt", (1...9).map { "line \($0)\n" }.joined())
        try await commit("first")
        try write("a.txt", (1...9).map { $0 == 5 ? "changed\n" : "line \($0)\n" }.joined())

        let tight = try await git.diffText(staged: false, contextLines: 0, maxBytes: 10_000, in: repo)
        let wide = try await git.diffText(staged: false, contextLines: 3, maxBytes: 10_000, in: repo)

        #expect(!tight.contains("\n line 4\n"))
        #expect(wide.contains("\n line 2\n"))
    }

    @Test func capKeepsWholeLinesWithinTheByteLimit() async throws {
        try write("a.txt", "seed\n")
        try await commit("first")
        try write("a.txt", (1...200).map { "row number \($0)\n" }.joined())
        let full = try await git.diffText(staged: false, maxBytes: 1_000_000, in: repo)
        #expect(full.utf8.count > 500)

        for limit in [1, 50, 300, 500] {
            let capped = try await git.diffText(staged: false, maxBytes: limit, in: repo)
            #expect(capped.utf8.count <= limit)
            #expect(capped.isEmpty || capped.hasSuffix("\n"))
            #expect(full.hasPrefix(capped))
        }
        let roomy = try await git.diffText(staged: false, maxBytes: 500, in: repo)
        #expect(!roomy.isEmpty)
    }

    @Test func capKeepsAnExactlyFittingDiff() async throws {
        try write("a.txt", "one\n")
        try await commit("first")
        try write("a.txt", "two\n")
        let full = try await git.diffText(staged: false, maxBytes: 1_000_000, in: repo)

        #expect(try await git.diffText(staged: false, maxBytes: full.utf8.count, in: repo) == full)
        let shorter = try await git.diffText(staged: false, maxBytes: full.utf8.count - 1, in: repo)
        #expect(shorter.utf8.count < full.utf8.count)
    }

    @Test func capNeverSplitsMultiByteCharacters() async throws {
        try write("a.txt", "seed\n")
        try await commit("first")
        try write("a.txt", (1...60).map { "\($0) \u{00E9}\u{4E2D}\u{1F600}\u{1F600}\n" }.joined())
        let full = try await git.diffText(staged: false, maxBytes: 1_000_000, in: repo)

        for limit in 150..<190 {
            let capped = try await git.diffText(staged: false, maxBytes: limit, in: repo)
            #expect(capped.utf8.count <= limit)
            #expect(!capped.contains("\u{FFFD}"))
            #expect(capped.isEmpty || capped.hasSuffix("\n"))
            #expect(full.hasPrefix(capped))
        }
    }

    @Test func binaryFilesDoNotDumpContent() async throws {
        try write("a.txt", "one\n")
        try await commit("first")
        let bytes = Data([0x00, 0x01, 0x02, 0xFF, 0xFE, 0x00, 0x41, 0x42] + Array(repeating: UInt8(0x00), count: 64))
        try bytes.write(to: repo.appending(path: "blob.bin"))
        try await sh("add", "blob.bin")

        let staged = try await git.diffText(staged: true, maxBytes: 10_000, in: repo)

        #expect(staged.contains("Binary files"))
        #expect(!staged.contains("GIT binary patch"))
        #expect(staged.utf8.count < 400)
    }

    @Test func repositoryWithoutCommits() async throws {
        try write("a.txt", "fresh\n")
        try await sh("add", "a.txt")

        let staged = try await git.diffText(staged: true, maxBytes: 10_000, in: repo)
        #expect(staged.contains("+fresh"))
        #expect(try await git.diffText(staged: false, maxBytes: 10_000, in: repo) == "")
        #expect(try await git.recentSubjects(count: 5, in: repo) == [])
    }

    @Test func subjectsAreNewestFirstAndLimitedToCount() async throws {
        for index in 1...5 {
            try write("a.txt", "\(index)\n")
            try await commit("feat: change \(index)\n\nbody that is not a subject")
        }

        #expect(try await git.recentSubjects(count: 3, in: repo) == ["feat: change 5", "feat: change 4", "feat: change 3"])
        #expect(try await git.recentSubjects(count: 50, in: repo).count == 5)
        #expect(try await git.recentSubjects(count: 0, in: repo) == [])
    }

    @Test func subjectsAheadStopAtTheBase() async throws {
        try write("a.txt", "0\n")
        try await commit("base")
        try await sh("branch", "base")
        for index in 1...3 {
            try write("a.txt", "\(index)\n")
            try await commit("fix: change \(index)")
        }

        #expect(try await git.subjectsAhead(of: "base", count: 8, in: repo) == ["fix: change 3", "fix: change 2", "fix: change 1"])
        #expect(try await git.subjectsAhead(of: "base", count: 2, in: repo) == ["fix: change 3", "fix: change 2"])
        #expect(try await git.subjectsAhead(of: "main", count: 8, in: repo) == [])
        await #expect(throws: GitError.self) { try await git.subjectsAhead(of: "no-such-ref", count: 8, in: repo) }
    }

    private func write(_ path: String, _ contents: String) throws {
        let url = repo.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    private func commit(_ message: String) async throws {
        try await sh("add", "-A")
        try await sh("commit", "-q", "-m", message)
    }

    private func sh(_ arguments: String...) async throws {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed")
        }
    }
}
