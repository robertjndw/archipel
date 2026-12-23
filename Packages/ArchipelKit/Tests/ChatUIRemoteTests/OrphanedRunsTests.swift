import ArchipelCore
@testable import ChatUI
import Foundation
import GitKit
import RemoteFolderKit
import Testing
import TestSupport

struct OrphanedRunsTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "orphaned-runs-\(UUID().uuidString)")
    var store: RunStore { RunStore(root: folder) }
    let git = GitClient()

    private func save(_ root: URL?) throws -> UUID {
        let run = OrchestratorRun(goal: "x", settings: RunSettings(), workspaceRoot: root)
        try store.save(run)
        return run.id
    }

    private func sweep(_ place: OrphanedRuns.Place, keeping kept: Set<UUID> = [], before cutoff: Date = .distantFuture) async -> Bool {
        await OrphanedRuns.remove(from: store, keeping: kept, writtenBefore: cutoff, in: place, git: git)
    }

    private func left() throws -> Set<UUID> { Set(try store.storedRunIDs()) }

    @Test func aMachinesRunsGoWithTheirSnapshotsOnceItIsThere() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let machine = try await PretendMachine()
        try await machine.sh("mkdir repo; cd repo; git init -q; echo x > a")
        let root = try machine.url("repo")
        let gone = try save(root), shown = try save(root), local = try save(folder), elsewhere = try save(RemotePath(machine: UUID(), absolutePath: "/x")!.url(isDirectory: true))
        for id in [gone, shown] { _ = try await git.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: id, index: 0), message: "x", in: root) }
        let place = OrphanedRuns.Place.machine(machine.id)

        #expect(await sweep(place, keeping: [shown], before: .distantPast))
        #expect(try left().count == 4)
        machine.disconnect()
        // The run's file is all that says where its snapshots are.
        #expect(await !sweep(place, keeping: [shown]))
        #expect(try left().count == 4)
        machine.connect()
        #expect(await sweep(place, keeping: [shown]))
        #expect(try left() == [shown, local, elsewhere])
        #expect(try await machine.sh("cd repo; git for-each-ref --format='%(refname)' refs/archipel") == GitClient.checkpointRef(runID: shown, index: 0) + "\n")

        // The worktree was removed since.
        try await machine.sh("rm -rf repo")
        #expect(await sweep(place))
        #expect(try left() == [local, elsewhere])
    }

    @Test func atLaunchOnlyWhatCannotBeReachedLaterGoes() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let known = UUID()
        let there = try save(RemotePath(machine: known, absolutePath: "/x")!.url(isDirectory: true))
        _ = try save(RemotePath(machine: UUID(), absolutePath: "/x")!.url(isDirectory: true))
        _ = try save(folder)
        _ = try save(nil)
        #expect(await sweep(.thisMac(known: [known])))
        #expect(try left() == [there])
    }
}

struct RunFileNameTests {
    @Test func filesAgentsNameAreFoundWhereTheyAre() throws {
        let machine = UUID()
        let root = RemotePath(machine: machine, absolutePath: "/home/me/repo")!.url(isDirectory: true)
        let folder = ChatFolder(root.path(percentEncoded: false))
        for (path, relative, absolute) in [
            ("src/a b#1.swift", "src/a b#1.swift", "/home/me/repo/src/a b#1.swift"), ("/home/me/repo/src/x", "src/x", "/home/me/repo/src/x"),
            ("/home/me/repository/x", "/home/me/repository/x", "/home/me/repository/x"), ("./x", "./x", "/home/me/repo/x"),
        ] {
            #expect(folder.relativePath(ofAgentPath: path) == relative)
            #expect(folder.url(ofAgentPath: path).flatMap(RemotePath.init)?.absolutePath == absolute)
        }
        let local = ChatFolder("/Users/me/repo/")
        #expect(local.relativePath(ofAgentPath: "/Users/me/repo/x") == "x" && local.relativePath(ofAgentPath: "x") == "x")
    }
}
