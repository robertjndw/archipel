import ArchipelCore
import XCTest

/// Starting a worktree from a GitHub issue. `gh` and the agents are stubs that record how they were
/// called. Pull requests are on for these tests, since issues follow that setting.
final class IssueWorktreeTests: ArchipelUITestCase {
    /// Has quotes, an apostrophe, a command substitution and a line break, to catch bad shell quoting.
    private var crashBody: String { "He said \"stop\" and it's $(touch \(sandbox.root.path)/injected) broken.\nSecond line of the report." }

    private func issues() -> [StubIssue] {
        [
            StubIssue(number: 42, title: "Fix login crash", body: crashBody),
            StubIssue(number: 41, title: "Update the docs", body: "Out of date."),
        ]
    }

    private func openAddWorktreeSheet() {
        chooseMenu("Project", "Add Worktree…")
        assertExists(branchField, "The Add Worktree sheet did not come up.")
    }

    /// Finds the issue by part of its title, selects its row and creates. `listedAbove` is a
    /// worktree that also matches `text`. Its row shows up late, once the worktrees have loaded,
    /// and pushes the issue row down, so a click before then can hit the worktree.
    private func createWorktreeFromIssue(typing text: String, titled title: String, listedAbove worktree: String? = nil) {
        openAddWorktreeSheet()
        app.typeText(text)
        if let worktree {
            assertExists(sheet.buttons[worktree], "Typing \(text) should list the worktree \(worktree).")
        }
        // Issues load separately and often show up before the branches. When loading finishes,
        // the Create Branch row and the branch rows land above them and push the issue row down.
        // XCUITest reads the frame a moment before it clicks, so a click while the list is still
        // moving selects the wrong row.
        assertExists(createBranchRows.firstMatch, "Typing \(text) should offer a branch of that name once the sheet has loaded.")
        let row = issueRow(title)
        assertExists(row, "Typing part of \(title) should list the issue.")
        // Issues slide in with an animation.
        var lastFrame = CGRect.null
        waitUntil("the issue row stops moving") {
            let frame = row.frame
            defer { lastFrame = frame }
            return frame == lastFrame
        }
        row.click()
        waitUntil("the issue row is selected") { row.isSelected }
        let create = sheet.buttons["Create"]
        waitUntil("Create is enabled") { create.isEnabled }
        create.click()
    }

    private func worktreeFolder(_ branch: String) -> URL {
        sandbox.worktreesRoot.appending(path: "fixture/\(branch)", directoryHint: .isDirectory)
    }

    // MARK: Terminal agent

    func testPickingAnIssueCreatesItsBranchAndStartsTheAgentOnIt() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let github = try sandbox.installGitHubStub(issues: issues())
        let stub = try sandbox.installRecordingAgentStub(named: "claude")
        try launch(with: repository.workspace(), defaultAgent: "claude", showsPullRequests: true)

        createWorktreeFromIssue(typing: "login", titled: "Fix login crash")

        assertGone(sheet, "The sheet should close once the worktree exists.")
        let folder = worktreeFolder("42-fix-login-crash")
        assertExists(sidebarWorktree("42-fix-login-crash"), "The new worktree should be in the sidebar.")
        XCTAssertTrue(try repository.branches.contains("42-fix-login-crash"))
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, folder.path])
        XCTAssertEqual(try repository.git(["rev-parse", "--abbrev-ref", "HEAD"], in: folder), "42-fix-login-crash")

        let started = try waitForLaunch(1, recordedIn: stub.launches)
        XCTAssertTrue(started.ran(in: folder), "The agent should run in the new worktree, not in \(started.workingDirectory).")
        // The `--` keeps a preset's options with several values from taking the prompt as one of them.
        let separator = try XCTUnwrap(started.arguments.firstIndex(of: "--"), "The prompt should follow `--`: \(started.arguments)")
        XCTAssertEqual(separator, started.arguments.count - 2, "The prompt should be the last argument: \(started.arguments)")
        let prompt = started.arguments[separator + 1]
        XCTAssertTrue(prompt.contains("Fix login crash"), "The prompt should name the issue: \(prompt)")
        XCTAssertTrue(prompt.contains("https://github.com/acme/fixture/issues/42"), "The prompt should link the issue: \(prompt)")
        XCTAssertTrue(prompt.contains("He said \"stop\" and it's $(touch \(sandbox.root.path)/injected) broken."), "The body should arrive as written: \(prompt)")
        XCTAssertTrue(prompt.contains("Second line of the report."), "A line break in the body should survive: \(prompt)")
        XCTAssertFalse(prompt.contains("Out of date."), "Only the picked issue belongs in the prompt.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.root.appending(path: "injected").path),
                       "Nothing in the issue's text may be run by a shell.")

        // The list leaves bodies out, so the one in the prompt is from reading the issue again.
        XCTAssertFalse(try github.calls(startingWith: "issue view 42").isEmpty, "The issue should be read before it is used.")
        XCTAssertEqual(try github.refused(), [], "gh was asked for something the app should not need.")
    }

    func testPickingTheSameIssueAgainMakesASecondWorktree() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installGitHubStub(issues: issues())
        let stub = try sandbox.installRecordingAgentStub(named: "claude")
        try launch(with: repository.workspace(), defaultAgent: "claude", showsPullRequests: true)

        createWorktreeFromIssue(typing: "login", titled: "Fix login crash")
        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("42-fix-login-crash"), "The first worktree should be in the sidebar.")
        _ = try waitForLaunch(1, recordedIn: stub.launches)

        createWorktreeFromIssue(typing: "login", titled: "Fix login crash", listedAbove: "42-fix-login-crash")
        assertGone(sheet, "The sheet should close once the second worktree exists.")
        assertExists(sidebarWorktree("42-fix-login-crash-2"), "The second worktree should carry a number.")

        let second = worktreeFolder("42-fix-login-crash-2")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, worktreeFolder("42-fix-login-crash").path, second.path])
        XCTAssertEqual(try repository.branches.sorted(), ["42-fix-login-crash", "42-fix-login-crash-2", "main"])
        let started = try waitForLaunch(2, recordedIn: stub.launches)
        XCTAssertTrue(started.ran(in: second), "The second agent should run in the second worktree, not in \(started.workingDirectory).")
    }

    // MARK: Typed references

    func testATypedNumberFindsAnIssueThatIsNotListed() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installGitHubStub(issues: issues(), unlisted: [StubIssue(number: 7, title: "Bring back dark mode", body: "It went away.")])
        let stub = try sandbox.installRecordingAgentStub(named: "claude")
        try launch(with: repository.workspace(), defaultAgent: "claude", showsPullRequests: true)

        openAddWorktreeSheet()
        app.typeText("#7")
        assertExists(issueRow("Bring back dark mode"), "An issue that is not listed should be found by its number.")
        XCTAssertEqual(createBranchRows.count, 0, "#7 names an issue, so it must not offer a branch of that name.")
        // Nothing else was typed or clicked, so Return has to mean the issue.
        app.typeKey(.return, modifierFlags: [])

        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("7-bring-back-dark-mode"), "The new worktree should be in the sidebar.")
        let started = try waitForLaunch(1, recordedIn: stub.launches)
        XCTAssertTrue(started.arguments.last?.contains("It went away.") == true, "The agent should get the issue's text: \(started.arguments)")
    }

    func testATypedNumberWithoutAnIssueNeverOffersABranch() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let github = try sandbox.installGitHubStub(issues: issues())
        try launch(with: repository.workspace(), showsPullRequests: true)

        openAddWorktreeSheet()
        app.typeText("#7")

        // The list holds 42 and 41, so 7 has to be asked for by number.
        waitUntil("gh was asked for issue 7") { try !github.calls(startingWith: "issue view 7 ").isEmpty }
        assertExists(sheet.staticTexts["Issue #7 doesn't exist in this repository."], "A lookup that finds nothing should say so.")
        XCTAssertEqual(createBranchRows.count, 0, "#7 names an issue, so it must not offer a branch of that name.")
        XCTAssertEqual(try repository.branches, ["main"])
    }

    // MARK: Without issues

    func testABranchCanStillBeCreatedWhenGitHubIsSignedOut() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let github = try sandbox.installGitHubStub(
            issues: issues(),
            failure: (status: 4, message: "To get started with GitHub CLI, please run:  gh auth login")
        )
        try launch(with: repository.workspace(), showsPullRequests: true)

        openAddWorktreeSheet()
        // Everything stays quiet about issues, so a name is all it takes.
        app.typeText("feature-login")
        assertExists(sheet.buttons["Create Branch “feature-login”"], "Typing an unknown name should offer to create that branch.")
        waitUntil("gh was asked for the issues") { try !github.calls(startingWith: "issue list").isEmpty }
        let create = sheet.buttons["Create"]
        waitUntil("the name has been checked") { create.isEnabled }

        // Only the Issues filter explains why there are none.
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        worktreeFilterMenu.click()
        chooseContextMenu("Issues")
        let signIn = sheet.staticTexts["Sign in to GitHub to see issues by running “gh auth login” in Terminal."]
        assertExists(signIn, "The Issues filter should say how to sign in.")

        // Back to everything, where creating by name has to work all the same.
        worktreeFilterMenu.click()
        chooseContextMenu("Everything")
        app.typeText("feature-login")
        assertExists(sheet.buttons["Create Branch “feature-login”"], "Typing an unknown name should offer to create that branch.")
        waitUntil("the name has been checked") { create.isEnabled }
        create.click()

        assertGone(sheet, "The sheet should close once the worktree exists.")
        assertExists(sidebarWorktree("feature-login"), "The new worktree should be in the sidebar.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, worktreeFolder("feature-login").path])
        XCTAssertEqual(try github.refused(), [], "gh was asked for something the app should not need.")
    }

    // MARK: Chat agent

    func testAChatAgentReceivesTheIssueOnce() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installGitHubStub(issues: issues())
        let stub = try sandbox.installChatAgentStub()
        try launch(
            with: repository.workspace(),
            defaultAgent: "opencode",
            showsPullRequests: true,
            arguments: preferringChat(for: "opencode")
        )

        // Not the crash: the stub acts on words in a prompt, and that one makes it quit.
        createWorktreeFromIssue(typing: "docs", titled: "Update the docs")
        assertGone(sheet, "The sheet should close once the worktree exists.")

        let started = try waitForChatLaunch(1, of: stub)
        XCTAssertTrue(started.ran(in: worktreeFolder("41-update-the-docs")), "The chat agent should run in the new worktree, not in \(started.workingDirectory).")
        waitUntil("the agent was sent the issue") { try !stub.prompts().isEmpty }
        // A prompt sent twice would have been before the turn it started is over.
        waitUntil("the window shows the turn has ended") {
            !self.agentsStatus.contains("working") && !self.agentsStatus.contains("waiting")
        }
        let prompts = try stub.prompts()
        XCTAssertEqual(prompts.count, 1, "The issue should be sent once: \(prompts)")
        XCTAssertTrue(prompts.first?.contains("Update the docs") == true, "The prompt should name the issue: \(prompts)")
        XCTAssertTrue(prompts.first?.contains("Out of date.") == true, "The prompt should carry the issue's text: \(prompts)")
    }
}
