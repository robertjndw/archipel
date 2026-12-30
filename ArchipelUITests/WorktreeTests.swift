import ArchipelCore
import XCTest

final class WorktreeTests: ArchipelUITestCase {
    private func openAddWorktreeSheet() {
        chooseMenu("Project", "Add Worktree…")
        assertExists(branchField, "The Add Worktree sheet did not come up.")
    }

    func testCreatingAWorktreeOnANewBranch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try launch(with: repository.workspace())

        openAddWorktreeSheet()
        app.typeText("feature-login")
        assertExists(sheet.buttons["Create Branch “feature-login”"], "Typing an unknown name should offer to create that branch.")
        let create = sheet.buttons["Create"]
        waitUntil("the name has been checked") { create.isEnabled }
        create.click()

        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("feature-login"), "The new worktree should be in the sidebar.")
        assertExists(mainWindow(titled: "fixture - feature-login"),
                     "The new worktree should be selected.")

        // New worktrees go under the configured root, one folder per project.
        let expected = sandbox.worktreesRoot.appending(path: "fixture/feature-login").path
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, expected])
        XCTAssertTrue(try repository.branches.contains("feature-login"))
        XCTAssertEqual(try repository.git(["rev-parse", "--abbrev-ref", "HEAD"], in: URL(fileURLWithPath: expected)), "feature-login")
        waitUntil("the worktree is saved") {
            try sandbox.savedWorkspace().allWorktrees.map(\.path.path) == [repository.url.path, expected]
        }
    }

    func testAnInvalidBranchNameCannotBeCreated() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try launch(with: repository.workspace())

        openAddWorktreeSheet()
        // Two dots in a row are not allowed in a ref name.
        app.typeText("bad..name")
        assertExists(sheet.buttons["Not a valid branch name"], "The create row should say the name is invalid.")
        XCTAssertFalse(sheet.buttons["Create"].isEnabled, "An invalid name must not be creatable.")
        // Return is the default action and has to be refused as well.
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(sheet.exists, "Return on an invalid name should leave the sheet open.")

        // Fixing the name makes the same sheet usable again.
        replaceText(with: "good-name")
        assertExists(sheet.buttons["Create Branch “good-name”"], "The create row should follow the field.")
        waitUntil("the corrected name is accepted") { self.sheet.buttons["Create"].isEnabled }
        sheet.buttons["Cancel"].click()
        assertGone(sheet, "Cancel should close the sheet.")

        XCTAssertEqual(try repository.branches, ["main"])
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path])
        XCTAssertEqual(sidebarWorktrees.count, 1)
    }

    func testAddingAWorktreeForAnExistingBranch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try repository.git("branch", "release")
        try launch(with: repository.workspace())

        openAddWorktreeSheet()
        app.typeText("release")
        let add = sheet.buttons["Add"]
        assertExists(add, "An exact match should be added, not created.")
        add.click()

        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("release"), "The worktree should be in the sidebar.")
        let expected = sandbox.worktreesRoot.appending(path: "fixture/release").path
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, expected])
        XCTAssertEqual(try repository.branches.sorted(), ["main", "release"])
    }

    func testABranchHeldByADeletedWorktreeIsOnlyReleasedWhenConfirmed() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        // Made outside the app and deleted by hand: git still has it registered, with its branch.
        let elsewhere = sandbox.worktreesRoot.appending(path: "elsewhere", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let stale = try repository.addWorktree(branch: "feature", in: elsewhere)
        try FileManager.default.removeItem(at: stale.path)
        try launch(with: repository.workspace())

        openAddWorktreeSheet()
        app.typeText("feature")
        let add = sheet.buttons["Add"]
        assertExists(add, "An exact match should be added, not created.")
        add.click()

        // A moved folder looks the same as a deleted one, and dropping its registration would
        // break it, so nothing is dropped before the user has said which it is.
        let release = app.buttons.matching(NSPredicate(format: "label == %@ OR title == %@", "Release Branch", "Release Branch")).element(boundBy: 0)
        assertExists(release, "Using a branch held by a missing worktree should ask first.")
        XCTAssertEqual(try repository.worktreePaths.count, 2, "Nothing may be dropped before the answer.")
        release.click()

        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("feature"), "The worktree should be in the sidebar.")
        let expected = sandbox.worktreesRoot.appending(path: "fixture/feature").path
        waitUntil("the branch moved to the new worktree") { try repository.worktreePaths == [repository.url.path, expected] }
    }

    func testRemovingAWorktreeKeepsItsFolderUnlessAsked() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        assertExists(sheet.buttons["Remove"], "Removing a worktree should ask first.")
        sheet.buttons["Remove"].click()

        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "The folder was not asked to be deleted.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, feature.path.path])
        XCTAssertTrue(try repository.branches.contains("feature"))
    }

    func testUndoingTheRemovalOfAWorktreeWhoseFolderWasKept() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        assertExists(sheet.buttons["Remove"], "Removing a worktree should ask first.")
        sheet.buttons["Remove"].click()
        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")

        undo()
        assertExists(sidebarWorktree("feature"), "Undo should put the worktree back in the sidebar.")
        waitUntil("the worktree is saved again") {
            try sandbox.savedWorkspace().allWorktrees.map(\.path.path) == [repository.url.path, feature.path.path]
        }
        // It is in the sidebar again, so offering it as a folder on disk would list it twice.
        XCTAssertFalse(mainWindow.buttons["1 more worktree on disk"].exists)

        redo()
        assertGone(sidebarWorktree("feature"), "Redo should remove it again.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "Redo must keep the folder as well.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, feature.path.path])
    }

    func testRemovingAWorktreeWithItsFolderCannotBeUndone() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        let deleteFolder = sheet.switches.element(boundBy: 0)
        assertExists(deleteFolder, "The sheet should offer to delete the folder.")
        deleteFolder.click()
        sheet.buttons["Delete"].click()
        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        assertGone(sheet, "The sheet should close once git is done.")

        app.menuBars.menuBarItems["Edit"].click()
        XCTAssertFalse(menuItem("Edit", "Undo").isEnabled, "A deleted folder cannot be brought back by undo.")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testReturnDoesNotDeleteAWorktreesFolder() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        assertExists(sheet.staticTexts["Remove the worktree “feature”?"], "The sheet should name what it removes.")
        let deleteFolder = sheet.switches.element(boundBy: 0)
        assertExists(deleteFolder, "The sheet should offer to delete the folder.")
        deleteFolder.click()
        assertExists(sheet.buttons["Delete"], "With the folder checked the button should say Delete.")
        app.typeKey(.return, modifierFlags: [])

        // Escape is handled after Return, so by then a removal would have begun.
        app.typeKey(.escape, modifierFlags: [])
        assertGone(sheet, "Escape should close the sheet.")
        XCTAssertTrue(sidebarWorktree("feature").exists, "Return must not remove the worktree.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "Return must not delete the folder.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, feature.path.path])
    }

    func testRemovingAWorktreeWithItsFolderAndBranch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        let deleteFolder = sheet.switches.element(boundBy: 0)
        let deleteBranch = sheet.switches.element(boundBy: 1)
        assertExists(deleteFolder, "The sheet should offer to delete the folder.")
        XCTAssertFalse(deleteBranch.isEnabled, "The branch can only go together with the folder.")
        deleteFolder.click()
        waitUntil("the branch switch is enabled") { deleteBranch.isEnabled }
        deleteBranch.click()
        let delete = sheet.buttons["Delete"]
        assertExists(delete, "With the folder checked the button should say Delete.")
        delete.click()

        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        waitUntil("git has forgotten the worktree and its branch") {
            try repository.worktreePaths == [repository.url.path] && repository.branches == ["main"]
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: feature.path.path), "The folder should be gone from disk.")
        // The main checkout takes the selection over.
        assertExists(mainWindow(titled: "fixture - main"),
                     "The main checkout should be selected after the removal.")
    }

    func testRemovingSeveralWorktreesPickedTogether() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let first = try repository.addWorktree(branch: "first", in: sandbox.worktreesRoot)
        let second = try repository.addWorktree(branch: "second", in: sandbox.worktreesRoot)
        let third = try repository.addWorktree(branch: "third", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [first, second, third]))

        sidebarWorktree("first").click()
        XCUIElement.perform(withKeyModifiers: .command) { sidebarWorktree("third").click() }
        // Picking a second row adds to the selection without switching what the window shows.
        assertExists(mainWindow(titled: "fixture - first"), "⌘-click should not change the shown worktree.")

        sidebarWorktree("third").rightClick()
        chooseContextMenu("Remove 2 Worktrees…")
        assertExists(sheet.buttons["Remove"], "Removing several worktrees should ask once.")
        let deleteFolders = sheet.switches.element(boundBy: 0)
        let deleteBranches = sheet.switches.element(boundBy: 1)
        deleteFolders.click()
        waitUntil("the branch switch is enabled") { deleteBranches.isEnabled }
        deleteBranches.click()
        sheet.buttons["Delete"].click()

        assertGone(sidebarWorktree("first"), "The first picked worktree should leave the sidebar.")
        assertGone(sidebarWorktree("third"), "The second picked worktree should leave the sidebar.")
        assertExists(sidebarWorktree("second"), "A worktree that was not picked stays.")
        waitUntil("git has forgotten both worktrees and their branches") {
            try repository.worktreePaths == [repository.url.path, second.path.path]
                && repository.branches.sorted() == ["main", "second"]
        }
    }

    func testTheProjectMenuRemovesEveryPickedWorktreeButThePrimaryCheckout() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let other = try repository.addWorktree(branch: "other", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature, other]))

        sidebarWorktree("main").click()
        XCUIElement.perform(withKeyModifiers: .shift) { sidebarWorktree("other").click() }
        // The primary checkout is picked too, but it cannot be removed, so only two are counted.
        chooseMenu("Project", "Remove 2 Worktrees…")
        sheet.buttons["Remove"].click()

        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        assertGone(sidebarWorktree("other"), "The worktree should leave the sidebar.")
        assertExists(sidebarWorktree("main"), "The primary checkout stays.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "The folders were not asked to be deleted.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path.path), "The folders were not asked to be deleted.")
    }

    func testAWorktreeMadeOutsideTheAppIsSuggested() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        // In git's list, but not in the workspace the app starts with.
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace())

        let suggestion = mainWindow.buttons["1 more worktree on disk"]
        assertExists(suggestion, "A worktree git knows about should be offered under its project.")
        XCTAssertFalse(sidebarWorktree("feature").exists, "A suggestion is not in the sidebar until it is accepted.")
        suggestion.click()
        let add = app.popovers.buttons["Add"]
        assertExists(add, "The suggestion should open its list.")
        add.click()

        assertExists(sidebarWorktree("feature"), "The accepted worktree should be in the sidebar.")
        assertGone(suggestion, "Nothing is left to suggest.")
        waitUntil("the worktree is saved") {
            try sandbox.savedWorkspace().allWorktrees.map(\.path.path) == [repository.url.path, feature.path.path]
        }
    }

    func testRemovingAWorktreeWhoseFolderIsGone() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        // Deleted by hand, so git still has it registered and its branch counts as checked out.
        try FileManager.default.removeItem(at: feature.path)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        assertExists(mainWindow.staticTexts["Folder missing"], "A worktree without its folder should say so.")
        sidebarWorktree("feature").click()
        chooseMenu("Project", "Remove Worktree…")
        assertExists(sheet.buttons["Remove"], "Removing a worktree should ask first.")
        XCTAssertEqual(sheet.switches.count, 0, "With the folder gone there is nothing to offer to delete.")
        sheet.buttons["Remove"].click()

        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        waitUntil("git has dropped the leftover registration") { try repository.worktreePaths == [repository.url.path] }
        // The branch was not asked to be deleted, and is free to be checked out again.
        XCTAssertEqual(try repository.branches.sorted(), ["feature", "main"])
    }

    func testAWorktreeWhoseFolderIsGoneOffersToLocateIt() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try FileManager.default.removeItem(at: feature.path)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        assertExists(mainWindow.staticTexts["Folder missing"], "A worktree without its folder should say so.")
        sidebarWorktree("feature").rightClick()
        let locate = app.menuItems["Locate Folder…"]
        waitUntil("the context menu offers Locate Folder") { locate.isHittable }
        XCTAssertTrue(locate.isEnabled)
        let finder = app.menuItems.matching(NSPredicate(format: "title == %@", "Show in Finder"))
            .allElementsBoundByIndex.first(where: \.isHittable)
        XCTAssertEqual(finder?.isEnabled, false, "There is no folder to show.")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testLocatingAMissingWorktreeRefusesAnUnrelatedRepository() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try FileManager.default.removeItem(at: feature.path)
        let unrelated = try sandbox.makeRepository(named: "unrelated")
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        assertExists(mainWindow.staticTexts["Folder missing"], "A worktree without its folder should say so.")
        sidebarWorktree("feature").rightClick()
        chooseContextMenu("Locate Folder…")
        // The panel's confirm button carries the prompt the app gave it.
        let locate = dialogButton("Locate")
        assertExists(locate, "Locate Folder… should open a folder picker.")
        // Go to Folder, as in ProjectTests: the one way to name a folder without clicking through
        // whatever the panel shows on this machine.
        app.typeKey("g", modifierFlags: [.command, .shift])
        let goToField = app.sheets.textFields.element(boundBy: 0)
        assertExists(goToField, "The open panel did not show its Go to Folder field.")
        app.typeText(unrelated.url.path)
        app.typeKey(.return, modifierFlags: [])
        waitUntil("the panel accepts the folder") { locate.isEnabled }
        locate.click()

        let refusal = staticText(containing: "unrelated isn't a linked git worktree")
        assertExists(refusal, "A folder that is not the worktree should be refused with the reason.")
        // OK is the alert's default button.
        app.typeKey(.return, modifierFlags: [])
        assertGone(refusal, "OK should close the alert.")
        assertExists(mainWindow.staticTexts["Folder missing"], "The worktree should still be missing its folder.")
        XCTAssertEqual(try sandbox.savedWorkspace().allWorktrees.map(\.path.path), [repository.url.path, feature.path.path],
                       "The worktree must keep the folder it had.")
    }

    func testRemovingPickedWorktreesLeavesNoPickBehind() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let first = try repository.addWorktree(branch: "first", in: sandbox.worktreesRoot)
        let second = try repository.addWorktree(branch: "second", in: sandbox.worktreesRoot)
        let third = try repository.addWorktree(branch: "third", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [first, second, third]))

        sidebarWorktree("main").click()
        XCUIElement.perform(withKeyModifiers: .shift) { sidebarWorktree("second").click() }
        chooseMenu("Project", "Remove 2 Worktrees…")
        assertExists(sheet.buttons["Remove"], "Removing several worktrees should ask once.")
        sheet.buttons["Remove"].click()
        assertGone(sidebarWorktree("first"), "The first picked worktree should leave the sidebar.")
        assertGone(sidebarWorktree("second"), "The second picked worktree should leave the sidebar.")

        // The primary checkout is all that is left of the pick, and one row is no batch.
        sidebarWorktree("main").rightClick()
        XCTAssertNotNil(shownMenuItem("Primary Checkout Can't Be Removed"), "The row should have its own menu back.")
        XCTAssertFalse(menuShows("Copy Paths"), "The batch menu should be gone with the batch.")
        app.typeKey(.escape, modifierFlags: [])

        // Removed picks that come back must not bring the batch back with them.
        undo()
        let restored = [sidebarWorktree("first"), sidebarWorktree("second")]
        waitUntil("undo brings a removed worktree back") { restored.contains(where: \.exists) }
        let row = try XCTUnwrap(restored.first(where: \.exists))
        row.rightClick()
        XCTAssertNotNil(shownMenuItem("Remove Worktree…"), "A restored row should have its own menu.")
        XCTAssertFalse(menuShows("Copy Paths"), "A restored row should not be part of a batch.")
        app.typeKey(.escape, modifierFlags: [])
    }

    func testSwitchingToABranchThatOnlyExistsOnTheRemoteTracksIt() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let remote = try sandbox.makeRemote(for: repository)
        let elsewhere = try sandbox.clone(remote, named: "elsewhere")
        try elsewhere.git("switch", "--quiet", "-c", "from-elsewhere")
        let pushed = try elsewhere.commit("other.txt", "from elsewhere\n", message: "start from-elsewhere")
        try elsewhere.git("push", "--quiet", "--set-upstream", "origin", "from-elsewhere")
        try repository.git("fetch", "--quiet")
        try launch(with: repository.workspace())

        chooseMenu("Project", "Switch Branch…")
        assertExists(paletteField, "The branch list did not come up.")
        app.typeText("from-elsewhere")
        let row = paletteRow(startingWith: "origin/from-elsewhere")
        assertExists(row, "The remote branch should be offered.")
        // A name the remote has means that branch, not a new one off main.
        XCTAssertFalse(paletteRow(startingWith: "Create Branch").exists, "Typing a remote branch's name must not offer to create it.")
        row.click()

        assertGone(paletteField, "The branch list should close after the switch.")
        waitUntil("the repository is on the remote branch") { try repository.currentBranch == "from-elsewhere" }
        XCTAssertEqual(try repository.upstream(of: "from-elsewhere"), "origin/from-elsewhere", "The new branch should track the remote one.")
        XCTAssertEqual(try repository.sha(of: "HEAD"), pushed, "The branch should start where the remote one is.")
        XCTAssertEqual(try repository.branches.sorted(), ["from-elsewhere", "main"], "No other branch should be made.")
        assertExists(sidebarWorktree("from-elsewhere"), "The sidebar should show the branch that is checked out now.")
    }

    func testThePrimaryCheckoutCannotBeRemoved() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try launch(with: repository.workspace())

        app.menuBars.menuBarItems["Project"].click()
        XCTAssertFalse(menuItem("Project", "Remove Worktree…").isEnabled)
        app.typeKey(.escape, modifierFlags: [])
    }

    func testSwitchingTheBranchOfAWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try repository.git("branch", "release")
        try launch(with: repository.workspace())

        chooseMenu("Project", "Switch Branch…")
        assertExists(paletteField, "The branch list did not come up.")
        app.typeText("release")
        let row = paletteRow(startingWith: "release")
        assertExists(row, "The other branch should be offered.")
        row.click()

        assertGone(paletteField, "The branch list should close after the switch.")
        waitUntil("the repository is on the new branch") { try repository.currentBranch == "release" }
        assertExists(sidebarWorktree("release"), "The sidebar should show the branch that is checked out now.")
        waitUntil("the new branch is saved") { try sandbox.savedWorkspace().allWorktrees.map(\.branch) == ["release"] }
    }

    /// The branches a test did not make itself: two lowercase words, behind whatever branch prefix
    /// the app is set to (none in the test configuration).
    private func generatedBranches(in repository: FixtureRepository) throws -> [String] {
        try repository.branches.filter { $0.range(of: "^([a-z0-9._-]+/)*[a-z]+-[a-z]+$", options: .regularExpression) != nil && $0 != "main" }
    }

    func testStartingAWorktreeWithoutABranchFromTheSheet() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try launch(with: repository.workspace())

        openAddWorktreeSheet()
        assertExists(startWithoutBranchRow, "An empty field should offer to start without a branch.")
        waitUntil("the row can be created") { self.sheet.buttons["Create"].isEnabled }
        // Selected from the start, so Return is all it takes.
        app.typeKey(.return, modifierFlags: [])

        assertGone(sheet, "The sheet should close once the worktree exists.")
        waitUntil("a second worktree is in the sidebar") { self.sidebarWorktrees.count == 2 }
        var branches: [String] = []
        waitUntil("git has the generated branch") {
            branches = try self.generatedBranches(in: repository)
            return branches.count == 1
        }
        let words = try XCTUnwrap(branches.first?.split(separator: "/").last.map(String.init))
        XCTAssertEqual(try repository.branches.sorted(), ["main", branches[0]].sorted(), "No other branch should be made.")
        assertExists(sidebarWorktree(branches[0]), "The row should be titled with the generated branch.")
        // The folder is the bare words, whatever prefix the branch has.
        let folder = sandbox.worktreesRoot.appending(path: "fixture/\(words)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "The worktree's folder should exist.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, folder.path])
    }

    func testNewWorktreeFromTheProjectMenuNeedsNoSheet() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try launch(with: repository.workspace())

        chooseMenu("Project", "New Worktree")
        waitUntil("a second worktree is in the sidebar") { self.sidebarWorktrees.count == 2 }
        XCTAssertFalse(sheet.exists, "New Worktree must not ask anything.")
        waitUntil("git has the generated branch") { try self.generatedBranches(in: repository).count == 1 }
        XCTAssertEqual(try repository.worktreePaths.count, 2)
    }

    func testRenamingTheBranchOfAnUnpublishedWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let generated = try repository.addWorktree(branch: "quiet-harbor", in: sandbox.worktreesRoot, placeholder: true)
        try launch(with: repository.workspace(linkedWorktrees: [generated]))

        sidebarWorktree("quiet-harbor").click()
        assertExists(mainWindow(titled: "fixture - quiet-harbor"), "The new worktree should be selected.")
        // Disabled until the first status poll has said there is no upstream, so the menu is
        // opened until the item is enabled.
        waitUntil("the context menu offers Rename Branch…") {
            self.sidebarWorktree("quiet-harbor").rightClick()
            defer { self.app.typeKey(.escape, modifierFlags: []) }
            let rename = self.app.menuItems.matching(NSPredicate(format: "title == %@", "Rename Branch…"))
                .allElementsBoundByIndex.first(where: \.isHittable)
            return rename?.isEnabled == true
        }
        sidebarWorktree("quiet-harbor").rightClick()
        chooseContextMenu("Rename Branch…")

        assertExists(branchNameField, "Rename Branch… should open the name sheet.")
        XCTAssertEqual(branchNameField.value as? String, "quiet-harbor", "A rename starts from the current name.")
        XCTAssertFalse(branchNameConfirm.isEnabled, "Renaming to the same name has nothing to do.")
        replaceText(with: "login-flow")
        waitUntil("the new name is accepted") { self.branchNameConfirm.isEnabled }
        branchNameConfirm.click()

        assertGone(sheet, "The sheet should close once the branch is renamed.")
        assertExists(sidebarWorktree("login-flow"), "The row should carry the new name.")
        XCTAssertEqual(try repository.branches.sorted(), ["login-flow", "main"])
        XCTAssertEqual(try repository.git(["rev-parse", "--abbrev-ref", "HEAD"], in: generated.path), "login-flow")
        waitUntil("the new name is saved") {
            try sandbox.savedWorkspace().allWorktrees.map(\.branch) == ["main", "login-flow"]
        }
    }

    func testABranchWithAnUpstreamCannotBeRenamed() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try sandbox.makeRemote(for: repository)
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try repository.git("push", "--quiet", "--set-upstream", "origin", "feature")
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        assertExists(mainWindow(titled: "fixture - feature"), "The feature worktree should be selected.")
        // Push is only titled so once the first status poll has found the upstream. Before that the
        // item would be disabled for the wrong reason.
        waitForProjectMenuItem("Push")
        sidebarWorktree("feature").rightClick()
        let rename = shownMenuItem("Rename Branch…")
        XCTAssertEqual(rename?.isEnabled, false, "Renaming a published branch leaves the old one on the remote.")
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Archive

    private func showArchive() {
        chooseMenu("Project", "Show Archive…")
        assertExists(paletteField, "Show Archive… should open the palette.")
    }

    /// The worktrees the saved workspace holds in its projects' archives.
    private func savedArchivedBranches() throws -> [String?] {
        try sandbox.savedWorkspace().islands.flatMap(\.projects).flatMap(\.archivedWorktrees).map(\.worktree.branch)
    }

    /// Edit > Undo is disabled until the archive has finished and registered it, and the menu is
    /// read when it opens.
    private func waitForUndo() {
        let entry = menuItem("Edit", "Undo")
        waitUntil("Edit > Undo is enabled") {
            self.app.menuBars.menuBarItems["Edit"].click()
            let ready = entry.exists && entry.isEnabled
            self.app.typeKey(.escape, modifierFlags: [])
            return ready
        }
    }

    func testArchivingAWorktreeKeepsItsFilesAndRestoringBringsThemBack() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let checkout = FixtureRepository(url: feature.path, home: repository.home)
        try checkout.commit("feature.txt", "committed on the branch\n", message: "add feature file")
        // Tracked and modified, and untracked: the two kinds of file a plain branch does not keep.
        try checkout.write("notes.txt", "first line\nedited line\n")
        try checkout.write("scratch.txt", "never added\n")
        let head = try checkout.sha(of: "HEAD")
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        assertExists(mainWindow(titled: "fixture - feature"), "The feature worktree should be selected.")
        chooseMenu("Project", "Archive Worktree")

        assertGone(sidebarWorktree("feature"), "An archived worktree should leave the sidebar.")
        waitUntil("the folder is deleted and git has forgotten the worktree") {
            try !FileManager.default.fileExists(atPath: feature.path.path) && repository.worktreePaths == [repository.url.path]
        }
        XCTAssertFalse(sheet.exists, "Archiving a worktree nobody works in must not ask anything.")
        XCTAssertTrue(try repository.branches.contains("feature"), "The branch is kept for the restore.")
        XCTAssertFalse(try repository.git("for-each-ref", "refs/archipel").isEmpty, "The uncommitted files should be kept in a ref.")
        waitUntil("the entry is saved") { try savedArchivedBranches() == ["feature"] }

        showArchive()
        assertExists(archiveRow("feature"), "The archive should list the worktree.")
        app.typeKey(.return, modifierFlags: [])

        assertExists(sidebarWorktree("feature"), "Restoring should bring the row back.")
        waitUntil("the folder is back where it was") { FileManager.default.fileExists(atPath: feature.path.path) }
        XCTAssertEqual(try checkout.currentBranch, "feature")
        XCTAssertEqual(try checkout.sha(of: "HEAD"), head, "The branch should be where it was.")
        XCTAssertEqual(try checkout.contents(of: "feature.txt"), "committed on the branch\n")
        XCTAssertEqual(try checkout.contents(of: "notes.txt"), "first line\nedited line\n")
        XCTAssertEqual(try checkout.contents(of: "scratch.txt"), "never added\n")
        // Still uncommitted, and not staged for the user.
        XCTAssertEqual(try checkout.git("diff", "HEAD", "--name-only"), "notes.txt")
        XCTAssertEqual(try checkout.git("ls-files", "--others", "--exclude-standard"), "scratch.txt")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, feature.path.path])
        waitUntil("nothing is left under refs/archipel") { try repository.git("for-each-ref", "refs/archipel").isEmpty }
        waitUntil("the entry is gone from the saved workspace") { try savedArchivedBranches().isEmpty }
    }

    func testArchivingAsksBeforeAnIgnoredFileIsLost() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        try repository.commit(".gitignore", ".env.local\n", message: "ignore local settings")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try FixtureRepository(url: feature.path, home: repository.home).write(".env.local", "KEY=1\n")
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        chooseMenu("Project", "Archive Worktree")
        let named = app.staticTexts.matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@", ".env.local", ".env.local")).element(boundBy: 0)
        assertExists(named, "The question should name the file.")
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "Nothing may be deleted before the answer.")
        dialogButton("Archive Worktree").click()

        assertGone(sidebarWorktree("feature"), "An archived worktree should leave the sidebar.")
        waitUntil("the folder is deleted") { !FileManager.default.fileExists(atPath: feature.path.path) }
    }

    func testUndoBringsBackAnArchivedWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        let checkout = FixtureRepository(url: feature.path, home: repository.home)
        try checkout.write("scratch.txt", "never added\n")
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        assertExists(mainWindow(titled: "fixture - feature"), "The feature worktree should be selected.")
        chooseMenu("Project", "Archive Worktree")
        assertGone(sidebarWorktree("feature"), "An archived worktree should leave the sidebar.")
        waitUntil("the folder is deleted") { !FileManager.default.fileExists(atPath: feature.path.path) }
        waitForUndo()
        undo()

        assertExists(sidebarWorktree("feature"), "Undo should bring the row back.")
        waitUntil("the folder is back with its untracked file") {
            try checkout.contents(of: "scratch.txt") == "never added\n"
        }
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, feature.path.path])
        waitUntil("the entry is gone from the saved workspace") { try savedArchivedBranches().isEmpty }
    }

    func testTheNoticeInTheSidebarUndoesAnArchive() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        assertExists(mainWindow(titled: "fixture - feature"), "The feature worktree should be selected.")
        app.typeKey("a", modifierFlags: [.command, .control])
        assertGone(sidebarWorktree("feature"), "An archived worktree should leave the sidebar.")
        assertExists(archiveNoticeUndo, "The sidebar should offer to undo the archive.")
        archiveNoticeUndo.click()

        assertExists(sidebarWorktree("feature"), "Undo should bring the row back.")
        assertGone(archiveNoticeUndo, "The notice should go once the worktree is back.")
        waitUntil("the folder is back") { FileManager.default.fileExists(atPath: feature.path.path) }
        waitUntil("the entry is gone from the saved workspace") { try savedArchivedBranches().isEmpty }
    }

    func testTheArchiveListComesBackAfterADeletion() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let first = try repository.addWorktree(branch: "first", in: sandbox.worktreesRoot)
        let second = try repository.addWorktree(branch: "second", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [first, second]))

        for name in ["first", "second"] {
            sidebarWorktree(name).click()
            assertExists(mainWindow(titled: "fixture - \(name)"), "The worktree should be selected.")
            chooseMenu("Project", "Archive Worktree")
            assertGone(sidebarWorktree(name), "An archived worktree should leave the sidebar.")
        }
        waitUntil("both entries are saved") { try savedArchivedBranches().count == 2 }
        waitUntil("both folders are deleted") {
            !FileManager.default.fileExists(atPath: first.path.path) && !FileManager.default.fileExists(atPath: second.path.path)
        }

        showArchive()
        // Newest first, so the selected row is the second one.
        assertExists(archiveRow("second"), "The archive should list the worktree.")
        app.typeKey(.delete, modifierFlags: .command)
        let delete = dialogButton("Delete")
        assertExists(delete, "Deleting from the archive should ask first.")
        delete.click()

        assertExists(archiveRow("first"), "The list should come back with what is left.")
        assertGone(archiveRow("second"), "The deleted entry should leave the list.")
    }

    func testArchivingTwoPickedWorktreesAtOnce() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let first = try repository.addWorktree(branch: "first", in: sandbox.worktreesRoot)
        let second = try repository.addWorktree(branch: "second", in: sandbox.worktreesRoot)
        let third = try repository.addWorktree(branch: "third", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [first, second, third]))

        sidebarWorktree("first").click()
        XCUIElement.perform(withKeyModifiers: .command) { sidebarWorktree("third").click() }
        sidebarWorktree("third").rightClick()
        chooseContextMenu("Archive 2 Worktrees")

        assertGone(sidebarWorktree("first"), "The first picked worktree should leave the sidebar.")
        assertGone(sidebarWorktree("third"), "The second picked worktree should leave the sidebar.")
        assertExists(sidebarWorktree("second"), "A worktree that was not picked stays.")
        waitUntil("both folders are gone and git lists the rest") {
            try !FileManager.default.fileExists(atPath: first.path.path) && !FileManager.default.fileExists(atPath: third.path.path)
                && repository.worktreePaths == [repository.url.path, second.path.path]
        }
        waitUntil("both entries are saved") { try savedArchivedBranches().compactMap { $0 }.sorted() == ["first", "third"] }

        // One undo for the batch.
        waitForUndo()
        undo()
        assertExists(sidebarWorktree("first"), "Undo should bring the first worktree back.")
        assertExists(sidebarWorktree("third"), "Undo should bring the second worktree back.")
        waitUntil("both folders are back") {
            FileManager.default.fileExists(atPath: first.path.path) && FileManager.default.fileExists(atPath: third.path.path)
        }
    }

    func testDeletingFromTheArchiveDropsTheEntryAndItsMergedBranch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        // Level with main, so the branch has nothing unmerged and goes with the entry.
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))

        sidebarWorktree("feature").click()
        assertExists(mainWindow(titled: "fixture - feature"), "The feature worktree should be selected.")
        chooseMenu("Project", "Archive Worktree")
        assertGone(sidebarWorktree("feature"), "An archived worktree should leave the sidebar.")
        waitUntil("the entry is saved") { try savedArchivedBranches() == ["feature"] }
        waitUntil("the folder is deleted") { !FileManager.default.fileExists(atPath: feature.path.path) }

        showArchive()
        assertExists(archiveRow("feature"), "The archive should list the worktree.")
        app.typeKey(.delete, modifierFlags: .command)
        let delete = dialogButton("Delete")
        assertExists(delete, "Deleting from the archive should ask first.")
        delete.click()

        assertGone(archiveRow("feature"), "The deleted entry should leave the list.")
        waitUntil("the entry, its ref and its branch are gone") {
            try savedArchivedBranches().isEmpty
                && repository.git("for-each-ref", "refs/archipel").isEmpty
                && repository.branches == ["main"]
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: feature.path.path), "Deleting must not bring the folder back.")
        XCTAssertFalse(sidebarWorktree("feature").exists, "Nothing should come back to the sidebar.")
    }
}
