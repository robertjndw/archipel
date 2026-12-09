import Foundation
import Synchronization
import Testing
import TestSupport
@testable import GitKit

/// Each test gets a source repository with one commit and an empty folder to clone into.
final class GitCloneTests {
    let base: URL
    let source: URL
    let git = GitClient()

    init() async throws {
        // git reports /private/var paths; resolvingSymlinksInPath would map them back to /var, realpath does not.
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        base = URL(filePath: temp).appending(path: "GitCloneTests-\(UUID().uuidString)")
        source = base.appending(path: "source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try await sh("init", "-q", "-b", "main")
        try await sh("config", "user.name", "GitKit Tests")
        try await sh("config", "user.email", "tests@example.invalid")
        try await sh("config", "commit.gpgsign", "false")
        try "hello\n".write(to: source.appending(path: "README.md"), atomically: true, encoding: .utf8)
        try await sh("add", "-A")
        try await sh("commit", "-q", "-m", "first")
    }

    deinit {
        try? FileManager.default.removeItem(at: base)
    }

    @Test func clonesIntoAFolderItCreates() async throws {
        let destination = base.appending(path: "nested/parent/clone")
        let updates = Updates()

        // file:// takes the transport that reports progress, where a plain path copies the objects.
        try await git.clone(source.absoluteString, to: destination, progress: updates.record)

        let readme = try String(contentsOf: destination.appending(path: "README.md"), encoding: .utf8)
        #expect(readme == "hello\n")
        #expect(await git.currentBranch(in: destination) == "main")
        let fractions = updates.all.map(\.fraction)
        #expect(fractions.first == 0)
        #expect(fractions.last == 1)
        #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
    }

    @Test func clonesFromAPath() async throws {
        let destination = base.appending(path: "clone")
        try await git.clone(source.path, to: destination) { _ in }
        #expect(FileManager.default.fileExists(atPath: destination.appending(path: "README.md").path))
    }

    @Test func refusesAnExistingDestination() async throws {
        let destination = base.appending(path: "taken")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try "mine\n".write(to: destination.appending(path: "notes.txt"), atomically: true, encoding: .utf8)

        await #expect(throws: GitError.self) { try await self.git.clone(self.source.path, to: destination) { _ in } }
        #expect(try String(contentsOf: destination.appending(path: "notes.txt"), encoding: .utf8) == "mine\n")
    }

    @Test func failureLeavesNoFolderAndSaysWhy() async throws {
        let destination = base.appending(path: "clone")
        let error = await #expect(throws: GitError.self) {
            try await self.git.clone(self.base.appending(path: "missing").path, to: destination) { _ in }
        }
        #expect(error?.message.hasPrefix("fatal: ") == true)
        #expect(error?.message.contains("Cloning into") == false)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test func cancelledBeforeStartingThrowsCancellation() async throws {
        let destination = base.appending(path: "clone")
        let (git, url) = (git, source.absoluteString)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await git.clone(url, to: destination) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    /// A clone killed half way, which git does not clean up after, cannot be timed reliably, so
    /// the cleanup is checked on its own.
    @Test func removesWhatAFailedCloneLeft() async throws {
        let destination = base.appending(path: "clone")
        await #expect(throws: CancellationError.self) {
            try await GitClient.removingOnFailure(destination) {
                try FileManager.default.createDirectory(at: destination.appending(path: ".git/objects"), withIntermediateDirectories: true)
                throw CancellationError()
            }
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))

        try await GitClient.removingOnFailure(destination) {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        #expect(FileManager.default.fileExists(atPath: destination.path))
    }

    private func sh(_ arguments: String...) async throws {
        let result = try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", source.path] + arguments)
        guard result.status == 0 else {
            throw GitError(message: "git \(arguments.joined(separator: " ")) failed")
        }
    }
}

private final class Updates: Sendable {
    private let updates = Mutex<[CloneProgress]>([])

    var all: [CloneProgress] { updates.withLock { $0 } }

    func record(_ update: CloneProgress) {
        updates.withLock { $0.append(update) }
    }
}
