import ArchipelCore
import XCTest

/// The Orchestrator tab: a goal, a plan from a planner agent, the plan worked through by workers in
/// sessions of their own, reviews, and a summary. Everything runs over the Agent Client Protocol
/// against the stand-in `opencode` (`installChatAgentStub()`), which answers each role with the
/// block that role has to end its reply with. What the goal says decides what the stub does: a
/// keyword in it (`slow-task`, `ask-task`, `check-fail`, `permission-task`, `finding`) ends up in
/// the first task's title, and the worker and the reviewer read it from there.
///
/// The run works in the main checkout, and the default autonomy pauses at the end of each
/// milestone for a sign-off, which `finishRun()` gives.
final class OrchestratorTests: ArchipelUITestCase {
    private static let goal = "add a greeting and a farewell"
    /// The orchestrator is experimental and off until it is turned on in Settings.
    private static let enabled = ["-settings.orchestrator.enabled", "YES"]

    /// Starts the app with a project and waits until the app knows OpenCode is installed, which is
    /// what a run needs and what only shows once its first look for agents is over.
    private func launchWithOrchestrator(
        _ repository: FixtureRepository,
        sessions: [Session] = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try launch(with: repository.workspace(sessions: sessions), defaultAgent: "opencode", arguments: Self.enabled)
        waitForFileMenuItem("New Orchestrator Run", file: file, line: line)
    }

    /// The File menu is read when it opens, so it is opened until the item shows up enabled.
    private func waitForFileMenuItem(_ item: String, file: StaticString = #filePath, line: UInt = #line) {
        let entry = menuItem("File", item)
        waitUntil("File > \(item) is enabled", file: file, line: line) {
            self.app.menuBars.menuBarItems["File"].click()
            let ready = entry.exists && entry.isEnabled
            self.app.typeKey(.escape, modifierFlags: [])
            return ready
        }
    }

    /// Opens a run from the File menu, types its goal and sends it.
    private func startRun(_ goal: String = OrchestratorTests.goal, file: StaticString = #filePath, line: UInt = #line) {
        chooseMenu("File", "New Orchestrator Run", file: file, line: line)
        assertExists(orchestratorGoal, "A new run should ask for its goal.", file: file, line: line)
        orchestratorGoal.click()
        // Letters, spaces and hyphens only: the keywords of the stub are hyphenated.
        app.typeText(goal)
        let start = orchestratorControl("start")
        waitUntil("Start Planning is enabled", file: file, line: line) { start.isEnabled }
        start.click()
        assertGone(orchestratorGoal, "Sending the goal should leave the goal field behind.", file: file, line: line)
    }

    /// Waits until the planner's plan is in the outline for the user to look over.
    private func waitForPlan(firstTask: String = "Add greeting", file: StaticString = #filePath, line: UInt = #line) {
        assertExists(orchestratorItem(firstTask), "The plan's first task should be in the outline.", file: file, line: line)
        // Start Run is in the header from the start; a plan to approve is what switches it on.
        let approve = orchestratorControl("approve")
        waitUntil("a proposed plan switches Start Run on", file: file, line: line) { approve.exists && approve.isEnabled }
    }

    private func approvePlan(file: StaticString = #filePath, line: UInt = #line) {
        let approve = orchestratorControl("approve")
        assertExists(approve, "A proposed plan should offer Start Run.", file: file, line: line)
        waitUntil("Start Run is enabled", file: file, line: line) { approve.isEnabled }
        approve.click()
        assertGone(approve, "Starting the run should take Start Run away.", file: file, line: line)
    }

    /// Gives every sign-off the run asks for until its summary shows. A run takes a few agent
    /// sessions one after the other, so this waits longer than a state the app reaches by itself.
    private func finishRun(file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("the run reaches its summary", timeout: 90, file: file, line: line) {
            let proceed = self.orchestratorAction("continue")
            if proceed.exists && proceed.isHittable { proceed.click() }
            return self.orchestratorSummary.exists
        }
    }

    /// Presses one of the bar's buttons. In a narrow pane only the last of them is a button, and
    /// the rest are in the menu behind More Actions. Items of that pop-up menu are hovered and
    /// confirmed with Return: a click on them is synthesized but never reaches the action.
    private func chooseRunAction(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = orchestratorAction(name)
        if button.exists {
            button.click()
            return
        }
        let more = mainWindow.buttons["More Actions"]
        assertExists(more, "The bar should offer \(name), as a button or in its More Actions menu.", file: file, line: line)
        more.click()
        let item = app.menuItems["orchestrator.action.\(name)"]
        assertExists(item, "More Actions should offer \(name).", file: file, line: line)
        item.hover()
        waitUntil("\(name) is highlighted", file: file, line: line) { item.isSelected }
        app.typeKey(.return, modifierFlags: [])
    }

    /// Opens the header's Run Options menu, where pausing, autonomy, settings and stopping are.
    /// Its items go by `orchestrator.pause`, `resume`, `settings`, `stop` and
    /// `autonomy.<choice>`; like the bar's menu, pick one by hovering it and pressing Return.
    private func openRunOptions(file: StaticString = #filePath, line: UInt = #line) {
        let more = orchestratorControl("more")
        assertExists(more, "A run that has not ended should have its Run Options button.", file: file, line: line)
        more.click()
    }

    /// The header's status glyph says it in color only; its accessibility value says it in words.
    private func assertRunNeedsUser(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let status = orchestratorControl("status")
        assertExists(status, message, file: file, line: line)
        waitUntil("the run's status reads Needs you", file: file, line: line) { status.value as? String == "Needs you" }
    }

    /// Whether a run's file in the support folder holds `text`. The run is saved by itself as it
    /// changes, not with the workspace.
    private func savedRunMentions(_ text: String) -> Bool {
        let runs = sandbox.support.appending(path: "orchestrator", directoryHint: .isDirectory)
        guard let folders = try? FileManager.default.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil) else { return false }
        return folders.contains { folder in
            ((try? String(contentsOf: folder.appending(path: "run.json"), encoding: .utf8)) ?? "").contains(text)
        }
    }

    // MARK: Creating a run

    func testANewRunOpensFromTheFileMenuShortcut() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)

        app.typeKey("t", modifierFlags: [.command, .control])
        assertExists(tab("New Run"), "The shortcut should open a run in a tab.")
        assertExists(orchestratorGoal, "A new run should ask for its goal.")
        XCTAssertEqual(tabs.count, 1)
        // The run's own layout is there before the goal: the outline with the planner, and Start
        // Run switched off until there is a plan.
        assertExists(orchestratorItem("Planner"), "A new run should show the planner in its outline.")
        assertExists(orchestratorControl("planPlaceholder"), "The outline should say where the plan will be.")
        let approve = orchestratorControl("approve")
        assertExists(approve, "A new run should show Start Run.")
        XCTAssertFalse(approve.isEnabled, "Start Run should be off until the planner has a plan.")
    }

    func testANewRunOpensFromThePaneMenu() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installChatAgentStub()
        // A session, so that the pane has its tab bar and the button for a new session.
        try launchWithOrchestrator(repository, sessions: [.shell()])
        assertExists(tab("Shell"), "The seeded session should have a tab.")

        let plus = panes.element(boundBy: 0)
        assertExists(plus, "The pane should have a plus button.")
        plus.rightClick()
        let item = app.menuItems["pane.newSession.orchestrator"]
        assertExists(item, "The plus menu should offer a new run.")
        XCTAssertTrue(item.isEnabled, "A run is possible: OpenCode is installed and chats.")
        // Hovered and confirmed with Return: a click on an item of this pop-up menu never reaches its action.
        item.hover()
        waitUntil("New Orchestrator Run is highlighted") { item.isSelected }
        app.typeKey(.return, modifierFlags: [])

        assertExists(tab("New Run"), "The menu should open a run in a tab.")
        assertExists(orchestratorGoal, "A new run should ask for its goal.")
    }

    func testANewRunOpensFromTheCommandPalette() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        _ = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)

        app.typeKey("k", modifierFlags: .command)
        assertExists(paletteField, "⌘K should open the palette.")
        app.typeText("new orchestrator")
        let command = paletteRow(startingWith: "New Orchestrator Run")
        assertExists(command, "Typing should narrow the list to the command.")
        waitUntil("the best match is selected") { command.isSelected }
        app.typeKey(.return, modifierFlags: [])

        assertGone(paletteField, "Running a command closes the palette.")
        assertExists(tab("New Run"), "The command should open a run in a tab.")
        assertExists(orchestratorGoal, "A new run should ask for its goal.")
    }

    // MARK: Planning

    func testAGoalLeadsToAPlanThatWaitsForTheUser() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)

        startRun()
        waitForPlan()
        assertExists(orchestratorItem("Add farewell"), "The outline should list both tasks of the plan.")
        // Nothing has run yet, so the plan is the user's to approve.
        assertRunNeedsUser("A plan waiting for approval should say the run needs the user.")
        openRunOptions()
        assertExists(app.menuItems["orchestrator.stop"], "Run Options should offer to stop the run.")
        XCTAssertFalse(app.menuItems["orchestrator.pause"].exists, "A run that has not started has nothing to pause.")
        app.typeKey(.escape, modifierFlags: [])
        assertGone(app.menuItems["orchestrator.stop"], "Escape should close Run Options.")

        let prompts = try stub.prompts()
        XCTAssertEqual(prompts.count, 1, "Only the planner should have been asked so far: \(prompts)")
        XCTAssertEqual(try stub.prompts(for: .planner).count, 1, "The one prompt should be the planner's.")
        XCTAssertTrue(prompts[0].contains(Self.goal), "The planner should be given the goal.")
        XCTAssertTrue(try stub.prompts(for: .worker).isEmpty, "No task runs before the plan is approved.")
    }

    func testThePlanCanBeEditedBeforeTheRunStarts() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun()
        waitForPlan()

        // Renamed in the editor the task shows when it is selected. It commits on Return.
        orchestratorItem("Add greeting").click()
        let title = orchestratorTaskTitle
        assertExists(title, "Selecting a task of a proposed plan should open its editor.")
        title.click()
        replaceText(with: "Add hello")
        app.typeKey(.return, modifierFlags: [])
        assertExists(orchestratorItem("Add hello"), "The outline should show the new name.")
        assertGone(orchestratorItem("Add greeting"), "The old name should be gone.")

        orchestratorItem("Add farewell").rightClick()
        chooseContextMenu("Delete Task")
        assertGone(orchestratorItem("Add farewell"), "A deleted task should leave the outline.")

        approvePlan()
        finishRun()

        let workers = try stub.prompts(for: .worker)
        XCTAssertEqual(workers.count, 1, "Only the task that is left should have run.")
        XCTAssertTrue(workers.first?.contains("Add hello") == true, "The worker should be given the edited title.")
        XCTAssertFalse(workers.contains { $0.contains("Add farewell") }, "The deleted task must never run.")
        XCTAssertFalse(workers.contains { $0.contains("Add greeting") }, "The old title should not reach the worker.")
    }

    // MARK: Working through a plan

    func testARunGoesToTheEndAndLeavesTheRepositoryAlone() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let remote = try sandbox.makeRemote(for: repository)
        let stub = try sandbox.installChatAgentStub()
        let head = try repository.sha(of: "HEAD")
        let remoteRefs = try remote.git("for-each-ref")
        try launchWithOrchestrator(repository)
        startRun()
        waitForPlan()
        approvePlan()
        finishRun()

        XCTAssertEqual(orchestratorControl("progress").value as? String, "2 of 2 tasks done", "Both tasks should have finished.")
        assertExists(orchestratorItem("Review"), "The milestone should have been reviewed.")
        XCTAssertEqual(try stub.prompts(for: .planner).count, 1, "A plan that held up needs no revision.")
        XCTAssertEqual(try stub.prompts(for: .worker).count, 2, "Each task should have run in a session of its own.")
        XCTAssertGreaterThanOrEqual(try stub.prompts(for: .reviewer).count, 1, "The milestone's reviewer should have been asked.")

        orchestratorItem("Add greeting").click()
        let mode = orchestratorDetailMode
        assertExists(mode, "A finished task should offer to show its transcript, handoff or plan.")
        mode.buttons["Handoff"].click()
        assertExists(orchestratorControl("handoff"), "The task's handoff should show.")
        assertExists(staticText(containing: "Done: Add greeting"), "The handoff should carry the worker's summary.")

        // The checkpoints are snapshots, which leave history, the index and the remote alone.
        XCTAssertEqual(try repository.sha(of: "HEAD"), head, "A run in snapshot mode must not commit.")
        XCTAssertEqual(try repository.git("diff", "--cached", "--name-only"), "", "A run must not stage anything.")
        XCTAssertEqual(try remote.git("for-each-ref"), remoteRefs, "A run must never push.")
    }

    func testAWorkersQuestionHoldsTheRunUntilItIsAnswered() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun("add a greeting ask-task")
        waitForPlan(firstTask: "Add greeting ask-task")
        approvePlan()

        assertExists(staticText(containing: "has a question for you"), "A blocked task should hold the run and say so.")
        assertRunNeedsUser("A run held on a question needs the user.")
        XCTAssertEqual(try stub.prompts(for: .worker).count, 1, "The second task must wait for the first.")

        // The question is the task's, so the answer goes in the task's own chat.
        orchestratorItem("Add greeting ask-task").click()
        let transcript = orchestratorDetailMode.buttons["Transcript"]
        assertExists(transcript, "The task should offer its transcript.")
        transcript.click()
        sendChatPrompt("use the plain wording")
        assertGone(staticText(containing: "has a question for you"), "An answered question should release the run.")

        finishRun()
        XCTAssertTrue(try stub.prompts().contains("use the plain wording"), "The answer should reach the task's agent as typed.")
        XCTAssertEqual(try stub.prompts(for: .worker).count, 2, "The second task should run once the first is answered.")
    }

    func testAFailedCheckAsksThePlannerToReviseAndThenLetsTheUserDecide() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun("add a greeting check-fail")
        waitForPlan(firstTask: "Add greeting check-fail")
        approvePlan()

        // By default a failed check goes to the planner first. The stub keeps the plan as it is,
        // so the task fails the same way again, until the run has revised without progress as
        // often as it allows and holds the task for the user.
        waitUntil("the planner was asked to revise the plan", timeout: 60) { try stub.prompts(for: .planner).count >= 2 }
        let revision = try XCTUnwrap(try stub.prompts(for: .planner).dropFirst().first)
        XCTAssertTrue(revision.contains("called again to revise"), "The second planner prompt should be a revision.")
        // The last button of the bar, which is there however narrow the pane is.
        assertExists(orchestratorAction("retry"), "A task that keeps failing its checks should be held for the user.")
        assertExists(staticText(containing: "did not pass its checks"), "The bar should say what failed.")

        chooseRunAction("accept")
        finishRun()
        XCTAssertEqual(orchestratorControl("progress").value as? String, "2 of 2 tasks done", "An accepted task counts as done.")
    }

    func testAReviewFindingAddsAFixTaskAndTheRunStillFinishes() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun("add a greeting finding")
        waitForPlan(firstTask: "Add greeting finding")
        approvePlan()

        let fix = orchestratorItem("Fix: Greeting is not wired up")
        waitUntil("the finding became a fix task in the outline", timeout: 60) { fix.exists }
        finishRun()

        XCTAssertEqual(try stub.prompts(for: .worker).count, 3, "Both tasks and the fix should have run.")
        XCTAssertGreaterThanOrEqual(try stub.prompts(for: .reviewer).count, 2, "The fix should have been reviewed again.")
        XCTAssertEqual(orchestratorControl("progress").value as? String, "3 of 3 tasks done", "The fix counts among the tasks.")
    }

    func testAnEditInsideTheWorktreeIsAllowedWithoutAskingTheUser() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun("add a greeting permission-task")
        waitForPlan(firstTask: "Add greeting permission-task")
        approvePlan()
        finishRun()

        // The worker may edit what is inside its worktree, so the run answers for the user.
        XCTAssertEqual(try stub.permissionAnswers(), ["once"], "The edit should have been allowed once, by the run.")
    }

    // MARK: Stopping and coming back

    func testClosingTheTabOfARunAtWorkAsksFirst() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun("add a greeting slow-task")
        waitForPlan(firstTask: "Add greeting slow-task")
        approvePlan()
        // The stub holds the task's turn open, so the run is at work until it is stopped.
        waitUntil("the task's worker was asked") { try stub.prompts(for: .worker).count == 1 }

        chooseMenu("File", "Close Tab")
        assertExists(staticText(containing: "Stop the run"), "Closing a run at work should ask first.")
        sheet.buttons["Cancel"].click()
        assertGone(sheet, "Cancel should dismiss the question.")
        XCTAssertEqual(tabs.count, 1, "Cancel should leave the tab open.")
        XCTAssertTrue(try stub.received("session/cancel").isEmpty, "Cancel should leave the task at work.")

        chooseMenu("File", "Close Tab")
        let stop = sheet.buttons["Stop Run"]
        assertExists(stop, "The question should come back.")
        stop.click()
        waitUntil("the tab is gone") { self.tabs.count == 0 }
    }

    func testARelaunchWhileThePlanAwaitsApprovalKeepsItWaiting() throws {
        let repository = try sandbox.makeRepository(named: "fixture")
        let stub = try sandbox.installChatAgentStub()
        try launchWithOrchestrator(repository)
        startRun()
        waitForPlan()
        waitUntil("the run and its tab are saved") {
            try !sandbox.savedWorkspace().allOrchestratorRunIDs.isEmpty && self.savedRunMentions("Add farewell")
        }

        quit()
        try launch(keepingState: true, defaultAgent: "opencode", arguments: Self.enabled)
        assertExists(tabs.element(boundBy: 0), "The run's tab should be back.")
        XCTAssertEqual(tabs.count, 1)
        assertExists(orchestratorItem("Add greeting"), "The plan should be back in the outline.")
        assertExists(orchestratorItem("Add farewell"), "The plan should be back in the outline.")
        let approve = orchestratorControl("approve")
        waitUntil("the plan still waits for approval") { approve.exists && approve.isEnabled }
        assertRunNeedsUser("The run should still say it needs the user.")
        XCTAssertFalse(orchestratorGoal.exists, "A run that has a goal does not ask for one again.")

        // Nothing starts by itself: no new prompt, and above all no task.
        XCTAssertEqual(try stub.prompts().count, 1, "Only the planner's first prompt should have been sent.")
        XCTAssertTrue(try stub.prompts(for: .worker).isEmpty, "A relaunch must not start the plan.")
    }
}
