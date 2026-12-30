import Foundation
import Testing
@testable import ArchipelCore

struct WindowPlaceTests {
    /// Two islands, each with one project holding a main worktree and a feature worktree. The first
    /// window shows home's main checkout and remembers work's feature worktree.
    struct Fixture {
        var ws: Workspace
        let home: Island.ID, work: Island.ID
        let homeProject: Project.ID, workProject: Project.ID
        let homeMain: Worktree.ID, homeFeat: Worktree.ID
        let workMain: Worktree.ID, workFeat: Worktree.ID
        let first: WindowPlace.ID
    }

    func fixture() -> Fixture {
        var ws = Workspace()
        let home = ws.islands[0].id
        let work = ws.addIsland(name: "Work")
        let hp = makeProject("h"), wp = makeProject("w")
        ws.addProject(hp, to: home)
        ws.addProject(wp, to: work)
        let hf = makeWorktree("h-feat", branch: "feat"), wf = makeWorktree("w-feat", branch: "feat")
        ws.addWorktree(hf, to: hp.id)
        ws.addWorktree(wf, to: wp.id)
        ws.selectWorktree(hp.worktrees[0].id)
        return Fixture(
            ws: ws, home: home, work: work, homeProject: hp.id, workProject: wp.id,
            homeMain: hp.worktrees[0].id, homeFeat: hf.id, workMain: wp.worktrees[0].id, workFeat: wf.id,
            first: ws.activeWindowID
        )
    }

    // MARK: Holding

    @Test func oneWindowAlwaysHoldsItsSelection() {
        let f = fixture()
        #expect(f.ws.windows.count == 1)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)
        #expect(f.ws.openWorktreeIDs == [f.homeMain])
        #expect(!f.ws.isBlocked(f.first))
    }

    @Test func pickingAWorktreeTakesItAndMovingOnGivesItBack() {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        #expect(f.ws.activeWindowID == second)
        #expect(f.ws.window(holding: f.homeMain)?.id == second)
        #expect(f.ws.isBlocked(f.first))
        #expect(f.ws.openWorktreeID(in: f.first) == nil)
        // The first window still has it selected, so the sidebar keeps highlighting it.
        #expect(f.ws.window(id: f.first)?.selectedWorktreeID == f.homeMain)

        f.ws.selectWorktree(f.homeFeat)
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        #expect(f.ws.openWorktreeIDs == [f.homeMain, f.homeFeat])
        #expect(!f.ws.isBlocked(f.first))
    }

    @Test func pickingTheSameWorktreeAgainTakesItBack() {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        f.ws.setActiveWindow(f.first)
        #expect(f.ws.isBlocked(f.first))
        f.ws.selectWorktree(f.homeMain)
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        #expect(f.ws.isBlocked(second))
    }

    @Test func selectingATabClaimsItsWorktree() {
        var f = fixture()
        let session = makeSession()
        f.ws.addSession(session, to: f.homeMain)
        let second = f.ws.openWindow(on: f.work)
        f.ws.selectSession(session.id)
        #expect(f.ws.window(holding: f.homeMain)?.id == second)
        #expect(f.ws.isBlocked(f.first))
    }

    @Test func switchingIslandsNeverTakesAWorktreeFromAnotherWindow() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        #expect(f.ws.window(holding: f.workFeat)?.id == second)
        // Back on home, the second window remembers home's main checkout, which the first shows.
        f.ws.selectIsland(f.home)
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        #expect(f.ws.isBlocked(second))
        #expect(f.ws.window(holding: f.workFeat) == nil)

        // Once the first window leaves, the waiting one gets it.
        f.ws.inWindow(f.first) { [f] in $0.selectIsland(f.work) }
        #expect(f.ws.window(holding: f.homeMain)?.id == second)
        #expect(f.ws.window(holding: f.workFeat)?.id == f.first)
    }

    @Test func closingTheHolderHandsTheWorktreeToTheWaitingWindow() {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        #expect(f.ws.isBlocked(f.first))
        let closed = f.ws.closeWindow(second)
        #expect(closed)
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        #expect(f.ws.activeWindowID == f.first)
    }

    @Test func assigningTheSelectionDirectlyStillHandsOver() {
        var f = fixture()
        _ = f.ws.openWindow(worktree: f.homeMain)
        f.ws.selectedWorktreeIDByIsland[f.home] = f.homeFeat
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        #expect(f.ws.window(holding: f.homeFeat)?.id == f.ws.activeWindowID)
        f.ws.selectedIslandID = f.work
        #expect(f.ws.window(holding: f.homeFeat) == nil)
        #expect(f.ws.window(holding: f.workFeat)?.id == f.ws.activeWindowID)
    }

    @Test func aWaitingWindowPrefersTheActiveOne() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.home)
        let third = f.ws.openWindow(on: f.home)
        // Both newcomers had to settle for the feature worktree or nothing.
        #expect(f.ws.window(id: second)?.selectedWorktreeID == f.homeFeat)
        #expect(f.ws.window(id: third)?.selectedWorktreeID == nil)
        f.ws.inWindow(second) { [f] in $0.selectWorktree(f.homeMain) }
        f.ws.inWindow(third) { [f] in $0.selectWorktree(f.homeMain) }
        #expect(f.ws.window(holding: f.homeMain)?.id == third)
        // Third moves on while the first window is active: it gets the worktree, not second.
        f.ws.setActiveWindow(f.first)
        f.ws.inWindow(third) { [f] in $0.selectWorktree(f.workMain) }
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
    }

    // MARK: Removals with two windows

    @Test func removingAWorktreeMovesEveryWindowOnIt() {
        var f = fixture()
        f.ws.selectWorktree(f.homeFeat)
        let second = f.ws.openWindow(worktree: f.homeFeat)
        f.ws.removeWorktree(id: f.homeFeat)
        #expect(f.ws.windows.allSatisfy { $0.selectedWorktreeID == f.homeMain })
        // Landing is not a claim, so the active window gets it and the other waits.
        #expect(f.ws.window(holding: f.homeMain)?.id == second)
        #expect(f.ws.isBlocked(f.first))
    }

    @Test func removingAWorktreeFixesRememberedSelectionsOffscreen() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.home)
        f.ws.removeWorktree(id: f.workFeat)
        #expect(f.ws.window(id: f.first)?.selectedWorktreeIDByIsland[f.work] == f.workMain)
        #expect(f.ws.window(id: second)?.selectedWorktreeIDByIsland[f.work] == f.workMain)
    }

    @Test func removingAWorktreeLandsOnAFreeOneWhileAnotherWindowShowsTheMainCheckout() {
        var f = fixture()
        let spare = makeWorktree("h-spare", branch: "spare")
        f.ws.inWindow(f.first) { [f] in _ = $0.addWorktree(spare, to: f.homeProject, select: false) }
        let second = f.ws.openWindow(worktree: f.homeFeat)
        f.ws.archiveWorktree(id: f.homeFeat)
        #expect(f.ws.openWorktreeID(in: second) == spare.id)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)

        // Nothing of the project is free any more, but another project of the island is.
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        f.ws.removeWorktree(id: spare.id)
        #expect(f.ws.openWorktreeID(in: second) == other.worktrees[0].id)

        f.ws.removeProject(id: other.id)
        #expect(f.ws.window(id: second)?.selectedWorktreeID == f.homeMain)
        #expect(f.ws.isBlocked(second))
    }

    @Test func removingAProjectLandsOnAFreeWorktreeWhileAnotherWindowShowsTheNeighbour() {
        var f = fixture()
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        let second = f.ws.openWindow(worktree: other.worktrees[0].id)
        f.ws.removeProject(id: other.id)
        #expect(f.ws.openWorktreeID(in: second) == f.homeFeat)
    }

    @Test func removingAProjectMovesEveryWindowToTheNeighbour() {
        var f = fixture()
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        let second = f.ws.openWindow(on: f.home)
        f.ws.selectWorktree(f.homeFeat)
        f.ws.removeProject(id: f.homeProject)
        #expect(f.ws.window(id: f.first)?.selectedWorktreeID == other.worktrees[0].id)
        #expect(f.ws.window(id: second)?.selectedWorktreeID == other.worktrees[0].id)
        #expect(f.ws.window(holding: other.worktrees[0].id)?.id == second)
    }

    @Test func movingAProjectAwayMovesEveryWindowOnTheOldIsland() {
        var f = fixture()
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        let second = f.ws.openWindow(on: f.home)
        f.ws.moveProject(id: f.homeProject, to: f.work)
        for id in [f.first, second] {
            #expect(f.ws.window(id: id)?.selectedWorktreeIDByIsland[f.home] == other.worktrees[0].id)
        }
        // Each window still remembers what it had on work.
        #expect(f.ws.window(id: f.first)?.selectedWorktreeIDByIsland[f.work] == f.workFeat)
    }

    // MARK: Moving a project along with its windows

    @Test func windowsOnAMovedProjectFollowItAndTheActingOneTakesNothing() {
        var f = fixture()
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        let second = f.ws.openWindow(worktree: other.worktrees[0].id)
        // The second window moves the project whose main checkout the first one shows.
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.work)
        #expect(f.ws.window(id: f.first)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)
        #expect(f.ws.window(id: second)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: second) == f.homeFeat)
    }

    @Test func withNothingFreeTheActingWindowOnlyShowsTheIsland() {
        var f = fixture()
        f.ws.removeWorktree(id: f.homeFeat)
        let second = f.ws.openWindow(on: f.home)
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.work)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)
        #expect(f.ws.openWorktreeID(in: second) == f.workFeat)
    }

    @Test func aWindowAlreadyOnTheDestinationKeepsItsWorktree() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.work, at: 0)
        #expect(f.ws.openWorktreeID(in: second) == f.workFeat)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)
        #expect(f.ws.placement(ofProject: f.homeProject) == ProjectPlacement(islandID: f.work, index: 0))
    }

    @Test func twoWindowsOnOneWorktreeKeepWhichOfThemHasIt() {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        f.ws.setActiveWindow(f.first)
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.work)
        #expect(f.ws.openWorktreeID(in: second) == f.homeMain)
        #expect(f.ws.isBlocked(f.first))
    }

    @Test func undoingAMoveLeavesAnUninvolvedWindowWhereItIs() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.work)
        f.ws.moveProjectWithWindows(id: f.homeProject, to: f.home, at: 0, reveal: false)
        #expect(f.ws.openWorktreeID(in: second) == f.workFeat)
        #expect(f.ws.window(id: f.first)?.selectedIslandID == f.home)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeMain)
    }

    // MARK: Slow work

    @Test func slowWorkSelectsOnlyWhereTheWindowStillIs() throws {
        var f = fixture()
        let place = f.ws.activeWindow
        let second = f.ws.openWindow(on: f.work)
        let selected = f.ws.selectWorktree(f.homeFeat, ifStillAt: place)
        #expect(selected)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeFeat)
        #expect(f.ws.activeWindowID == second)

        // The window has moved on by now, another shows the worktree, or it was closed.
        let movedOn = f.ws.selectWorktree(f.homeMain, ifStillAt: place)
        #expect(!movedOn)
        let here = f.ws.activeWindow
        let taken = f.ws.selectWorktree(f.homeFeat, ifStillAt: here)
        #expect(!taken)
        f.ws.closeWindow(second)
        let closed = f.ws.selectWorktree(f.workMain, ifStillAt: here)
        #expect(!closed)
        #expect(f.ws.openWorktreeID(in: f.first) == f.homeFeat)
    }

    @Test func aRepositoryIsFoundInTheWindowThatShowsIt() {
        var f = fixture()
        let home = f.ws.project(id: f.homeProject)!.folderURL, work = f.ws.project(id: f.workProject)!.folderURL
        let second = f.ws.openWindow(on: f.work)
        #expect(f.ws.window(showingRepositoryAt: home)?.id == f.first)
        #expect(f.ws.window(showingRepositoryAt: work)?.id == second)
        f.ws.selectWorktree(f.homeFeat)
        #expect(f.ws.window(showingRepositoryAt: home)?.id == second)
        #expect(f.ws.window(showingRepositoryAt: work) == nil)
    }

    @Test func removingAnIslandMovesEveryWindowOnIt() {
        var f = fixture()
        let third = f.ws.addIsland(name: "Third")
        f.ws.selectIsland(f.work)
        let second = f.ws.openWindow(on: f.work)
        f.ws.inWindow(f.first) { [f] in $0.selectIsland(third) }
        let removed = f.ws.removeIsland(id: f.work)
        #expect(removed)
        #expect(f.ws.window(id: second)?.selectedIslandID == third)
        #expect(f.ws.window(id: f.first)?.selectedIslandID == third)
        #expect(f.ws.windows.allSatisfy { $0.selectedWorktreeIDByIsland[f.work] == nil })
    }

    // MARK: Opening and closing

    @Test func openingOnAWorktreeTakesItAndItsIsland() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.home, worktree: f.workMain)
        #expect(f.ws.window(id: second)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: second) == f.workMain)
    }

    @Test func openingOnAnIslandKeepsAFreeRememberedWorktree() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        #expect(f.ws.window(id: second)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: second) == f.workFeat)
        #expect(f.ws.window(id: second)?.selectedWorktreeIDByIsland[f.home] == f.homeMain)
    }

    @Test func openingOnAnIslandSkipsAHeldWorktreeMainCheckoutsFirst() {
        var f = fixture()
        let other = makeProject("h2")
        f.ws.addProject(other, to: f.home)
        let second = f.ws.openWindow(on: f.home)
        // h2's main checkout comes before h's feature worktree, even though h is listed first.
        #expect(f.ws.openWorktreeID(in: second) == other.worktrees[0].id)
    }

    @Test func openingOnAFullIslandSelectsNothing() {
        var f = fixture()
        _ = f.ws.openWindow(on: f.home)
        let third = f.ws.openWindow(on: f.home)
        #expect(f.ws.window(id: third)?.selectedIslandID == f.home)
        #expect(f.ws.window(id: third)?.selectedWorktreeID == nil)
        #expect(!f.ws.isBlocked(third))
    }

    @Test func openingWithoutATargetPicksAnIslandNoWindowShows() {
        var f = fixture()
        let second = f.ws.openWindow()
        #expect(f.ws.window(id: second)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: second) == f.workFeat)
        // Every island is shown now, so the next one shares the active window's island.
        let third = f.ws.openWindow()
        #expect(f.ws.window(id: third)?.selectedIslandID == f.work)
        #expect(f.ws.openWorktreeID(in: third) == f.workMain)
    }

    @Test func theLastWindowCannotBeClosed() {
        var f = fixture()
        let before = f.ws
        let closedLast = f.ws.closeWindow(f.first)
        #expect(!closedLast)
        #expect(f.ws == before)
        let closedUnknown = f.ws.closeWindow(UUID())
        #expect(!closedUnknown)
    }

    @Test func closingTheActiveWindowActivatesTheFirstRemaining() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        let third = f.ws.openWindow(on: f.home)
        f.ws.setActiveWindow(f.first)
        let closed = f.ws.closeWindow(f.first)
        #expect(closed)
        #expect(f.ws.activeWindowID == second)
        #expect(f.ws.windows.map(\.id) == [second, third])
    }

    @Test func activatingAWindowClaimsNothing() {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        f.ws.setActiveWindow(f.first)
        #expect(f.ws.window(holding: f.homeMain)?.id == second)
        f.ws.setActiveWindow(UUID())
        #expect(f.ws.activeWindowID == f.first)
    }

    // MARK: Jumps

    @Test func jumpsGoToTheHolderThenTheIslandThenTheActiveWindow() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.setActiveWindow(f.first)
        #expect(f.ws.windowForJump(to: f.workFeat) == second)
        // Nobody shows work's main checkout, but the second window is on its island.
        #expect(f.ws.windowForJump(to: f.workMain) == second)
        // Both on home: the active one wins.
        f.ws.inWindow(second) { [f] in $0.selectWorktree(f.homeFeat) }
        f.ws.setActiveWindow(second)
        f.ws.inWindow(f.first) { [f] in $0.selectIsland(f.home) }
        let unseen = makeWorktree("h-other", branch: "other")
        f.ws.inWindow(f.first) { [f] in _ = $0.addWorktree(unseen, to: f.homeProject) }
        f.ws.inWindow(f.first) { [f] in $0.selectWorktree(f.homeMain) }
        #expect(f.ws.windowForJump(to: unseen.id) == second)
        #expect(f.ws.windowForJump(to: f.workMain) == second)
        f.ws.setActiveWindow(f.first)
        #expect(f.ws.windowForJump(to: f.workMain) == f.first)
    }

    @Test func inWindowActsThereAndRestoresTheActiveWindow() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.inWindow(f.first) { [f] in $0.selectWorktree(f.homeFeat) }
        #expect(f.ws.activeWindowID == second)
        #expect(f.ws.window(id: f.first)?.selectedWorktreeID == f.homeFeat)
    }

    @Test func inWindowFallsBackToTheActiveWindowOnceClosed() {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.closeWindow(second)
        f.ws.inWindow(second) { [f] in $0.selectWorktree(f.workMain) }
        #expect(f.ws.activeWindowID == f.first)
        #expect(f.ws.window(id: f.first)?.selectedWorktreeID == f.workMain)
    }

    // MARK: Persistence

    func json(_ ws: Workspace) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ws)) as? [String: Any])
    }

    func decode(_ object: [String: Any]) throws -> Workspace {
        try JSONDecoder().decode(Workspace.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func aFileWithoutWindowsLoadsAsOneWindow() throws {
        let f = fixture()
        var object = try json(f.ws)
        object["windows"] = nil
        object["activeWindowID"] = nil
        let loaded = try decode(object)
        #expect(loaded.windows.count == 1)
        #expect(loaded.selectedIslandID == f.home)
        #expect(loaded.selectedWorktreeIDByIsland == f.ws.selectedWorktreeIDByIsland)
        #expect(loaded.openWorktreeID(in: loaded.activeWindowID) == f.homeMain)
    }

    @Test func windowsRoundTripThroughTheStore() throws {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        f.ws.inWindow(second) { [f] in $0.selectWorktree(f.homeMain) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("archipel-tests-\(UUID().uuidString)")
            .appendingPathComponent("workspace.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = WorkspaceStore(fileURL: url)
        try store.save(f.ws)
        let loaded = try store.load()
        #expect(loaded == f.ws)
        #expect(loaded.windows.map(\.id) == [f.first, second])
        #expect(loaded.activeWindowID == second)
        #expect(loaded.window(holding: f.homeMain)?.id == second)
        #expect(loaded.isBlocked(f.first))

        // The old keys still describe the active window, for builds that read only those.
        let object = try json(f.ws)
        #expect(object["selectedIslandID"] as? String == f.home.uuidString)
    }

    @Test func eachWindowKeepsItsOwnLayout() throws {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        let bare = WindowLayout(isSidebarCollapsed: true, showsInspector: false, inspectorTab: "files")
        let full = WindowLayout(isSidebarCollapsed: false, showsInspector: true, inspectorTab: "changes")
        f.ws.setLayout(full, ofWindow: f.first)
        f.ws.setLayout(bare, ofWindow: second)
        f.ws.setLayout(bare, ofWindow: UUID())
        let loaded = try decode(json(f.ws))
        #expect(loaded == f.ws)
        #expect(loaded.windows.map(\.layout) == [full, bare])
        #expect(f.ws.window(id: f.ws.openWindow())?.layout == nil)
    }

    @Test func aWindowWithoutAReadableLayoutIsKept() throws {
        var f = fixture()
        f.ws.openWindow(on: f.work)
        for index in f.ws.windows.indices {
            f.ws.setLayout(WindowLayout(isSidebarCollapsed: true, showsInspector: true, inspectorTab: "files"), ofWindow: f.ws.windows[index].id)
        }
        var object = try json(f.ws)
        var windows = try #require(object["windows"] as? [[String: Any]])
        windows[0]["layout"] = nil
        windows[1]["layout"] = ["isSidebarCollapsed": "yes"]
        object["windows"] = windows
        let loaded = try decode(object)
        #expect(loaded.windows.map(\.id) == f.ws.windows.map(\.id))
        #expect(loaded.windows.allSatisfy { $0.layout == nil })
        #expect(loaded.windows.map(\.selectedWorktreeID) == f.ws.windows.map(\.selectedWorktreeID))
    }

    @Test func holdersAreWorkedOutActiveWindowFirstAfterLoading() throws {
        var f = fixture()
        let second = f.ws.openWindow(worktree: f.homeMain)
        f.ws.setActiveWindow(f.first)
        f.ws.selectWorktree(f.homeMain)
        f.ws.setActiveWindow(second)
        #expect(f.ws.window(holding: f.homeMain)?.id == f.first)
        let loaded = try decode(json(f.ws))
        #expect(loaded.window(holding: f.homeMain)?.id == second)
    }

    @Test func aMalformedWindowListFallsBackToTheOldKeys() throws {
        var f = fixture()
        _ = f.ws.openWindow(on: f.work)
        for garbage in ["nope", [["id": "not a uuid"]], [:] as [String: Any]] as [Any] {
            var object = try json(f.ws)
            object["windows"] = garbage
            let loaded = try decode(object)
            #expect(loaded.windows.count == 1)
            #expect(loaded.selectedIslandID == f.work)
            #expect(loaded.selectedWorktreeID == f.workFeat)
        }
        var object = try json(f.ws)
        object["activeWindowID"] = 42
        #expect(try decode(object).windows.count == 2)
    }

    @Test func theOldKeysWinWhenTheyDisagreeWithTheActiveWindow() throws {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        var object = try json(f.ws)
        object["selectedIslandID"] = f.home.uuidString
        object["selectedWorktreeIDByIsland"] = [f.home.uuidString, f.homeFeat.uuidString]
        let loaded = try decode(object)
        #expect(loaded.activeWindowID == second)
        #expect(loaded.selectedIslandID == f.home)
        #expect(loaded.selectedWorktreeIDByIsland == [f.home: f.homeFeat])
        #expect(loaded.window(id: f.first)?.selectedWorktreeID == f.homeMain)
    }

    @Test func staleSelectionsInSavedWindowsAreDropped() throws {
        var f = fixture()
        let second = f.ws.openWindow(on: f.work)
        var object = try json(f.ws)
        var windows = try #require(object["windows"] as? [[String: Any]])
        let gone = UUID().uuidString
        windows[0]["selectedIslandID"] = gone
        windows[0]["selectedWorktreeIDByIsland"] = [f.home.uuidString, f.homeMain.uuidString, f.work.uuidString, gone]
        // A copy of the second window under the same id is dropped rather than shown twice.
        windows.append(windows[1])
        object["windows"] = windows
        let loaded = try decode(object)
        #expect(loaded.windows.map(\.id) == [f.first, second])
        #expect(loaded.window(id: f.first)?.selectedIslandID == f.home)
        #expect(loaded.window(id: f.first)?.selectedWorktreeIDByIsland == [f.home: f.homeMain])
    }
}
