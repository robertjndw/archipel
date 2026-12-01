import Foundation
import Testing
@testable import ArchipelCore

struct OrchestratorRunStoreTests {
    func tempRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("archipel-tests-\(UUID().uuidString)")
            .appendingPathComponent("orchestrator")
    }

    func cleanUp(_ root: URL) {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    @Test func saveThenLoad() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let run = makeFullRun()
        try store.save(run)
        #expect(try store.load(run.id) == run)
        #expect(FileManager.default.fileExists(atPath: store.directory(for: run.id).appendingPathComponent("run.json").path))
        let text = try String(contentsOf: store.directory(for: run.id).appendingPathComponent("run.json"), encoding: .utf8)
        #expect(text.contains("\n"))
    }

    @Test func missingRunThrowsMissing() {
        let root = tempRoot()
        defer { cleanUp(root) }
        #expect(throws: RunStore.LoadError.missing) { try RunStore(root: root).load(UUID()) }
    }

    @Test func newerFormatIsRefusedAndLeftUntouched() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let id = UUID()
        let file = store.directory(for: id).appendingPathComponent("run.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(#"{"formatVersion": 99, "id": "\#(id.uuidString)", "futureField": [1, 2]}"#.utf8)
        try bytes.write(to: file)

        #expect(throws: RunStore.LoadError.newerFormat(99)) { try store.load(id) }
        #expect(try Data(contentsOf: file) == bytes)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.directory(for: id).path)
        #expect(names == ["run.json"])
    }

    @Test func damagedFileIsMovedAsideAndLaterSaveWorks() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let run = OrchestratorRun(goal: "g", createdAt: orchestratorEpoch)
        let file = store.directory(for: run.id).appendingPathComponent("run.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"formatVersion": 1, "id": "not-a-uuid"}"#.utf8).write(to: file)

        var backup: URL?
        do {
            _ = try store.load(run.id)
        } catch RunStore.LoadError.damaged(let url) {
            backup = url
        }
        let moved = try #require(backup)
        #expect(moved.deletingLastPathComponent() == store.directory(for: run.id))
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(throws: RunStore.LoadError.missing) { try store.load(run.id) }

        try store.save(run)
        #expect(try store.load(run.id) == run)
        #expect(FileManager.default.fileExists(atPath: moved.path))
    }

    @Test func notJSONIsDamagedToo() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let id = UUID()
        let file = store.directory(for: id).appendingPathComponent("run.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: file)
        #expect(throws: (any Error).self) { try store.load(id) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func deleteRemovesFolderAndToleratesMissing() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let run = OrchestratorRun(goal: "g")
        try store.save(run)
        try store.delete(run.id)
        #expect(!FileManager.default.fileExists(atPath: store.directory(for: run.id).path))
        try store.delete(run.id)
        try RunStore(root: root.appendingPathComponent("nowhere")).delete(UUID())
    }

    @Test func storedRunIDsListsUUIDFoldersOnly() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        #expect(try store.storedRunIDs().isEmpty)

        let a = OrchestratorRun(goal: "a"), b = OrchestratorRun(goal: "b")
        try store.save(a)
        try store.save(b)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("not-a-run"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent(UUID().uuidString))
        #expect(Set(try store.storedRunIDs()) == [a.id, b.id])
    }

    @Test func removeOrphansKeepsListedRuns() throws {
        let root = tempRoot()
        defer { cleanUp(root) }
        let store = RunStore(root: root)
        let keep = OrchestratorRun(goal: "keep"), drop1 = OrchestratorRun(goal: "1"), drop2 = OrchestratorRun(goal: "2")
        for run in [keep, drop1, drop2] { try store.save(run) }

        let removed = try store.removeOrphans(keeping: [keep.id, UUID()])
        #expect(Set(removed) == [drop1.id, drop2.id])
        #expect(try store.storedRunIDs() == [keep.id])
        #expect(try store.removeOrphans(keeping: [keep.id]).isEmpty)
    }
}
