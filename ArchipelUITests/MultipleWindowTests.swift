import ArchipelCore
import XCTest

/// Several windows on one workspace. Worktrees move between windows during a test, so each test
/// follows its windows by identifier, which lasts as long as the window, and not by title, which
/// two windows can share.
final class MultipleWindowTests: ArchipelUITestCase {
    /// Starts with a window that leaves room on the runner's small display. One that fills it would
    /// end up right under the second window, where no click reaches it. The app takes its first
    /// frame from this default.
    private static let smallWindow = ["-NSWindow Frame main", "0 100 900 560 0 0 1024 768 "]

    // MARK: Opening

    func testNewWindowOpensOnTheOtherIslandAndTheFirstKeepsItsOwn() throws {
        let alpha = try sandbox.makeRepository(named: "alpha")
        let beta = try sandbox.makeRepository(named: "beta")
        let workspace = islandWorkspace([("Personal", [alpha]), ("Work", [beta])])
        try launch(with: workspace)
        assertExists(mainWindow(titled: "alpha - main"), "The first island should be selected at launch.")

        let (first, second) = openSecondWindow()

        assertExists(mainWindow(titled: "beta - main"), "The new window should show the island no window shows yet.")
        XCTAssertEqual(first.title, "alpha - main", "The first window must stay on its island.")
        XCTAssertEqual(second.title, "beta - main")
        assertExists(sidebarProject("alpha", in: first), "The first window should still list its island's projects.")
        XCTAssertFalse(sidebarProject("beta", in: first).exists, "The first window should not list the other island's projects.")
        assertExists(sidebarProject("beta", in: second), "The new window should list the second island's projects.")
        XCTAssertFalse(sidebarProject("alpha", in: second).exists)

        let islands = Set(workspace.islands.map(\.id))
        waitUntil("both windows are saved, each on its own island") {
            let places = try self.sandbox.savedWorkspace().windows
            return places.count == 2 && Set(places.compactMap(\.selectedIslandID)) == islands
        }
    }

    func testAWorktreeAddedInOneWindowShowsInTheSidebarOfBoth() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))
        assertExists(mainWindow(titled: "fixture - main"), "The main checkout should be selected at launch.")

        // One island, whose only free worktree the new window takes.
        let (first, second) = openSecondWindow()
        assertExists(mainWindow(titled: "fixture - feature"), "The new window should take the worktree nobody shows.")

        // The new window is in front, so the menu acts on it.
        chooseMenu("Project", "Add Worktree…")
        let branch = second.sheets.element(boundBy: 0).textFields["Branch"]
        assertExists(branch, "The Add Worktree sheet should open in the front window.")
        app.typeText("extra")
        let create = second.sheets.element(boundBy: 0).buttons["Create"]
        waitUntil("the name has been checked") { create.isEnabled }
        create.click()
        assertGone(second.sheets.element(boundBy: 0), "The sheet should close once the worktree exists.")

        assertExists(sidebarWorktree("extra", in: second), "The window that created it should list it.")
        assertExists(sidebarWorktree("extra", in: first), "The other window should list it as well, without being touched.")
        XCTAssertEqual(first.title, "fixture - main", "Adding a worktree must not move the other window's selection.")
    }

    func testOpenInNewWindowFromAWorktreeRowOpensThatWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let linked = Worktree(path: feature.path, branch: "feature", sessions: [.shell("Feature Shell")])
        try launch(with: repository.workspace(sessions: [.shell("Main Shell")], linkedWorktrees: [linked]))
        let firstID = mainWindow.identifier
        let first = window(identifier: firstID)
        assertExists(tab("Main Shell", in: first), "The seeded session should be shown.")

        sidebarWorktree("feature", in: first).rightClick()
        chooseContextMenu("Open in New Window")

        waitUntil("a second window is open") { self.mainWindowIdentifiers.count == 2 }
        let second = window(identifier: mainWindowIdentifiers.first { $0 != firstID } ?? "")
        assertExists(tab("Feature Shell", in: second), "The new window should show the worktree it was opened on.")
        XCTAssertEqual(second.title, "fixture - feature")
        XCTAssertEqual(first.title, "fixture - main", "The window it was opened from keeps its worktree.")
        XCTAssertTrue(tab("Main Shell", in: first).exists)
    }

    func testOpenInNewWindowFromTheIslandSwitcherOpensThatIsland() throws {
        let alpha = try sandbox.makeRepository(named: "alpha")
        let beta = try sandbox.makeRepository(named: "beta")
        try launch(with: islandWorkspace([("Personal", [alpha]), ("Work", [beta])]))
        let firstID = mainWindow.identifier
        let first = window(identifier: firstID)
        assertExists(mainWindow(titled: "alpha - main"), "The first island should be selected at launch.")

        first.buttons["Work"].rightClick()
        chooseContextMenu("Open in New Window")

        waitUntil("a second window is open") { self.mainWindowIdentifiers.count == 2 }
        let second = window(identifier: mainWindowIdentifiers.first { $0 != firstID } ?? "")
        assertExists(mainWindow(titled: "beta - main"), "The new window should show the island it was opened on.")
        XCTAssertEqual(second.title, "beta - main")
        XCTAssertEqual(first.title, "alpha - main", "The window it was opened from stays on its island.")
    }

    // MARK: Taking a worktree

    /// The peek zooms into the pane itself, so this skips `WorktreeFlight`.
    func testReturnInThePeekTakesTheWorktreeOfAnotherWindow() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(sessions: [.shell("Main Shell")], linkedWorktrees: [feature]), arguments: Self.smallWindow)
        let (first, second) = openSecondWindow()
        assertExists(mainWindow(titled: "fixture - feature"), "The new window should show the free worktree.")

        // A click on the selected row gives the list the keyboard.
        sidebarWorktree("feature", in: second).click()
        sidebarWorktree("main", in: second).hover()
        app.typeKey(" ", modifierFlags: [])
        assertExists(peekTitle, "Space over a worktree of another window should peek at it.")
        XCTAssertFalse(openElsewhere(in: first).exists, "Peeking alone must not take the worktree.")

        app.typeKey(.return, modifierFlags: [])
        assertExists(tab("Main Shell", in: second), "Return should bring the worktree here.")
        assertExists(openElsewhere(in: first), "The window that lost it should say where the worktree is.")
        assertGone(peekTitle, "The peek should close once its worktree is open.")
    }

    func testPickingTheWorktreeOfAnotherWindowTakesItAndShowHereTakesItBack() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let linked = Worktree(path: feature.path, branch: "feature", sessions: [.shell("Feature Shell")])
        try launch(with: repository.workspace(sessions: [.shell("Main Shell")], linkedWorktrees: [linked]), arguments: Self.smallWindow)
        assertExists(tab("Main Shell", in: mainWindow), "The main checkout's session should be shown at launch.")

        let (first, second) = openSecondWindow()
        assertExists(tab("Feature Shell", in: second), "The new window should show the free worktree.")

        // The second window takes the main checkout from the first.
        sidebarWorktree("main", in: second).click()
        assertExists(tab("Main Shell", in: second), "The window that was clicked should take the worktree.")
        assertExists(openElsewhere(in: first), "The window that lost it should say where the worktree is.")
        XCTAssertFalse(tab("Main Shell", in: first).exists, "A terminal can only be in one window.")
        XCTAssertFalse(openElsewhere(in: second).exists)

        // Show Here moves it back.
        bringToFront(first)
        showHereButton(in: first).click()
        assertExists(tab("Main Shell", in: first), "Show Here should bring the panes back.")
        assertExists(openElsewhere(in: second), "The other window should wait for it now.")
        assertGone(openElsewhere(in: first), "The window that has the worktree has no overlay.")
        XCTAssertFalse(tab("Main Shell", in: second).exists)

        // The shell that has moved is the one that gets the keys: the file lands in the main
        // checkout, where the other window's shell, in the feature worktree, would not put it.
        let terminal = terminalSurface(in: first)
        assertExists(terminal, "The terminal should be back in the window that took the worktree.")
        let marker = repository.url.appending(path: "tookover")
        runInTerminal("touch tookover", in: terminal) { FileManager.default.fileExists(atPath: marker.path) }
    }

    // MARK: Sheets

    func testASheetOpensOnlyInItsOwnWindowAndTheOtherStillReacts() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let linked = Worktree(path: feature.path, branch: "feature", sessions: [.shell("Feature Shell")])
        try launch(with: repository.workspace(sessions: [.shell("Main Shell"), .shell("Main Two")], linkedWorktrees: [linked]), arguments: Self.smallWindow)

        let (first, second) = openSecondWindow()
        assertExists(tab("Feature Shell", in: second), "The new window should show the free worktree.")

        chooseMenu("Project", "Add Worktree…")
        let sheet = second.sheets.element(boundBy: 0)
        assertExists(sheet.textFields["Branch"], "The sheet should open in the front window.")
        XCTAssertEqual(first.sheets.count, 0, "The other window must not show the sheet.")

        // Not blocked: a click in the other window goes through while the first one waits on its sheet.
        let main = tab("Main Shell", in: first), other = tab("Main Two", in: first)
        assertExists(main, "The first window should still show its panes.")
        assertExists(other, "The first window should show both tabs.")
        bringToFront(first)
        // Each in turn, so one of them was not selected before the click whichever the app starts on.
        other.click()
        waitUntil("the click is handled") { other.isSelected }
        main.click()
        waitUntil("the second click is handled") { main.isSelected }
        XCTAssertTrue(sheet.exists, "Clicking in another window must not dismiss the sheet.")
        XCTAssertEqual(first.sheets.count, 0)
    }

    // MARK: Closing and restoring

    func testCloseWindowClosesOnlyTheFrontOneAndTheWaitingWindowGetsItsWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let linked = Worktree(path: feature.path, branch: "feature", sessions: [.shell("Feature Shell")])
        try launch(with: repository.workspace(sessions: [.shell("Main Shell")], linkedWorktrees: [linked]))

        let (first, second) = openSecondWindow()
        sidebarWorktree("main", in: second).click()
        assertExists(openElsewhere(in: first), "The first window should be waiting for the main checkout.")
        let secondID = second.identifier

        app.typeKey("w", modifierFlags: [.command, .shift])

        waitUntil("only the first window is left") { self.mainWindowIdentifiers.count == 1 }
        XCTAssertFalse(window(identifier: secondID).exists, "The front window is the one that closes.")
        assertExists(tab("Main Shell", in: first), "The window that was waiting should get the worktree.")
        assertGone(openElsewhere(in: first), "Nothing holds the worktree any more.")
        waitUntil("the closed window is forgotten") { try self.sandbox.savedWorkspace().windows.count == 1 }
        XCTAssertEqual(try sandbox.savedWorkspace().allSessions.count, 2, "Closing a window must not close its sessions.")
    }

    func testQuittingAndRelaunchingBringsBackBothWindowsOnTheirIslands() throws {
        let alpha = try sandbox.makeRepository(named: "alpha")
        let beta = try sandbox.makeRepository(named: "beta")
        try launch(with: islandWorkspace([("Personal", [alpha]), ("Work", [beta])]))
        _ = openSecondWindow()
        assertExists(mainWindow(titled: "beta - main"), "The new window should show the second island.")
        waitUntil("both windows are saved") { try self.sandbox.savedWorkspace().windows.count == 2 }

        // Through the menu's own shortcut: the windows close on quit, which must not forget them.
        app.typeKey("q", modifierFlags: .command)
        waitUntil("the app has quit") { self.app.state == .notRunning }
        try launch(keepingState: true)

        assertExists(mainWindow(titled: "alpha - main"), "The first window should be back on its island.")
        assertExists(mainWindow(titled: "beta - main"), "The second window should be back on its island.")
        XCTAssertEqual(mainWindowIdentifiers.count, 2, "Exactly the two windows should come back.")
    }

    func testCommandWInAWindowShowingTheOverlayClosesNoTabOfTheOtherWindow() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let linked = Worktree(path: feature.path, branch: "feature", sessions: [.shell("Feature Shell")])
        try launch(with: repository.workspace(sessions: [.shell("Main Shell")], linkedWorktrees: [linked]), arguments: Self.smallWindow)

        let (first, second) = openSecondWindow()
        sidebarWorktree("main", in: second).click()
        assertExists(tab("Main Shell", in: second), "The second window should have taken the main checkout.")
        assertExists(openElsewhere(in: first), "The first window should show the overlay.")

        bringToFront(first)
        app.typeKey("w", modifierFlags: .command)

        // With no tab of its own, ⌘W closes the window like Close Window does. It must not reach
        // through to the other window's tab.
        waitUntil("the window showing the overlay is closed") { self.mainWindowIdentifiers.count == 1 }
        XCTAssertTrue(tab("Main Shell", in: second).exists, "The other window's tab must stay open.")
        XCTAssertEqual(try sandbox.savedWorkspace().allSessions.map(\.title).sorted(), ["Feature Shell", "Main Shell"])
        XCTAssertEqual(try sandbox.savedWorkspace().allWorktrees.first { $0.isMain }?.panes.flatMap(\.tabs).count, 1,
                       "The main checkout should still have its tab.")
    }
}

// MARK: - Looking into one window

private extension MultipleWindowTests {
    /// The queries of Elements.swift look in whichever window the tree lists first. With several
    /// open, a test names the window it means.
    func sidebarProject(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "sidebar.project")
            .matching(NSPredicate(format: "label == %@ OR value == %@ OR title == %@", name, name, name)).element(boundBy: 0)
    }

    func sidebarWorktree(_ name: String, in window: XCUIElement) -> XCUIElement {
        window.staticTexts.matching(identifier: "sidebar.worktree")
            .matching(NSPredicate(format: "label == %@ OR value == %@ OR title == %@", name, name, name)).element(boundBy: 0)
    }

    func tab(_ title: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "pane.tab")
            .matching(NSPredicate(format: "label == %@ OR value == %@ OR title == %@", title, title, title)).element(boundBy: 0)
    }

    func terminalSurface(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "terminal.surface").element(boundBy: 0)
    }

    /// What a window shows in place of the panes while another window has the worktree.
    func openElsewhere(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "openElsewhere").element(boundBy: 0)
    }

    func showHereButton(in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: "openElsewhere.showHere").element(boundBy: 0)
    }
}

/// The islands as `(name, repositories)`, each repository a project with its main checkout. The
/// first island is selected, and so is the main checkout of each island's first project.
private func islandWorkspace(_ islands: [(name: String, repositories: [FixtureRepository])]) -> Workspace {
    var workspace = Workspace(islands: [])
    var firstWorktrees: [Worktree.ID] = []
    for (name, repositories) in islands {
        let islandID = workspace.addIsland(name: name)
        for repository in repositories {
            let main = Worktree(path: repository.url, branch: "main", isMain: true)
            workspace.addProject(Project(name: repository.url.lastPathComponent, folderURL: repository.url, worktrees: [main]), to: islandID)
            if repository.url == repositories[0].url { firstWorktrees.append(main.id) }
        }
    }
    // Last, since selecting a worktree also selects its island.
    for id in firstWorktrees.reversed() { workspace.selectWorktree(id) }
    return workspace
}
