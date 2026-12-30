import Foundation
import Synchronization
import GitKit
import RemoteFolderKit
import Testing
import TestSupport
@testable import EditorUI

/// What the model's loader returns next, swapped between refreshes.
private actor DiffSource {
    var next: Result<GitFileDiff?, GitError> = .success(nil)

    func set(_ result: Result<GitFileDiff?, GitError>) {
        next = result
    }

    func load() throws -> GitFileDiff? {
        try next.get()
    }
}

private func edit(_ path: String = "notes.txt", from old: String = "a", to new: String = "b", oldPath: String? = nil) -> GitFileDiff {
    GitFileDiff(
        oldPath: oldPath ?? path, newPath: path, status: oldPath == nil ? .modified : .renamed,
        hunks: [GitDiffHunk(oldStart: 1, oldCount: 1, newStart: 1, newCount: 1, lines: [GitDiffLine(.removed, old), GitDiffLine(.added, new)])]
    )
}

@MainActor
struct DiffViewerModelTests {
    private let source = DiffSource()

    private func model(path: String = "notes.txt") -> DiffViewerModel {
        let source = source
        return DiffViewerModel(root: URL(filePath: "/repo"), path: path, staged: false) { _, _, _ in try await source.load() }
    }

    private func show(_ result: Result<GitFileDiff?, GitError>, in model: DiffViewerModel) async {
        await source.set(result)
        await model.refresh()
    }

    @Test func eachKindOfDiffGetsItsOwnPhase() async {
        let model = model()
        await show(.success(nil), in: model)
        #expect(model.phase == .noDifferences)

        await show(.success(edit()), in: model)
        #expect(model.phase == .ready)
        #expect(model.document?.additions == 1)

        await show(.success(GitFileDiff(oldPath: "notes.txt", newPath: "notes.txt", status: .modified, isBinary: true)), in: model)
        #expect(model.phase == .binary)
        // A placeholder must not leave the previous comparison behind.
        #expect(model.document == nil)

        await show(.success(GitFileDiff(oldPath: "notes.txt", newPath: "notes.txt", status: .modified)), in: model)
        #expect(model.phase == .contentUnchanged)

        await show(.success(GitFileDiff(oldPath: "notes.txt", newPath: "notes.txt", status: .modified, isConflicted: true)), in: model)
        #expect(model.phase == .conflicted)
        #expect(model.document == nil)

        await show(.failure(GitError(message: "boom")), in: model)
        #expect(model.phase == .failed("boom"))
    }

    @Test func aConflictIsReportedAsSuchEvenWhenGitAlsoCallsItBinary() async {
        let model = model()
        await show(.success(GitFileDiff(oldPath: "notes.txt", newPath: "notes.txt", status: .modified, isBinary: true, isConflicted: true)), in: model)
        #expect(model.phase == .conflicted)
    }

    @Test func identicalOutputLeavesTheDocumentAlone() async {
        let model = model()
        await show(.success(edit()), in: model)
        #expect(model.documentVersion == 1)
        // The poll: same output, so scroll position and folds have to survive.
        await model.refresh()
        #expect(model.documentVersion == 1)

        await show(.success(edit(to: "c")), in: model)
        #expect(model.documentVersion == 2)
        #expect(model.document?.new.lines == ["c"])
    }

    @Test func theSameDiffIsShownAgainAfterAFailure() async {
        let model = model()
        await show(.success(edit()), in: model)
        await show(.failure(GitError(message: "index.lock exists")), in: model)
        #expect(model.phase == .failed("index.lock exists"))
        #expect(model.document == nil)

        // Equal to the diff shown before the failure, and still has to replace the error.
        await show(.success(edit()), in: model)
        #expect(model.phase == .ready)
        #expect(model.document != nil)
    }

    @Test func aFileOverTheLimitIsRefusedUntilItShrinks() async {
        let tooLarge = Mutex<Int64?>(nil)
        let source = source
        let model = DiffViewerModel(root: URL(filePath: "/repo"), path: "agent.log", staged: false) { _, _, _ in
            if let size = tooLarge.withLock({ $0 }) { throw DiffTooLargeError(size: size) }
            return try await source.load()
        }
        await show(.success(edit()), in: model)
        #expect(model.phase == .ready)

        tooLarge.withLock { $0 = 60_000_000 }
        await model.refresh()
        #expect(model.phase == .tooLarge(60_000_000))
        #expect(model.document == nil)

        // The same diff as before it grew still has to come back.
        tooLarge.withLock { $0 = nil }
        await model.refresh()
        #expect(model.phase == .ready)
        #expect(model.document != nil)
    }

    @Test func aFileOverTheLimitThatGoesBackToNoDifferencesSaysSo() async {
        let tooLarge = Mutex<Int64?>(nil)
        let source = source
        let model = DiffViewerModel(root: URL(filePath: "/repo"), path: "fixture.json", staged: false) { _, _, _ in
            if let size = tooLarge.withLock({ $0 }) { throw DiffTooLargeError(size: size) }
            return try await source.load()
        }
        await show(.success(nil), in: model)
        #expect(model.phase == .noDifferences)

        // An agent writes a huge fixture over a tracked file, then restores it.
        tooLarge.withLock { $0 = 20_000_000 }
        await model.refresh()
        #expect(model.phase == .tooLarge(20_000_000))

        tooLarge.withLock { $0 = nil }
        await model.refresh()
        #expect(model.phase == .noDifferences)
    }

    @Test func aRefreshCancelledWhileItHighlightsIsHighlightedAnyway() async throws {
        let cancelNextLoad = Mutex(false)
        let source = source
        let model = DiffViewerModel(root: URL(filePath: "/repo"), path: "notes.swift", staged: false) { _, _, _ in
            // What SwiftUI does to the refresh task when the app resigns active mid-refresh.
            if cancelNextLoad.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
            return try await source.load()
        }
        await show(.success(edit("notes.swift", from: "let a = 1", to: "let a = 2")), in: model)
        try await waitUntil("the highlights are there", timeout: .seconds(120)) { model.highlights != nil }
        #expect(model.highlights?.documentVersion == 1)

        await source.set(.success(edit("notes.swift", from: "let a = 1", to: "let a = 3")))
        cancelNextLoad.withLock { $0 = true }
        await Task { await model.refresh() }.value
        cancelNextLoad.withLock { $0 = false }
        #expect(model.documentVersion == 2)
        try await waitUntil("the new text has its highlights", timeout: .seconds(120)) { model.highlights?.documentVersion == 2 }
        #expect(model.highlights?.documentVersion == 2)
        #expect(model.highlights?.new.isEmpty == false)

        // The next poll sees the same diff and leaves it as it is, coloured.
        await model.refresh()
        #expect(model.highlights?.new.isEmpty == false)
    }

    @Test func aRefreshArrivesWithItsHighlighting() async throws {
        let model = model(path: "notes.swift")
        await show(.success(edit("notes.swift", from: "let a = 1", to: "let a = 2")), in: model)
        // The first version shows before its colours; wait for them.
        try await waitUntil("the highlights are there", timeout: .seconds(120)) { model.highlights != nil }
        #expect(model.highlights?.documentVersion == 1)

        await show(.success(edit("notes.swift", from: "let a = 1", to: "let a = 3")), in: model)
        #expect(model.documentVersion == 2)
        // Already there when the document changes, so the view never draws the new text uncoloured.
        #expect(model.highlights?.documentVersion == 2)
        #expect(model.highlights?.new.isEmpty == false)
    }

    /// Replaces highlight.js and records what it was asked for. The runs are as long as the text.
    private final class Passes: Sendable {
        private let asked = Mutex<[String]>([])
        private let failing = Mutex<Set<String>>([])

        /// The texts since the last call, sorted because the two sides are highlighted in any order.
        func take() -> [String] { asked.withLock { let texts = $0.sorted(); $0 = []; return texts } }
        func fail(_ texts: Set<String>) { failing.withLock { $0 = texts } }

        static func runs(_ text: String) -> [HighlightRun] { [HighlightRun(location: 0, length: text.utf16.count, scope: .keyword)] }

        var findRuns: SyntaxHighlighter.FindRuns {
            { text, _ in
                self.asked.withLock { $0.append(text) }
                return self.failing.withLock { $0.contains(text) } ? nil : Self.runs(text)
            }
        }
    }

    private func model(_ passes: Passes) -> DiffViewerModel {
        let source = source
        return DiffViewerModel(root: URL(filePath: "/repo"), path: "notes.swift", staged: false, loadDiff: { _, _, _ in try await source.load() }, findRuns: passes.findRuns)
    }

    private func show(_ old: String, _ new: String, in model: DiffViewerModel) async throws {
        await show(.success(edit("notes.swift", from: old, to: new)), in: model)
        try await waitUntil("the highlights are there", timeout: .seconds(120)) { model.highlights?.documentVersion == model.documentVersion }
    }

    @Test func onlyTheSideThatChangedIsHighlightedAgain() async throws {
        let passes = Passes()
        let model = model(passes)
        try await show("a", "b", in: model)
        #expect(passes.take() == ["a", "b"])

        try await show("a", "longer", in: model)
        #expect(passes.take() == ["longer"])
        #expect(model.highlights == DiffHighlights(documentVersion: 2, old: Passes.runs("a"), new: Passes.runs("longer")))

        // Staging changes the old side.
        try await show("other", "longer", in: model)
        #expect(passes.take() == ["other"])
        #expect(model.highlights == DiffHighlights(documentVersion: 3, old: Passes.runs("other"), new: Passes.runs("longer")))

        // Equal as strings, but with a different length.
        try await show("other", "caf\u{E9}", in: model)
        _ = passes.take()
        try await show("changed", "cafe\u{301}", in: model)
        #expect(passes.take() == ["cafe\u{301}", "changed"])
        #expect(model.highlights?.new == Passes.runs("cafe\u{301}"))
    }

    @Test func aSideThatCouldNotBeHighlightedIsTriedAgain() async throws {
        let passes = Passes()
        passes.fail(["a"])
        let model = model(passes)
        try await show("a", "b", in: model)
        #expect(passes.take() == ["a", "b"])
        #expect(model.highlights?.old == [])

        // Failed, which is not the same as having nothing to colour.
        passes.fail([])
        try await show("a", "c", in: model)
        #expect(passes.take() == ["a", "c"])
        #expect(model.highlights == DiffHighlights(documentVersion: 2, old: Passes.runs("a"), new: Passes.runs("c")))
    }

    @Test func nothingIsTakenOverFromADiffThatLeftTheScreen() async throws {
        let passes = Passes()
        let model = model(passes)
        try await show("a", "b", in: model)
        await show(.success(nil), in: model)
        _ = passes.take()
        try await show("a", "c", in: model)
        #expect(passes.take() == ["a", "c"])
    }

    @Test func renamedFromFollowsTheDiffIncludingPlaceholders() async {
        let model = model(path: "new.txt")
        await show(.success(edit("new.txt", oldPath: "old.txt")), in: model)
        #expect(model.renamedFrom == "old.txt")

        // A pure rename has no hunks, and its header still has to say where it came from.
        await show(.success(GitFileDiff(oldPath: "older.txt", newPath: "new.txt", status: .renamed)), in: model)
        #expect(model.phase == .contentUnchanged)
        #expect(model.renamedFrom == "older.txt")

        await show(.success(edit("new.txt")), in: model)
        #expect(model.renamedFrom == nil)

        await show(.success(edit("new.txt", oldPath: "old.txt")), in: model)
        await show(.success(nil), in: model)
        #expect(model.renamedFrom == nil)
    }
}

private let machineRoot = RemotePath(machine: UUID(), absolutePath: "/home/me/repo")!.url(isDirectory: true)

@MainActor
struct DiffViewerConnectionTests {
    @Test(arguments: [RemoteCommandError.notConnected, .timedOut])
    func aLostConnectionLeavesTheDiffOnScreen(error: RemoteCommandError) async {
        let failure = Mutex<(any Error)?>(nil)
        let model = DiffViewerModel(root: machineRoot, path: "notes.txt", staged: false) { _, _, _ in
            if let error = failure.withLock({ $0 }) { throw error }
            return edit()
        }
        await model.refresh()
        let version = model.documentVersion
        #expect(model.phase == .ready)

        failure.withLock { $0 = error }
        await model.refresh()
        #expect(model.phase == .ready && model.document != nil && model.documentVersion == version)
        #expect(model.connectionProblem == error.localizedDescription)

        failure.withLock { $0 = nil }
        await model.refresh()
        #expect(model.connectionProblem == nil && model.documentVersion == version)

        // Git answering that something is wrong is not the connection's fault.
        failure.withLock { $0 = GitError(message: "not a repository") }
        await model.refresh()
        #expect(model.phase == .failed("not a repository") && model.connectionProblem == nil)
    }

    @Test func withNothingLoadedTheConnectionIsAllThereIsToSay() async {
        let model = DiffViewerModel(root: machineRoot, path: "notes.txt", staged: false) { _, _, _ in throw RemoteCommandError.notConnected }
        await model.refresh()
        #expect(model.phase == .failed(RemoteCommandError.notConnected.localizedDescription))
        #expect(model.connectionProblem == nil)
    }

    @Test func aTabKeepsItsDiffUntilItClosesOrShowsAnother() {
        let store = DiffViewerStore()
        let root = URL(filePath: "/repo")
        let (first, second) = (UUID(), UUID())
        let model = store.model(for: first, root: root, path: "a", staged: false)
        #expect(store.model(for: first, root: root, path: "a", staged: false) === model)
        #expect(store.model(for: second, root: root, path: "a", staged: false) !== model)
        store.retain(only: [first])
        #expect(store.model(for: first, root: root, path: "a", staged: false) === model)
        #expect(store.model(for: first, root: root, path: "a", staged: true) !== model)
        store.retain(only: [])
        #expect(store.model(for: first, root: root, path: "a", staged: false) !== model)
    }
}

/// Against a real merge conflict, so the parser and the model are checked together.
@MainActor
final class DiffViewerConflictTests {
    let repo: URL

    init() async throws {
        let temp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? NSTemporaryDirectory()
        repo = URL(filePath: temp).appending(path: "EditorUITests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await git("init", "-q", "-b", "main")
        try await git("config", "user.name", "EditorUI Tests")
        try await git("config", "user.email", "tests@example.invalid")
        try await git("config", "commit.gpgsign", "false")
        try await git("config", "core.hooksPath", ".git/no-hooks")
        try write("shared.txt", "base\n")
        try await git("add", "-A")
        try await git("commit", "-q", "-m", "base")
        try await git("checkout", "-q", "-b", "other")
        try write("shared.txt", "theirs\n")
        try await git("commit", "-q", "-am", "theirs")
        try await git("checkout", "-q", "main")
        try write("shared.txt", "ours\n")
        try await git("commit", "-q", "-am", "ours")
        try await git("merge", "-q", "other")
    }

    deinit {
        try? FileManager.default.removeItem(at: repo)
    }

    @Test func anUnmergedFileShowsTheConflictPlaceholder() async throws {
        #expect(try String(contentsOf: repo.appending(path: "shared.txt"), encoding: .utf8).contains("<<<<<<<"))
        let model = DiffViewerModel(root: repo, path: "shared.txt", staged: false)
        await model.refresh()
        #expect(model.phase == .conflicted)
        #expect(model.document == nil)
    }

    private func write(_ path: String, _ contents: String) throws {
        try contents.write(to: repo.appending(path: path), atomically: true, encoding: .utf8)
    }

    @discardableResult
    private func git(_ arguments: String...) async throws -> String {
        try await runProcess(URL(filePath: "/usr/bin/git"), ["-C", repo.path] + arguments).text
    }
}
