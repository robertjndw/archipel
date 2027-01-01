import XCTest

/// The parts of the window the tests look for, in one place so a change to the app's accessibility
/// tree is fixed here and not in every test.
///
/// Queries end in `element(boundBy: 0)` and never in `firstMatch`. `firstMatch` is answered by a
/// shortcut inside the app that does not see every label SwiftUI reports (a project's name in the
/// sidebar, for one), so it misses elements that the full snapshot finds.
extension ArchipelUITestCase {
    private func named(_ name: String) -> NSPredicate {
        // SwiftUI reports a Text as its value in some containers and as its label in others.
        NSPredicate(format: "label == %@ OR value == %@ OR title == %@", name, name, name)
    }

    // MARK: Sidebar

    func sidebarProject(_ name: String) -> XCUIElement {
        // Any type: a header that can be dragged is reported as a heading with the name as its
        // label, not as the text inside it.
        mainWindow.descendants(matching: .any).matching(identifier: "sidebar.project").matching(named(name)).element(boundBy: 0)
    }

    func sidebarWorktree(_ name: String) -> XCUIElement {
        mainWindow.staticTexts.matching(identifier: "sidebar.worktree").matching(named(name)).element(boundBy: 0)
    }

    var sidebarWorktrees: XCUIElementQuery {
        mainWindow.staticTexts.matching(identifier: "sidebar.worktree")
    }

    /// The title of the session peek, which names the session or, without one, the worktree. The
    /// popover is a window of its own, so it is looked for in the whole app.
    var peekTitle: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "sidebar.peek.title").element(boundBy: 0)
    }

    func peekTitle(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "sidebar.peek.title").matching(named(name)).element(boundBy: 0)
    }

    // MARK: Panes and tabs

    /// Not only buttons: a tab is one element combined from its parts, and while its session is
    /// starting or working it reports itself as the progress indicator it contains.
    var tabs: XCUIElementQuery {
        mainWindow.descendants(matching: .any).matching(identifier: "pane.tab")
    }

    func tab(_ title: String) -> XCUIElement {
        tabs.matching(named(title)).element(boundBy: 0)
    }

    /// Every pane ends in its own New Session button, which makes those a count of the panes.
    var panes: XCUIElementQuery {
        mainWindow.descendants(matching: .any).matching(identifier: "pane.newSession")
    }

    /// Where the divider between two panes sits, as a fraction of their combined width (0.5 is the
    /// middle). Nil if there is no divider, e.g. before macOS 27.2, which has no split view there.
    ///
    /// The panes' split group reports the whole window as its frame, so the width is measured
    /// between the sidebar and inspector dividers instead, or the window edges if those are hidden.
    var paneDividerPosition: CGFloat? {
        let buttons = panes.allElementsBoundByIndex.map(\.frame)
        guard buttons.count == 2 else { return nil }
        let dividers = mainWindow.splitGroups.allElementsBoundByIndex
            .flatMap { $0.splitters.allElementsBoundByIndex.map(\.frame.midX) }
        let window = mainWindow.frame
        let firstTab = tabs.allElementsBoundByIndex.map(\.frame.minX).min() ?? buttons[0].minX
        let leading = dividers.filter { $0 < firstTab }.max() ?? window.minX
        let trailing = dividers.filter { $0 > buttons[1].maxX }.min() ?? window.maxX
        guard let divider = dividers.first(where: { $0 > buttons[0].maxX && $0 < buttons[1].minX }),
              trailing > leading else { return nil }
        return (divider - leading) / (trailing - leading)
    }

    // MARK: Inspector

    func showChanges() {
        chooseMenu("View", "Show Changes")
        assertExists(commitMessageField, "The Changes tab did not show its commit area.")
    }

    func unstagedChange(_ fileName: String) -> XCUIElement {
        change(fileName, identifier: "changes.unstaged")
    }

    func stagedChange(_ fileName: String) -> XCUIElement {
        change(fileName, identifier: "changes.staged")
    }

    private func change(_ fileName: String, identifier: String) -> XCUIElement {
        // The row reads as "notes.txt, Modified": name, folder and kind combined.
        let startsWithName = NSPredicate(format: "label BEGINSWITH %@ OR value BEGINSWITH %@", fileName, fileName)
        return mainWindow.descendants(matching: .any).matching(identifier: identifier).matching(startsWithName).element(boundBy: 0)
    }

    var commitMessageField: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "changes.commitMessage").element(boundBy: 0)
    }

    var suggestCommitMessageButton: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "changes.suggestMessage").element(boundBy: 0)
    }

    var commitButton: XCUIElement {
        // Any type: while its action runs the button shows a spinner, and is then not reported as a button.
        mainWindow.descendants(matching: .any).matching(identifier: "changes.primaryAction").element(boundBy: 0)
    }

    // MARK: Command palette

    var paletteField: XCUIElement {
        mainWindow.textFields.matching(identifier: "palette.query").element(boundBy: 0)
    }

    var paletteRows: XCUIElementQuery {
        mainWindow.buttons.matching(identifier: "palette.row")
    }

    func paletteRow(startingWith title: String) -> XCUIElement {
        paletteRows.matching(NSPredicate(format: "label BEGINSWITH %@", title)).element(boundBy: 0)
    }

    /// A row of the palette's archive list, by the branch or island name it is titled with.
    func archiveRow(_ title: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "palette.archive.row.\(title)").element(boundBy: 0)
    }

    /// Undo in the line above the island switcher, there for a few seconds after archiving.
    var archiveNoticeUndo: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "sidebar.archiveNotice.undo").element(boundBy: 0)
    }

    // MARK: Chat

    /// The text view prompts are typed into. The ended bar takes its place once the agent is gone.
    var chatComposer: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.composer").element(boundBy: 0)
    }

    /// Send and Stop are one button that changes its identifier with the turn.
    var chatSendButton: XCUIElement {
        mainWindow.buttons.matching(identifier: "chat.send").element(boundBy: 0)
    }

    var chatStopButton: XCUIElement {
        mainWindow.buttons.matching(identifier: "chat.stop").element(boundBy: 0)
    }

    var chatRestartButton: XCUIElement {
        mainWindow.buttons.matching(identifier: "chat.restart").element(boundBy: 0)
    }

    /// What an empty chat shows above the composer.
    func chatWelcome(_ agentName: String) -> XCUIElement {
        chatText("Chat with \(agentName)")
    }

    /// A line of the chat that is not a message. Plain text reports what it says as its value and
    /// labelled elements as their label, so this takes either.
    func chatText(_ text: String) -> XCUIElement {
        mainWindow.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).element(boundBy: 0)
    }

    /// The user's bubble reads as "You: " and the text. Whether that is its label or its value differs
    /// between Macs.
    func chatUserMessage(_ text: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.message.user")
            .matching(NSPredicate(format: "label == %@ OR value == %@", "You: \(text)", "You: \(text)")).element(boundBy: 0)
    }

    /// A reply is a group of the texts its Markdown comes out as, so this matches one of them.
    func chatAgentMessage(containing text: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.message.agent")
            .containing(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)).element(boundBy: 0)
    }

    /// A tool call row reads as its title and its status, as in "Read README.md, completed".
    func chatToolCall(_ title: String) -> XCUIElement {
        mainWindow.buttons.matching(identifier: "chat.toolCall")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "\(title), ")).element(boundBy: 0)
    }

    var chatPermissionCard: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.permission").element(boundBy: 0)
    }

    /// `role` is the end of the button's identifier: `allow`, `allowAlways` or `reject`. Each
    /// answer has its identifier whatever the agent calls it.
    func chatPermissionButton(_ role: String) -> XCUIElement {
        mainWindow.buttons.matching(identifier: "chat.permission.\(role)").element(boundBy: 0)
    }

    /// One of the agent's settings under the composer, by the id the agent gave it.
    func chatControl(_ id: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.control.\(id)").element(boundBy: 0)
    }

    // MARK: Chat sign-in

    /// The first sign-in button of a chat that asks for one, which is the agent's first method.
    var chatSignIn: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.signIn").element(boundBy: 0)
    }

    /// The bar under the terminal a sign-in runs in.
    var signInTerminalBar: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.signInTerminal.bar").element(boundBy: 0)
    }

    /// A button of that bar: `cancel` while the command runs, `close` and `retry` after it failed.
    func signInTerminalButton(_ name: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.signInTerminal.\(name)").element(boundBy: 0)
    }

    // MARK: Chat history

    /// A row of the Recent list under an empty chat's composer, by the agent's id of the conversation.
    func chatRecentRow(_ conversationID: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.recents.row.\(conversationID)").element(boundBy: 0)
    }

    /// The history panel over the composer.
    var chatHistoryPanel: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.history").element(boundBy: 0)
    }

    /// The panel's search field, which also takes the keyboard commands: Up and Down, Return,
    /// Command-Delete and Escape.
    var chatHistorySearch: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.history.search").element(boundBy: 0)
    }

    func chatHistoryRow(_ conversationID: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.history.row.\(conversationID)").element(boundBy: 0)
    }

    /// The Undo of the line that shows for five seconds after a deletion.
    var chatHistoryUndo: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "chat.history.undo").element(boundBy: 0)
    }

    /// A row of the palette's History mode, by the agent's id of the conversation. Its label reads
    /// as the title, the agent's name and, last, "Open" or a relative time.
    func historyRow(_ conversationID: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "palette.history.row.\(conversationID)").element(boundBy: 0)
    }

    /// The Undo of the footer that shows for five seconds after a deletion.
    var historyUndo: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "palette.history.undo").element(boundBy: 0)
    }

    // MARK: Settings

    /// A control of a Settings window by its identifier, as the MCP Servers pane and its sheet
    /// (`settings.mcp.add`, `settings.mcp.server.<name>`, `settings.mcp.sheet.name`, ...) and the
    /// agent's account row (`settings.agents.<id>.signOut`) have them.
    func settingsControl(_ identifier: String, in settingsWindow: XCUIElement) -> XCUIElement {
        settingsWindow.descendants(matching: .any).matching(identifier: identifier).element(boundBy: 0)
    }

    /// Types a prompt into the composer and sends it with Return, then waits for its bubble.
    /// Only letters and spaces: those sit on the same keys in every keyboard layout.
    func sendChatPrompt(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        assertExists(chatComposer, "The chat should have its composer.", file: file, line: line)
        chatComposer.click()
        app.typeText(text)
        app.typeKey(.return, modifierFlags: [])
        assertExists(chatUserMessage(text), "The prompt should show as the user's message.", file: file, line: line)
    }

    // MARK: Orchestrator

    /// The field a new run's goal is typed into. It goes once the goal is sent.
    var orchestratorGoal: XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "orchestrator.goal").element(boundBy: 0)
    }

    /// One of the run's controls by the end of its identifier: `start`, `approve`, `status`,
    /// `more`, `progress`, `title`, `handoff`, `summary`. The bars' buttons are `action.<name>`
    /// (see `orchestratorAction(_:)`). Pausing, autonomy, settings and stopping are items of the
    /// menu behind `more`, found with `app.menuItems["orchestrator.<name>"]`.
    func orchestratorControl(_ name: String) -> XCUIElement {
        mainWindow.descendants(matching: .any).matching(identifier: "orchestrator.\(name)").element(boundBy: 0)
    }

    /// A button of the bar under the detail: `retry`, `accept`, `fix`, `continue`, `resume`,
    /// `changes`. When the pane is narrow the quieter ones fold into a More Actions menu and do
    /// not exist as buttons.
    func orchestratorAction(_ name: String) -> XCUIElement {
        orchestratorControl("action.\(name)")
    }

    /// The wrap-up a finished or stopped run ends on.
    var orchestratorSummary: XCUIElement { orchestratorControl("summary") }

    /// The outline's rows: the planner, tasks, reviews, plan revisions and the summary.
    var orchestratorItems: XCUIElementQuery {
        mainWindow.descendants(matching: .any).matching(identifier: "orchestrator.item")
    }

    /// A row of the outline by its title. It reads its state as its value.
    func orchestratorItem(_ title: String) -> XCUIElement {
        orchestratorItems.matching(named(title)).element(boundBy: 0)
    }

    /// The title field of the task being edited, in the detail, while the plan awaits approval.
    var orchestratorTaskTitle: XCUIElement { orchestratorControl("task.title") }

    /// The switch over a task or review that shows its transcript, its handoff or the task as
    /// planned. It is a group of buttons, like the inspector's Files | Changes switch, not a radio
    /// group: pick a part with `orchestratorDetailMode.buttons["Handoff"]`.
    var orchestratorDetailMode: XCUIElement {
        mainWindow.groups.matching(identifier: "orchestrator.detailMode").element(boundBy: 0)
    }

    // MARK: Sheets

    var sheet: XCUIElement { mainWindow.sheets.element(boundBy: 0) }

    /// The search field of the Add Worktree sheet.
    var branchField: XCUIElement { sheet.textFields["Branch"] }

    /// The first row of the Add Worktree sheet while its field is empty.
    var startWithoutBranchRow: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "addWorktree.startWithoutBranch").element(boundBy: 0)
    }

    /// Every issue row of the Add Worktree sheet.
    var issueRows: XCUIElementQuery {
        sheet.descendants(matching: .any).matching(identifier: "addWorktree.issue")
    }

    /// The row of the issue whose title contains `title`. A row's label is the issue's number and
    /// title, which tests rarely want to spell out.
    func issueRow(_ title: String) -> XCUIElement {
        let contains = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@ OR title CONTAINS %@", title, title, title)
        return issueRows.matching(contains).element(boundBy: 0)
    }

    /// The menu in the Add Worktree sheet's field that narrows the results. Looked up by
    /// identifier, since some macOS versions put its accessibility label in the title instead.
    var worktreeFilterMenu: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "addWorktree.filter").element(boundBy: 0)
    }

    /// The rows that offer to create the branch the field holds.
    var createBranchRows: XCUIElementQuery {
        sheet.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Create Branch"))
    }

    /// The Rename Branch and Publish Branch sheet.
    var branchNameField: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "branchName.field").element(boundBy: 0)
    }

    var branchNameConfirm: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "branchName.confirm").element(boundBy: 0)
    }

    var branchNameCancel: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "branchName.cancel").element(boundBy: 0)
    }

    var branchNameKeepGenerated: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "branchName.keepGenerated").element(boundBy: 0)
    }

    var branchNameUseSuggestion: XCUIElement {
        sheet.descendants(matching: .any).matching(identifier: "branchName.useSuggestion").element(boundBy: 0)
    }

    /// Replaces what a focused text field holds.
    func replaceText(with text: String) {
        app.typeKey("a", modifierFlags: .command)
        app.typeText(text)
    }
}
