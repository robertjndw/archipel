import Foundation
import GitKit
import RemoteFolderKit
import Testing
import TestSupport
@testable import InspectorUI

@MainActor
struct RemoteFolderInspectorTests {
    let decoy: RemoteDecoy

    init() throws { decoy = try RemoteDecoy() }

    // MARK: Files

    @Test func theFolderAtTheSamePathHereIsNotListed() async {
        let model = FileTreeModel(root: decoy.remote)
        await model.refresh()
        #expect(model.nodes(in: decoy.remote) == nil && model.rootError == nil)
        #expect(model.connectionProblem == RemoteCommandError.notConnected.localizedDescription)
    }

    @Test func listsLikeALocalFolder() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir -p repo/Sources/App repo/.git; cd repo; echo x > Sources/App/main.swift; echo x > .env; echo x > README.md; ln -s . loop; ln -s nowhere broken; echo x > Sources/a.swift")
        let root = try machine.url("repo")
        let model = FileTreeModel(root: root)
        await model.refresh()
        let nodes = try #require(model.nodes(in: root))
        #expect(nodes.map(\.name) == ["Sources", ".env", "broken", "loop", "README.md"])
        #expect(nodes.map(\.isDirectory) == [true, false, false, false, false])
        let sources = nodes[0].url
        #expect(model.isDirectory(sources) && model.isListed(sources) && model.relativePath(of: sources) == "Sources")
        #expect(sources.shownPath == machine.home + "/repo/Sources")

        await model.setExpanded(sources, true)?.value
        await model.setExpanded(sources.appending(path: "App", directoryHint: .isDirectory), true)?.value
        #expect(model.nodes(in: sources)?.map(\.name) == ["App", "a.swift"])
        let file = try #require(model.nodes(in: sources.appending(path: "App"))?.first?.url)
        #expect(model.isListed(file) && model.relativePath(of: file) == "Sources/App/main.swift")

        // However much is open, one round trip.
        let before = machine.commands.count
        try await machine.sh("echo x > repo/Sources/new.swift; rm -r repo/Sources/App")
        await model.poll()
        #expect(machine.commands.count == before + 1)
        #expect(model.nodes(in: sources)?.map(\.name) == ["a.swift", "new.swift"])
        #expect(!model.isListed(file))
        // Told that nothing is new, it keeps what it shows.
        await model.poll()
        #expect(model.nodes(in: sources)?.map(\.name) == ["a.swift", "new.swift"] && model.nodes(in: root)?.count == 5)
        // Shown as gone, and back exactly as it was.
        try await machine.sh("mv repo/Sources gone")
        await model.poll()
        #expect(model.nodes(in: sources)?.isEmpty == true && model.listingError(in: sources) != nil)
        try await machine.sh("mv gone repo/Sources")
        await model.poll()
        #expect(model.nodes(in: sources)?.count == 2 && model.listingError(in: sources) == nil)
    }

    @Test func keepsWhatItShowsWithoutAConnectionAndComesBack() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("echo x > one")
        let root = try machine.url()
        let model = FileTreeModel(root: root)
        machine.disconnect()
        await model.poll()
        #expect(model.nodes(in: root) == nil && model.connectionProblem != nil)
        machine.connect()
        await model.poll()
        #expect(model.nodes(in: root)?.map(\.name) == ["one"] && model.connectionProblem == nil)
        machine.disconnect()
        await model.poll()
        #expect(model.nodes(in: root)?.map(\.name) == ["one"] && model.connectionProblem != nil && model.rootError == nil)
        try await machine.sh("echo x > two")
        machine.connect()
        await model.poll()
        #expect(model.nodes(in: root)?.map(\.name) == ["one", "two"] && model.connectionProblem == nil)
    }

    @Test func saysWhichFolderCannotBeRead() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir d; echo x > f")
        let model = FileTreeModel(root: try machine.url())
        await model.setExpanded(try machine.url("d"), true)?.value
        try await machine.sh("rmdir d; echo x > d")
        await model.setExpanded(try machine.url("d"), true)?.value
        #expect(model.rootError == nil)
        #expect(model.listingError(in: try machine.url("d")) == RemoteFiles.Failure.notAFolder(machine.home + "/d").localizedDescription)
        let gone = FileTreeModel(root: try machine.url("nope"))
        await gone.refresh()
        #expect(gone.rootError == RemoteFiles.Failure.notFound(machine.home + "/nope").localizedDescription)
        #expect(gone.connectionProblem == nil)
    }

    /// Two files on Linux, one string in Swift.
    @Test func twoSpellingsOfAnAccentAreTwoFolders() throws {
        let machine = UUID()
        let keys = try ["/caf\u{E9}", "/cafe\u{301}"].map { try #require(RemotePath(machine: machine, absolutePath: $0)).url(isDirectory: true).pathKey }
        #expect(Set(keys).count == 2)
        #expect((keys[0] + "/x").isAtOrBelow(keys[0]) && !(keys[1] + "/x").isAtOrBelow(keys[0]))
    }

    @Test func aSelectedFileIsNotMistakenForItsOtherSpelling() async throws {
        let machine = UUID()
        func url(_ path: String, isDirectory: Bool = false) throws -> URL {
            try #require(RemotePath(machine: machine, absolutePath: path)).url(isDirectory: isDirectory)
        }
        let root = try url("/repo", isDirectory: true)
        let (composed, decomposed) = (try url("/repo/caf\u{E9}"), try url("/repo/cafe\u{301}", isDirectory: true))
        // Not a real folder, because a Mac's disk can't hold both names.
        let one = FileTreeModel(root: root) { _ in [FileNode(url: decomposed, name: "cafe\u{301}", isDirectory: true)] }
        await one.load(root)
        #expect(!one.isListed(composed) && !one.isDirectory(composed))
        #expect(one.isListed(decomposed) && one.isDirectory(decomposed))
        let both = FileTreeModel(root: root) { _ in
            [FileNode(url: decomposed, name: "cafe\u{301}", isDirectory: true), FileNode(url: composed, name: "caf\u{E9}", isDirectory: false)]
        }
        await both.load(root)
        #expect(both.isListed(composed) && !both.isDirectory(composed))
        #expect(both.isListed(decomposed) && both.isDirectory(decomposed))
    }

    // MARK: Trash

    @Test func aRemoteFileIsNotTrashedHere() async throws {
        let before = try decoy.snapshot()
        let item = decoy.remote.appending(path: RemoteDecoy.fileName)
        let result = FileActions.trash([item])
        #expect(result.trashed.isEmpty)
        #expect(result.failures == ["\(RemoteDecoy.fileName): \(RemoteFolderError().localizedDescription)"])

        let folder = decoy.remote.appending(path: "folder", directoryHint: .isDirectory)
        var asked: [URL] = []
        let remote = await FileActions.trashRemotely([item, folder, folder.appending(path: "inside")]) { asked = $0; return [.init(url: item, reason: .tooLarge)] }
        #expect(asked == [item, folder] && remote.trashed == [folder] && remote.failures == [RemoteTrash.Leftover(url: item, reason: .tooLarge).explanation])
        let failed = await FileActions.trashRemotely([item]) { _ in throw RemoteCommandError.notConnected }
        #expect(failed.trashed.isEmpty && failed.failures == [RemoteCommandError.notConnected.localizedDescription])
        #expect(try decoy.snapshot() == before)
    }

    // MARK: Changes

    /// A repository with changes in `a` and `b`.
    private func changes(on machine: PretendMachine) async throws -> (model: ChangesModel, files: [GitFileChange]) {
        try await machine.sh("""
            git init -q -b main; echo zero > a; echo zero > b; git add a b
            git -c user.name=Tests -c user.email=tests@example.invalid -c commit.gpgsign=false commit -q -m first
            echo one > a; echo one > b
            """)
        let model = ChangesModel(state: GitWorktreeState(root: try machine.url()))
        await model.refresh()
        let files = model.status.unstaged.sorted { $0.path < $1.path }
        try #require(files.map(\.path) == ["a", "b"])
        return (model, files)
    }

    /// The containers these tests also run in have no git.
    private nonisolated static let hasGit = PretendMachine.container == nil

    @Test(.enabled(if: hasGit)) func nothingIsDiscardedThatChangedWhileTheQuestionWasOpen() async throws {
        let machine = try await PretendMachine()
        let (model, files) = try await changes(on: machine)
        let seen = Task { try await model.remoteStamps(of: files) }
        _ = try await seen.value
        try await machine.sh("echo two two > a")
        await model.discardRemotely(.file(files[0], staged: false), seen: seen)
        #expect(model.actionError?.contains("changed while the question was open") == true)
        #expect(try await machine.sh("cat a") == "two two\n")

        // The other one gets past the check and as far as git.
        model.actionError = nil
        await model.discardRemotely(.file(files[1], staged: false), seen: seen)
        #expect(model.actionError == nil)
    }

    @Test(.enabled(if: hasGit)) func nothingIsDiscardedWithoutAnAnswer() async throws {
        let machine = try await PretendMachine()
        let (model, files) = try await changes(on: machine)
        let file = files[0]
        let seen = Task { try await model.remoteStamps(of: [file]) }
        _ = try await seen.value
        machine.disconnect()
        for task in [seen, Task { try await model.remoteStamps(of: [file]) }] {
            model.actionError = nil
            await model.discardRemotely(.file(file, staged: false), seen: task)
            #expect(model.actionError?.hasPrefix("Nothing was discarded.") == true)
        }
        #expect(try await machine.sh("cat a") == "one\n")
    }

    @Test func asksTheMachineWhetherAnEntryIsAFolder() async throws {
        let machine = try await PretendMachine()
        try await machine.sh("mkdir nested; echo x > file")
        let model = ChangesModel(state: GitWorktreeState(root: try machine.url()))
        for (name, isFolder) in [("nested", true), ("file", false)] {
            let change = GitFileChange(path: name, kind: .added)
            #expect(try await model.remoteDiscardRequest(for: change, staged: true) == .file(change, staged: true, isFolder: isFolder))
        }
        // Every other question goes up without a round trip.
        let before = machine.commands.count
        let change = GitFileChange(path: "file", kind: .modified)
        #expect(try await model.remoteDiscardRequest(for: change, staged: true) == .file(change, staged: true))
        #expect(machine.commands.count == before)
    }

    @Test func anErrorIsKeptForTheNextVisit() async throws {
        let machine = try await PretendMachine()
        let state = GitWorktreeState(root: try machine.url())
        let model = ChangesModelStore.shared.model(for: state)
        model.actionError = "rejected"
        #expect(ChangesModelStore.shared.model(for: state) === model)
        #expect(ChangesModelStore.shared.model(for: GitWorktreeState(root: try machine.url())) !== model)
        ChangesModelStore.shared.forget(state.root)
    }
}
