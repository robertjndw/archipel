import Foundation
import Testing
@testable import ArchipelCore

struct ArchiveTests {
    // Whole seconds, because the store writes ISO 8601 dates and drops the fraction.
    let when = Date(timeIntervalSince1970: 1_700_000_000)
    let a = makeSession("a"), b = makeSession("b")

    func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("archipel-tests-\(UUID().uuidString)")
            .appendingPathComponent("workspace.json")
    }

    func diskVersion(_ url: URL) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return try (object?["schemaVersion"] as? Int).unwrapped()
    }

    func roundTrip(_ ws: Workspace) throws -> Workspace {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WorkspaceStore(fileURL: url)
        try store.save(ws)
        return try store.load()
    }

    /// Main checkout plus feat1 (sessions a, b) and feat2, all in one project.
    func fixture() -> (ws: Workspace, project: Project.ID, main: Worktree.ID, feat1: Worktree.ID, feat2: Worktree.ID) {
        var ws = Workspace()
        let p = Project(name: "p", folderURL: URL(fileURLWithPath: "/tmp/p"))
        ws.addProject(p, to: ws.islands[0].id)
        let main = makeWorktree("p", isMain: true), feat1 = makeWorktree("p-1", sessions: [a, b]), feat2 = makeWorktree("p-2")
        for w in [main, feat1, feat2] { ws.addWorktree(w, to: p.id) }
        return (ws, p.id, main.id, feat1.id, feat2.id)
    }

    @Test func archivingMovesTheWorktreeOutOfTheLiveModel() throws {
        var (ws, p, main, feat1, _) = fixture()
        ws.selectWorktree(feat1)
        let archived = ws.archiveWorktree(id: feat1, at: when, mergedHead: "abc")
        let entry = try #require(archived)

        #expect(entry.index == 1 && entry.archivedAt == when && entry.mergedHead == "abc")
        #expect(ws.worktree(id: feat1) == nil)
        #expect(ws.allSessionIDs.isDisjoint(with: [a.id, b.id]))
        #expect(ws.selectedWorktreeID == main)
        #expect(ws.archivedWorktree(id: feat1) == entry)
        #expect(ws.project(containingArchivedWorktree: feat1)?.id == p)
        #expect(ws.hasArchive)
        #expect(ws.archivedOrchestratorRunIDs.isEmpty)
    }

    @Test func archivingTheMainCheckoutOrAnUnknownWorktreeChangesNothing() {
        var (ws, _, main, _, _) = fixture()
        let before = ws
        let archivedMain = ws.archiveWorktree(id: main)
        let archivedUnknown = ws.archiveWorktree(id: UUID())
        #expect(archivedMain == nil && archivedUnknown == nil)
        #expect(ws == before)
    }

    @Test func restoringPutsTheWorktreeBackWhereItWasWithItsSessions() throws {
        var (ws, p, main, feat1, feat2) = fixture()
        ws.updateSession(id: a.id) { $0.agentSessionID = "conversation" }
        let original = try #require(ws.worktree(id: feat1))
        ws.archiveWorktree(id: feat1, at: when)
        ws.selectWorktree(main)

        let ok = ws.restoreArchivedWorktree(id: feat1)
        #expect(ok)
        #expect(ws.project(id: p)?.worktrees.map(\.id) == [main, feat1, feat2])
        #expect(ws.worktree(id: feat1) == original)
        #expect(ws.session(id: a.id)?.agentSessionID == "conversation")
        #expect(ws.selectedWorktreeID == feat1)
        #expect(ws.archivedWorktree(id: feat1) == nil)
        #expect(!ws.hasArchive)
        #expect(invariantsHold(ws))
    }

    /// Whichever order they are restored in, and with one deleted for good in between.
    @Test func severalArchivedWorktreesComeBackInTheirOldOrder() {
        var (ws, p, main, feat1, feat2) = fixture()
        let feat3 = makeWorktree("p-3")
        ws.addWorktree(feat3, to: p)
        ws.selectWorktree(main)
        let batch = [feat1, feat2, feat3.id]
        for archiving in [batch, batch.reversed()] {
            for restoring in [batch, batch.reversed(), [feat2, feat3.id, feat1]] {
                var ws = ws
                for id in archiving { ws.archiveWorktree(id: id, at: when) }
                for id in restoring {
                    let ok = ws.restoreArchivedWorktree(id: id, select: false)
                    #expect(ok)
                    #expect(ws.selectedWorktreeID == main)
                }
                #expect(ws.project(id: p)?.worktrees.map(\.id) == [main] + batch)
            }
        }
        let feat4 = makeWorktree("p-4")
        ws.addWorktree(feat4, to: p)
        for id in [feat1, feat2] { ws.archiveWorktree(id: id, at: when) }
        ws.deleteArchivedWorktree(id: feat1)
        ws.restoreArchivedWorktree(id: feat2)
        #expect(ws.project(id: p)?.worktrees.map(\.id) == [main, feat2, feat3.id, feat4.id])
    }

    @Test func aFailedRestoreLeavesEverythingUnchanged() throws {
        var (ws, p, _, feat1, _) = fixture()
        ws.archiveWorktree(id: feat1, at: when)
        // The user added the folder back by hand in the meantime.
        var again = makeWorktree("p-1")
        again.path = URL(fileURLWithPath: "/tmp/p-1")
        ws.addWorktree(again, to: p)
        let before = ws

        let ok = ws.restoreArchivedWorktree(id: feat1)
        #expect(!ok)
        let unknown = ws.restoreArchivedWorktree(id: UUID())
        #expect(!unknown)
        #expect(ws == before)
    }

    @Test func aWorktreeWhoseSessionIsLiveAgainStaysArchived() throws {
        var (ws, p, main, feat1, _) = fixture()
        ws.archiveWorktree(id: feat1, at: when)
        ws.addSession(a, to: main)
        let before = ws

        let ok = ws.restoreArchivedWorktree(id: feat1)
        #expect(!ok)
        #expect(ws == before)
        #expect(ws.project(id: p)?.archivedWorktrees.count == 1)
    }

    @Test func updatingAndDeletingAnArchivedWorktree() throws {
        var (ws, _, _, feat1, _) = fixture()
        ws.archiveWorktree(id: feat1, at: when)
        ws.updateArchivedWorktree(id: feat1) { $0.head = "h"; $0.snapshot = "s" }
        #expect(ws.archivedWorktree(id: feat1)?.head == "h")
        #expect(ws.archivedWorktree(id: feat1)?.snapshot == "s")

        let deleted = ws.deleteArchivedWorktree(id: feat1)
        #expect(deleted?.id == feat1)
        #expect(ws.archivedWorktree(id: feat1) == nil)
        #expect(!ws.hasArchive)
        let again = ws.deleteArchivedWorktree(id: feat1)
        #expect(again == nil)
    }

    @Test func anArchivedWorktreeRoundTripsThroughTheStore() throws {
        var (ws, _, _, feat1, _) = fixture()
        ws.archiveWorktree(id: feat1, at: when, mergedHead: "m")
        ws.updateArchivedWorktree(id: feat1) { $0.head = "h"; $0.snapshot = "s" }

        let loaded = try roundTrip(ws)
        #expect(loaded == ws)
        #expect(loaded.archivedWorktree(id: feat1)?.worktree.sessions.map(\.id) == [a.id, b.id])
    }

    @Test func anArchivedIslandRoundTripsAndComesBackWhereItWas() throws {
        var ws = Workspace()
        let first = ws.islands[0].id
        let project = makeProject("one", sessions: [a])
        ws.addProject(project, to: first)
        let second = ws.addIsland(name: "second")
        let third = ws.addIsland(name: "third")
        let projectTwo = makeProject("two", sessions: [b])
        ws.addProject(projectTwo, to: second)
        ws.selectWorktree(projectTwo.worktrees[0].id)

        let archived = ws.archiveIsland(id: second, at: when)
        let entry = try #require(archived)
        #expect(entry.index == 1 && entry.selectedWorktreeID == projectTwo.worktrees[0].id)
        #expect(ws.islands.map(\.id) == [first, third])
        #expect(ws.allSessionIDs == [a.id])
        #expect(ws.selectedIslandID != second)

        let loaded = try roundTrip(ws)
        #expect(loaded == ws)
        var restored = loaded
        let back = restored.restoreArchivedIsland(id: second)
        #expect(back)
        #expect(restored.islands.map(\.id) == [first, second, third])
        #expect(restored.selectedIslandID == second)
        #expect(restored.selectedWorktreeID == projectTwo.worktrees[0].id)
        #expect(restored.allSessionIDs == [a.id, b.id])
        #expect(restored.archivedIslands.isEmpty)
    }

    @Test func aRestoredIslandLeavesOutConversationsThatAreOpenAgain() {
        var ws = Workspace()
        let second = ws.addIsland(name: "second")
        var held = a
        held.agentSessionID = "held"
        let project = makeProject("two", sessions: [held, b])
        ws.addProject(project, to: second)
        ws.archiveIsland(id: second, at: when)
        var again = makeSession("again")
        (again.agent, again.agentSessionID) = (held.agent, "held")
        ws.addProject(makeProject("one", sessions: [again]), to: ws.islands[0].id)

        let ok = ws.restoreArchivedIsland(id: second)
        #expect(ok)
        #expect(ws.allSessionIDs == [again.id, b.id])
        #expect(invariantsHold(ws))
    }

    @Test func aRestoredIslandIsClampedToTheSwitcher() throws {
        var ws = Workspace()
        ws.addIsland(name: "second")
        let third = ws.addIsland(name: "third")
        ws.archiveIsland(id: third, at: when)
        ws.removeIsland(id: ws.islands[1].id)

        let ok = ws.restoreArchivedIsland(id: third)
        #expect(ok)
        #expect(ws.islands.map(\.id).last == third)
        #expect(ws.islands.count == 2)
    }

    @Test func theLastIslandAndUnknownIslandsCannotBeArchived() {
        var ws = Workspace()
        let before = ws
        let archivedLast = ws.archiveIsland(id: ws.islands[0].id)
        let archivedUnknown = ws.archiveIsland(id: UUID())
        #expect(archivedLast == nil && archivedUnknown == nil)
        #expect(ws == before)
    }

    @Test func anIslandWithSomethingLiveAgainStaysArchived() throws {
        var ws = Workspace()
        let second = ws.addIsland(name: "second")
        let project = makeProject("two", sessions: [a])
        ws.addProject(project, to: second)
        ws.archiveIsland(id: second, at: when)
        ws.addProject(makeProject("other", sessions: [a]), to: ws.islands[0].id)
        let before = ws

        let ok = ws.restoreArchivedIsland(id: second)
        #expect(!ok)
        let unknown = ws.restoreArchivedIsland(id: UUID())
        #expect(!unknown)
        #expect(ws == before)
        let deleted = ws.deleteArchivedIsland(id: second)
        #expect(deleted?.id == second)
        #expect(ws.archivedIslands.isEmpty)
    }

    @Test func theVersionIsRaisedOnlyWhileSomethingIsArchived() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WorkspaceStore(fileURL: url)
        var (ws, _, _, feat1, _) = fixture()
        let extra = ws.addIsland(name: "extra")

        try store.save(ws)
        #expect(try diskVersion(url) == 3)

        ws.archiveWorktree(id: feat1, at: when)
        try store.save(ws)
        #expect(try diskVersion(url) == Workspace.archiveSchemaVersion)
        #expect(Workspace.currentSchemaVersion == 6)

        ws.restoreArchivedWorktree(id: feat1)
        try store.save(ws)
        #expect(try diskVersion(url) == 3)

        ws.archiveIsland(id: extra, at: when)
        try store.save(ws)
        #expect(try diskVersion(url) == 5)
        ws.deleteArchivedIsland(id: extra)

        // With a run tab the version falls back to 4, not 3.
        ws.openTab(.orchestrator(runID: UUID()), in: feat1, preview: false)
        try store.save(ws)
        #expect(try diskVersion(url) == Workspace.orchestratorSchemaVersion)
    }

    @Test func filesWithoutTheArchiveKeysStillLoad() throws {
        let url = tempFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WorkspaceStore(fileURL: url)
        try store.save(fixture().ws)
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["archivedIslands"] = nil
        var islands = try #require(object["islands"] as? [[String: Any]])
        for i in islands.indices {
            var projects = try #require(islands[i]["projects"] as? [[String: Any]])
            for j in projects.indices { projects[j]["archivedWorktrees"] = nil }
            islands[i]["projects"] = projects
        }
        object["islands"] = islands
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let loaded = try store.load()
        #expect(!loaded.hasArchive)
        #expect(loaded.allWorktrees.count == 3)
    }

    @Test func relocatingTheMainCheckoutRebasesArchivedPathsToo() throws {
        var (ws, p, main, feat1, feat2) = fixture()
        ws.updateWorktree(id: feat1) { $0.path = URL(fileURLWithPath: "/tmp/p/.wt/one") }
        ws.updateWorktree(id: feat2) { $0.path = URL(fileURLWithPath: "/tmp/elsewhere/two") }
        ws.archiveWorktree(id: feat1, at: when)
        ws.archiveWorktree(id: feat2, at: when)

        let changes = ws.relocateWorktree(id: main, to: URL(fileURLWithPath: "/tmp/q"))
        let moved = changes.map { [$0.old.path, $0.new.path] }
        #expect(moved.contains(["/tmp/p/.wt/one", "/tmp/q/.wt/one"]))
        #expect(moved.contains { $0[0] == "/tmp/elsewhere/two" } == false)
        #expect(ws.archivedWorktree(id: feat1)?.worktree.path.path == "/tmp/q/.wt/one")
        #expect(ws.archivedWorktree(id: feat2)?.worktree.path.path == "/tmp/elsewhere/two")
        #expect(ws.project(id: p)?.folderURL.path == "/tmp/q")
    }

    @Test func everyKindOfNonLiveWorktreeCountsAsExisting() throws {
        var ws = Workspace()
        let first = ws.islands[0].id
        let liveProject = Project(name: "live", folderURL: URL(fileURLWithPath: "/tmp/live"))
        ws.addProject(liveProject, to: first)
        let liveMain = makeWorktree("live", isMain: true), archivedOne = makeWorktree("live-a")
        ws.addWorktree(liveMain, to: liveProject.id)
        ws.addWorktree(archivedOne, to: liveProject.id)
        ws.archiveWorktree(id: archivedOne.id, at: when)

        let second = ws.addIsland(name: "second")
        let inIsland = Project(name: "in", folderURL: URL(fileURLWithPath: "/tmp/in"))
        ws.addProject(inIsland, to: second)
        let islandMain = makeWorktree("in", isMain: true), islandFeat = makeWorktree("in-a")
        ws.addWorktree(islandMain, to: inIsland.id)
        ws.addWorktree(islandFeat, to: inIsland.id)
        ws.archiveWorktree(id: islandFeat.id, at: when)
        ws.archiveIsland(id: second, at: when)

        let ids = Set(ws.allArchivedWorktrees.map(\.id))
        #expect(ids == [archivedOne.id, islandMain.id, islandFeat.id])
        #expect(ws.allWorktrees.map(\.id) == [liveMain.id])
        // Archived tabs keep their runs alive, but only the archived set reports them.
        #expect(ws.allOrchestratorRunIDs.isEmpty)
        #expect(ws.hasArchive)
    }

    @Test func archivedRunTabsAreReportedAsArchivedRuns() throws {
        var (ws, _, _, feat1, _) = fixture()
        let run = UUID()
        ws.openTab(.orchestrator(runID: run), in: feat1, preview: false)
        #expect(ws.allOrchestratorRunIDs == [run])
        ws.archiveWorktree(id: feat1, at: when)
        #expect(ws.allOrchestratorRunIDs.isEmpty)
        #expect(ws.archivedOrchestratorRunIDs == [run])
    }
}
