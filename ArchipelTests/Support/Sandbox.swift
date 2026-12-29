import ArchipelCore
import Foundation
import GitKit
import Testing
@testable import Archipel

/// A throwaway folder with a repository, a linked worktree on `feature` and a model that shows both and
/// saves next to them.
final class Sandbox {
    let base: URL
    let repository: URL
    let worktree: URL
    let support: URL
    let worktreeID = Worktree.ID()
    let sessionID = Session.ID()
    let model: AppModel
    /// Holds nothing but the worktree, so making it read-only keeps git from deleting that.
    private let parent: URL

    init() async throws {
        // git reports real paths.
        let temporary = realpath(NSTemporaryDirectory(), nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? NSTemporaryDirectory()
        base = URL(filePath: temporary, directoryHint: .isDirectory).appending(path: "ArchipelTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        repository = base.appending(path: "repository", directoryHint: .isDirectory)
        parent = base.appending(path: "worktrees", directoryHint: .isDirectory)
        worktree = parent.appending(path: "feature", directoryHint: .isDirectory)
        support = base.appending(path: "support", directoryHint: .isDirectory)
        for folder in [repository, parent, support] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        // The app's own git reads these as well, and must see nothing of whoever runs the tests.
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        GitClient.discardInto(base.appending(path: "trash", directoryHint: .isDirectory))

        let session = Session(id: sessionID, title: "Terminal", agent: .shell)
        let project = Project(name: "Repository", folderURL: repository, worktrees: [
            Worktree(path: repository, branch: "main", isMain: true),
            Worktree(id: worktreeID, path: worktree, branch: "feature", sessions: [session]),
        ])
        let island = Island(name: "Work", symbol: "briefcase", tint: .blue, projects: [project])
        model = AppModel(preview: Workspace(islands: [island], selectedWorktreeIDByIsland: [island.id: worktreeID]), savingIn: support)

        try await git("init", "-q", "-b", "main")
        for (key, value) in [("user.name", "Tests"), ("user.email", "tests@example.invalid"), ("core.hooksPath", "/dev/null")] {
            try await git("config", key, value)
        }
        try write("one\n", to: repository.appending(path: "tracked.txt"))
        try await git("add", "-A")
        try await git("commit", "-q", "-m", "first")
        try await git("worktree", "add", "-q", "-b", "feature", worktree.path)
    }

    /// Every write of the workspace file fails from here on.
    func blockSaving() throws {
        let file = model.store.fileURL
        try? FileManager.default.removeItem(at: file)
        // A file can't take the place of a folder with something in it.
        try write("", to: file.appending(path: "in the way"))
    }

    /// git can still empty the worktree's folder, but not remove it.
    func keepFolder() { chmod(parent.path, 0o555) }

    func remove() {
        chmod(parent.path, 0o755)
        try? FileManager.default.removeItem(at: base)
    }

    func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: false, encoding: .utf8)
    }

    /// Runs git in the repository and returns what it printed.
    @discardableResult
    func git(_ arguments: String...) async throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/git")
        process.arguments = ["-C", repository.path] + arguments
        // Files and not pipes, so that nobody has to read along.
        let output = base.appending(path: "git-output")
        FileManager.default.createFile(atPath: output.path, contents: nil)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        let text = try String(contentsOf: output, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw GitError(message: "git \(arguments.joined(separator: " ")): \(text)") }
        return text
    }
}

/// Runs `test` in a sandbox that is gone afterwards.
func withSandbox(_ test: (Sandbox) async throws -> Void) async throws {
    let sandbox = try await Sandbox()
    defer { sandbox.remove() }
    try await test(sandbox)
}

/// Polls until `condition` holds.
func waitUntil(_ what: String, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition() {
        try #require(ContinuousClock.now < deadline, "Timed out waiting until \(what)", sourceLocation: sourceLocation)
        try await Task.sleep(for: .milliseconds(5))
    }
}
