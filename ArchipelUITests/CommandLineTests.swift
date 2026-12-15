import ArchipelCore
import XCTest

final class CommandLineTests: ArchipelUITestCase {
    /// A project with a file of several lines, for the tests that open one at a line.
    private func makeRepository() throws -> FixtureRepository {
        let repository = try sandbox.makeRepository(named: "fixture")
        try repository.write("lines.txt", "one\ntwo\nthree\nfour\nfive\n")
        try repository.git("add", "lines.txt")
        try repository.git("commit", "-m", "add lines")
        return repository
    }

    private func exists(_ name: String, in folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: name).path)
    }

    private func samePath(_ path: String?, _ folder: URL) -> Bool {
        let slash = CharacterSet(charactersIn: "/")
        return path?.trimmingCharacters(in: slash) == folder.path.trimmingCharacters(in: slash)
    }

    func testCreatingAWorktreeLeavesTheSelectionWhereItIs() throws {
        let repository = try makeRepository()
        try launch(with: repository.workspace())

        let result = try archipel(["worktree", "create", "feature-cli", "--json"], in: repository.url)

        XCTAssertEqual(result.exitCode, 0, "stderr: \(result.stderr)")
        let expected = sandbox.worktreesRoot.appending(path: "fixture/feature-cli")
        let created = try result.json()
        XCTAssertEqual(created.string("worktree", "path"), expected.path)
        XCTAssertEqual(created.string("worktree", "branch"), "feature-cli")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path, expected.path])
        XCTAssertTrue(try repository.branches.contains("feature-cli"))
        assertExists(sidebarWorktree("feature-cli"), "The new worktree should be in the sidebar.")
        XCTAssertTrue(mainWindow(titled: "fixture - main").exists, "The window should still show the worktree it showed before.")
    }

    func testFocusSwitchesToTheNewWorktree() throws {
        let repository = try makeRepository()
        try launch(with: repository.workspace())

        let result = try archipel(["worktree", "create", "feature-focus", "--focus"], in: repository.url)

        XCTAssertEqual(result.exitCode, 0, "stderr: \(result.stderr)")
        assertExists(mainWindow(titled: "fixture - feature-focus"), "--focus should show the new worktree.")
    }

    func testTheSetupScriptRunsWithoutMovingTheSelection() throws {
        let repository = try makeRepository()
        var workspace = repository.workspace()
        let project = workspace.islands[0].projects[0]
        workspace.updateProject(id: project.id) { $0.scripts = ProjectScripts(setup: "touch setup-ran") }
        try launch(with: workspace)

        let result = try archipel(["worktree", "create", "feature-setup"], in: repository.url)

        XCTAssertEqual(result.exitCode, 0, "stderr: \(result.stderr)")
        let folder = sandbox.worktreesRoot.appending(path: "fixture/feature-setup")
        waitUntil("the script has run in the new worktree") { self.exists("setup-ran", in: folder) }
        XCTAssertFalse(exists("setup-ran", in: repository.url), "The main checkout is not a new worktree.")
        assertExists(sidebarWorktree("feature-setup"), "The new worktree should be in the sidebar.")
        XCTAssertTrue(mainWindow(titled: "fixture - main").exists, "Running the script must not select the worktree.")
    }

    func testRemovingADirtyWorktreeNeedsForce() throws {
        let repository = try makeRepository()
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))
        try "unsaved work\n".write(to: feature.path.appending(path: "scratch.txt"), atomically: true, encoding: .utf8)
        assertExists(sidebarWorktree("feature"), "The seeded worktree should be in the sidebar.")

        let refused = try archipel(["worktree", "remove", "feature"], in: repository.url)

        XCTAssertEqual(refused.exitCode, 1)
        XCTAssertTrue(refused.stderr.contains("--force"), "The refusal should say how to override it: \(refused.stderr)")
        XCTAssertTrue(exists("scratch.txt", in: feature.path), "Nothing may be deleted when the command refuses.")
        XCTAssertEqual(try repository.worktreePaths.count, 2)

        let forced = try archipel(["worktree", "remove", "feature", "--force"], in: repository.url)

        XCTAssertEqual(forced.exitCode, 0, "stderr: \(forced.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: feature.path.path), "The folder should be gone.")
        XCTAssertEqual(try repository.worktreePaths, [repository.url.path])
        assertGone(sidebarWorktree("feature"), "The worktree should leave the sidebar.")
        XCTAssertTrue(try repository.branches.contains("feature"), "The branch is kept unless asked otherwise.")
    }

    func testTheMainCheckoutAndTheCurrentWorktreeCannotBeRemoved() throws {
        let repository = try makeRepository()
        let feature = try repository.addWorktree(branch: "feature", in: sandbox.worktreesRoot)
        try launch(with: repository.workspace(linkedWorktrees: [feature]))
        assertExists(sidebarWorktree("feature"), "The seeded worktree should be in the sidebar.")

        let main = try archipel(["worktree", "remove", repository.url.path, "--force"], in: feature.path)
        XCTAssertEqual(main.exitCode, 1)
        XCTAssertTrue(main.stderr.contains("main checkout"), main.stderr)
        XCTAssertTrue(exists("README.md", in: repository.url), "The repository must be untouched.")

        let current = try archipel(["worktree", "remove", "feature", "--force"], in: feature.path)
        XCTAssertEqual(current.exitCode, 1)
        XCTAssertTrue(current.stderr.contains("runs inside"), current.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: feature.path.path), "The folder the command runs in must stay.")
        XCTAssertEqual(try repository.worktreePaths.count, 2)
    }

    func testCreatingAWorktreeWithAnAgentPassesThePromptAtLaunch() throws {
        let repository = try makeRepository()
        let stub = try sandbox.installPromptAgentStub(named: "claude")
        try launch(with: repository.workspace())
        let prompt = """
            Fix the "login" bug.
            Don't touch 'config'; $HOME and `ls` stay as written.
            """

        let result = try archipel(
            ["worktree", "create", "feature-agent", "--agent", "claude", "--prompt", "-", "--json"],
            in: repository.url,
            input: prompt + "\n"
        )

        XCTAssertEqual(result.exitCode, 0, "stderr: \(result.stderr)")
        let folder = sandbox.worktreesRoot.appending(path: "fixture/feature-agent")
        waitUntil("the agent was started with the prompt") { stub.lastArgument == prompt }
        XCTAssertTrue(samePath(stub.workingDirectory, folder), "The agent should run in the new worktree: \(stub.workingDirectory ?? "")")
        assertExists(sidebarWorktree("feature-agent"), "The new worktree should be in the sidebar.")
        XCTAssertTrue(mainWindow(titled: "fixture - main").exists, "Starting the agent must not select its worktree.")

        let listed = try archipel(["session", "list", "--all", "--json"], in: repository.url)
        XCTAssertEqual(listed.exitCode, 0, "stderr: \(listed.stderr)")
        let sessions = try listed.json().objects("sessions")
        XCTAssertTrue(
            sessions.contains { $0.string("agent") == "claude" && samePath($0.string("worktreePath"), folder) },
            "The session should be listed: \(listed.stdout)"
        )
    }

    func testOpeningAFileAtALineShowsItsTab() throws {
        let repository = try makeRepository()
        try launch(with: repository.workspace())
        XCTAssertEqual(tabs.count, 0)

        let result = try archipel(["open", "lines.txt:3"], in: repository.url)

        XCTAssertEqual(result.exitCode, 0, "stderr: \(result.stderr)")
        assertExists(tab("lines.txt"), "The file should get a tab.")
        waitUntil("the tab is selected") { self.tab("lines.txt").isSelected }
    }

    func testTheCommandIsRefusedWhenItIsTurnedOff() throws {
        let repository = try makeRepository()
        try launch(with: repository.workspace(), arguments: ["-settings.commandLineToolEnabled", "NO"])

        let result = try archipel(["status"], in: repository.url)

        XCTAssertEqual(result.exitCode, 3)
        XCTAssertTrue(result.stderr.contains("turned off"), result.stderr)
    }
}
