import Foundation
import Testing
@testable import ArchipelCore

struct RunTabTests {
    func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("archipel-tests-\(UUID().uuidString)")
            .appendingPathComponent("workspace.json")
    }

    func cleanUp(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func diskVersion(_ url: URL) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return try (object?["schemaVersion"] as? Int).unwrapped()
    }

    /// A workspace with one project whose main worktree has one session.
    func makeWorkspace() -> (Workspace, Worktree.ID) {
        var ws = Workspace()
        let project = makeProject(sessions: [makeSession()])
        ws.addProject(project, to: ws.islands[0].id)
        return (ws, project.worktrees[0].id)
    }

    @Test func aRunTabRoundTrips() throws {
        let url = tempFile()
        defer { cleanUp(url) }
        let store = WorkspaceStore(fileURL: url)
        var (ws, worktreeID) = makeWorkspace()
        let run = UUID()
        ws.openTab(.orchestrator(runID: run), in: worktreeID, preview: false)

        try store.save(ws)
        let loaded = try store.load()
        #expect(loaded.tab(showingRun: run)?.content == .orchestrator(runID: run))
        #expect(loaded.allWorktrees.map(\.panes) == ws.allWorktrees.map(\.panes))
        #expect(invariantsHold(loaded))
    }

    @Test func existingTabKindsKeepTheirEncodedForm() throws {
        let encoded = try JSONEncoder().encode(TabContent.web(URL(string: "https://example.com")!))
        #expect(try JSONDecoder().decode(TabContent.self, from: encoded) == .web(URL(string: "https://example.com")!))
        let json = #"{"web": {"_0": "https://example.com"}}"#
        #expect(try JSONDecoder().decode(TabContent.self, from: Data(json.utf8)) == .web(URL(string: "https://example.com")!))
    }

    @Test func theVersionOnDiskFollowsWhetherARunTabExists() throws {
        let url = tempFile()
        defer { cleanUp(url) }
        let store = WorkspaceStore(fileURL: url)
        var (ws, worktreeID) = makeWorkspace()

        try store.save(ws)
        #expect(try diskVersion(url) == 3)

        let tab = try ws.openTab(.orchestrator(runID: UUID()), in: worktreeID, preview: false).unwrapped()
        try store.save(ws)
        #expect(try diskVersion(url) == 4)

        // Loading what a version 4 file holds must not pin the workspace at 4 for good.
        var loaded = try store.load()
        #expect(loaded.tab(id: tab) != nil)
        loaded.closeTab(id: tab)
        try store.save(loaded)
        #expect(try diskVersion(url) == 3)
        #expect(try store.load().allOrchestratorRunIDs.isEmpty)
    }

    @Test func aTabKindThisBuildDoesNotKnowIsDroppedWithoutQuarantine() throws {
        let url = tempFile()
        defer { cleanUp(url) }
        let store = WorkspaceStore(fileURL: url)
        var (ws, worktreeID) = makeWorkspace()
        let file = try ws.openTab(.file(URL(fileURLWithPath: "/tmp/a.swift")), in: worktreeID, preview: false).unwrapped()
        try store.save(ws)

        // The pane's tab array as a later build could have written it, with a kind added at the front.
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        func rewrite(_ value: Any) -> Any {
            if var dict = value as? [String: Any] {
                if var tabs = dict["tabs"] as? [[String: Any]] {
                    let unknown: [String: Any] = [
                        "id": UUID().uuidString,
                        "isPreview": false,
                        "content": ["hologram": ["scene": "x"]],
                    ]
                    tabs.insert(unknown, at: 0)
                    dict["tabs"] = tabs
                    dict["selectedTabID"] = unknown["id"]
                }
                return dict.mapValues(rewrite)
            }
            if let array = value as? [Any] { return array.map(rewrite) }
            return value
        }
        object = try #require(rewrite(object) as? [String: Any])
        try JSONSerialization.data(withJSONObject: object).write(to: url)

        let loaded = try store.load()
        #expect(loaded.tab(id: file) != nil)
        #expect(loaded.allSessions.count == 1)
        #expect(loaded.allWorktrees[0].panes.flatMap(\.tabs).count == 2)
        #expect(loaded.allWorktrees[0].panes[0].selectedTab != nil)
        #expect(invariantsHold(loaded))
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["workspace.json"])
    }

    @Test func aPaneWhoseOnlyTabWasUnknownStillHasAValidState() throws {
        let tabID = UUID()
        let json = """
        {"id": "\(UUID().uuidString)", "path": "file:///tmp/w/", "sessions": [], "isMain": true,
         "panes": [{"id": "\(UUID().uuidString)", "selectedTabID": "\(tabID.uuidString)",
                    "tabs": [{"id": "\(tabID.uuidString)", "isPreview": false, "content": {"hologram": {}}}]}]}
        """
        let worktree = try JSONDecoder().decode(Worktree.self, from: Data(json.utf8))
        #expect(worktree.panes.count == 1)
        #expect(worktree.panes[0].tabs.isEmpty)
        #expect(worktree.panes[0].selectedTabID == nil)
        #expect(worktree.panes[0].selectedTab == nil)
        #expect(worktree.focusedPane?.id == worktree.panes[0].id)

        // The empty pane goes once another one has tabs, as for any pane that lost its tabs.
        let other = Pane(tabs: [Tab(content: .file(URL(fileURLWithPath: "/tmp/a")))])
        var multi = worktree
        multi.panes.append(other)
        multi.normalize()
        #expect(multi.panes.map(\.id) == [other.id])
    }

    @Test func aPaneEmptiedByUnknownTabsGetsTheSessionsBack() throws {
        let session = makeSession()
        let tabID = UUID()
        let json = """
        {"id": "\(UUID().uuidString)", "path": "file:///tmp/w/", "isMain": true,
         "sessions": [\(String(decoding: try JSONEncoder().encode(session), as: UTF8.self))],
         "panes": [{"id": "\(UUID().uuidString)", "selectedTabID": "\(tabID.uuidString)",
                    "tabs": [{"id": "\(tabID.uuidString)", "isPreview": false, "content": {"hologram": {}}}]}]}
        """
        let worktree = try JSONDecoder().decode(Worktree.self, from: Data(json.utf8))
        #expect(worktree.panes[0].tabs.map(\.content) == [.session(session.id)])
        #expect(worktree.panes[0].selectedTabID == worktree.panes[0].tabs[0].id)
    }

    @Test func normalizeKeepsOneTabPerRun() {
        var (ws, worktreeID) = makeWorkspace()
        let run = UUID(), other = UUID()
        ws.updateWorktree(id: worktreeID) { worktree in
            worktree.panes[0].tabs.append(Tab(content: .orchestrator(runID: run)))
            worktree.panes[0].tabs.append(Tab(content: .orchestrator(runID: other)))
            worktree.panes.append(Pane(tabs: [Tab(content: .orchestrator(runID: run))]))
        }
        let worktree = ws.worktree(id: worktreeID)!
        #expect(worktree.orchestratorRunIDs == [run, other])
        #expect(worktree.panes.count == 1)
        #expect(invariantsHold(ws))
    }

    @Test func openingARunAgainSelectsItsTab() throws {
        var (ws, worktreeID) = makeWorkspace()
        let run = UUID()
        let first = try ws.openTab(.orchestrator(runID: run), in: worktreeID, preview: false).unwrapped()
        let file = try ws.openTab(.file(URL(fileURLWithPath: "/tmp/a")), in: worktreeID, preview: false).unwrapped()
        #expect(ws.worktree(id: worktreeID)?.focusedPane?.selectedTab?.id == file)

        let again = try ws.openTab(.orchestrator(runID: run), in: worktreeID, preview: false).unwrapped()
        #expect(again == first)
        #expect(ws.worktree(id: worktreeID)?.focusedPane?.selectedTab?.id == first)
        #expect(ws.worktree(id: worktreeID)?.orchestratorRunIDs == [run])
    }

    @Test func attentionIDsAndRunLookups() throws {
        var ws = Workspace()
        let session = makeSession()
        let a = makeProject("a", sessions: [session])
        let b = makeProject("b")
        ws.addProject(a, to: ws.islands[0].id)
        ws.addProject(b, to: ws.islands[0].id)
        let run1 = UUID(), run2 = UUID(), run3 = UUID()
        let wa = a.worktrees[0].id, wb = b.worktrees[0].id
        let tab1 = try ws.openTab(.orchestrator(runID: run1), in: wa, preview: false).unwrapped()
        ws.openTab(.orchestrator(runID: run2), in: wa, preview: false)
        let tab3 = try ws.openTab(.orchestrator(runID: run3), in: wb, preview: false).unwrapped()

        #expect(ws.worktree(id: wa)?.orchestratorRunIDs == [run1, run2])
        #expect(ws.worktree(id: wa)?.attentionIDs == [session.id, run1, run2])
        #expect(ws.worktree(id: wb)?.attentionIDs == [run3])
        #expect(ws.allOrchestratorRunIDs == [run1, run2, run3])
        #expect(ws.tab(showingRun: run1)?.id == tab1)
        #expect(ws.tab(showingRun: run3)?.id == tab3)
        #expect(ws.tab(showingRun: UUID()) == nil)
        #expect(ws.worktree(containingRun: run3)?.id == wb)
        #expect(ws.worktree(containingRun: run1)?.id == wa)
        #expect(ws.worktree(containingRun: UUID()) == nil)
    }
}

struct LossyTabDecodingTests {
    private func pane(tabs: String) throws -> Pane {
        let json = #"{"id":"\#(UUID().uuidString)","tabs":[\#(tabs)]}"#
        return try JSONDecoder().decode(Pane.self, from: Data(json.utf8))
    }

    /// The decoder passes over kinds it does not list, so a case added to `TabContent` without
    /// being listed there would be dropped by the very build that wrote it.
    @Test func everyTabKindIsKnownToTheLossyDecoder() throws {
        let contents: [TabContent] = [
            .session(UUID()), .file(URL(fileURLWithPath: "/tmp/a")), .diff(path: "a", staged: false),
            .web(URL(string: "https://example.com")!), .orchestrator(runID: UUID()),
        ]
        for content in contents {
            let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(content)) as? [String: Any]
            let kind = try #require(object?.keys.first)
            #expect(Pane.knownTabKinds.contains(kind))
        }
        #expect(Pane.knownTabKinds.count == contents.count)
    }

    @Test func aTabOfAnUnknownKindIsPassedOver() throws {
        let known = #"{"id":"\#(UUID().uuidString)","content":{"web":{"_0":"https://example.com"}},"isPreview":false}"#
        let unknown = #"{"id":"\#(UUID().uuidString)","content":{"whiteboard":{"boardID":"x"}},"isPreview":false}"#
        #expect(try pane(tabs: "\(unknown),\(known)").tabs.count == 1)
    }

    /// Damage is not a newer version. It fails the file, which the store then keeps a backup of.
    @Test func aDamagedTabOfAKnownKindStillFailsTheFile() {
        let missingID = #"{"content":{"orchestrator":{"runID":"\#(UUID().uuidString)"}},"isPreview":false}"#
        let badPayload = #"{"id":"\#(UUID().uuidString)","content":{"orchestrator":{"runID":"not-a-uuid"}},"isPreview":false}"#
        #expect(throws: (any Error).self) { _ = try pane(tabs: missingID) }
        #expect(throws: (any Error).self) { _ = try pane(tabs: badPayload) }
    }
}
