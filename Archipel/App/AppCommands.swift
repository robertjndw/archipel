import AgentKit
import ArchipelCore
import ChatUI
import InspectorUI
import SwiftUI
import TerminalKit

/// The menu bar. Every menu's items are a view of their own that reads the model in its own body:
/// read in the App's scene body instead, any change to the model would rebuild every menu.
struct AppCommands: Commands {
    let model: AppModel
    let palette: CommandPaletteModel
    let switcher: TabSwitcherModel
    let updater: Updater
    @Binding var isAddingProject: Bool
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        // Handed over here because the menu bar is the one thing that is built at launch and stays
        // for as long as the app runs. A view of the main window could not do it: the app keeps
        // running after that window is closed, and may be launched without it.
        let _ = model.openMainWindow = { [openWindow] in openWindow(id: AppModel.mainWindowID) }
        let _ = model.isOverlayPresented = { [palette, switcher] in palette.isPresented || switcher.isActive }
        let actions = AppActions(
            model: model,
            palette: palette,
            switcher: switcher,
            updater: updater,
            isAddingProject: $isAddingProject,
            openSettings: { [openSettings] in openSettings() }
        )
        let _ = model.presentHistory = { [actions] in actions.present(.history) }
        let _ = model.presentArchive = { [actions] in actions.present(.archive) }
        let _ = model.presentBranches = { [actions] id in actions.present(.branches, worktree: id) }
        SidebarCommands()
        CommandGroup(after: .appInfo) { UpdateMenuItem(updater: updater) }
        CommandGroup(replacing: .newItem) { FileMenuItems(model: model, actions: actions) }
        CommandGroup(replacing: .saveItem) { SaveMenuItems(model: model, actions: actions) }
        CommandGroup(after: .pasteboard) { FindMenu(model: model, actions: actions) }
        CommandGroup(after: .sidebar) {
            SidebarFilterMenuItem(model: model)
            InspectorMenuItems(actions: actions)
            Divider()
            SplitMenuItem(model: model, actions: actions)
            Divider()
            ZoomMenuItems(model: model, actions: actions)
        }
        CommandMenu("Go") { GoMenuItems(model: model, actions: actions) }
        CommandMenu("Project") { ProjectMenuItems(model: model, actions: actions) }
        CommandMenu("Session") { SessionMenuItems(model: model, actions: actions) }
        // The default item only leads to the system's "help isn't available" message.
        CommandGroup(replacing: .help) {
            Button("Archipel Help", systemImage: "questionmark.circle") { NSWorkspace.shared.open(AppActions.helpURL) }
        }
    }
}

/// What both the menu bar and the command palette do, so the two cannot drift apart.
struct AppActions {
    let model: AppModel
    let palette: CommandPaletteModel
    let switcher: TabSwitcherModel
    let updater: Updater
    let isAddingProject: Binding<Bool>
    let openSettings: () -> Void

    static let helpURL = URL(string: "https://github.com/robertjndw/archipel#readme")!

    func addProject() {
        // The folder picker is presented by the main window. Asked for with that closed, it would
        // spring up whenever the window is next opened.
        if model.readyForSheet() { isAddingProject.wrappedValue = true }
    }

    func cloneRepository() {
        model.cloneRepository()
    }

    /// Tabs and sessions live in the main window. A command that changes them with that window
    /// closed, or behind Settings, would act where nobody sees it, so the window comes forward first.
    func inMainWindow(_ action: () -> Void) {
        let key = NSApp.keyWindow
        if !AppModel.isMainWindow(key), !AppModel.isMainWindow(key?.sheetParent) { model.showMainWindow() }
        action()
    }

    // MARK: Palette

    /// `worktree` is the one the branch list switches; without it that is the selected one.
    func present(_ mode: CommandPaletteModel.Mode, worktree: Worktree.ID? = nil) {
        // The palette is drawn over the main window. With that closed, or behind Settings, it
        // would come up where nobody sees it and take the keyboard along.
        let key = NSApp.keyWindow
        // A sheet covers the main window's content, so the palette would open behind it.
        if AppModel.isMainWindow(key?.sheetParent) || (AppModel.isMainWindow(key) && key?.attachedSheet != nil) { return }
        if !AppModel.isMainWindow(key) { model.showMainWindow() }
        palette.present(mode, app: model, commands: PaletteCommand.standard(model: model, actions: self), worktree: worktree)
    }

    // MARK: Tabs and files

    /// ⌘W belongs to whatever is in front. Tabs live in the main window, so only with that as the
    /// key window does it close one; with Settings, the menu bar panel or a sheet in front it must
    /// not end a session in the window behind.
    ///
    /// The palette and the tab switcher are in front of the tabs, so with one of them up ⌘W
    /// dismisses it and leaves the tab behind it alone.
    func closeTabOrWindow() {
        let key = NSApp.keyWindow
        if AppModel.isMainWindow(key), palette.isPresented || switcher.isActive {
            palette.dismiss()
            if switcher.isActive { switcher.cancel() }
        } else if AppModel.isMainWindow(key), key?.attachedSheet == nil, let tab = model.focusedTab {
            model.close(tab: tab.id)
        } else {
            key?.performClose(nil)
        }
    }

    /// The file in the focused tab, when it has edits to save.
    var unsavedFocusedFile: URL? {
        guard case .file(let url)? = model.focusedTab?.content, model.documents.isDirty(url) else { return nil }
        return url
    }

    func save() {
        // NSDocument.save(_:) is the standard saveDocument: selector. Sent up the responder chain
        // first, where the editor's text view answers it when it has the keyboard focus.
        if NSApp.sendAction(#selector(NSDocument.save(_:)), to: nil, from: nil) { return }
        // Nobody took it: the focus is in the sidebar or the inspector, say. The focused tab's file
        // is still what Save means. A failure shows in the editor, which reads the buffer's error.
        if let url = unsavedFocusedFile { try? model.documents.save(url) }
    }

    var focusedSession: Session? {
        model.focusedSessionID.flatMap { model.workspace.session(id: $0) }
    }

    func renameFocusedSession() {
        guard let session = focusedSession, model.readyForSheet() else { return }
        model.renameRequest = RenameTarget(kind: .session(session.id), name: session.displayTitle)
    }

    func restartFocusedSession(fresh: Bool = false) {
        if let id = model.focusedSessionID { model.restartSession(id, fresh: fresh) }
    }

    /// History… and Command-Y. A ready chat with the keyboard shows its own panel; see
    /// `AppModel.showHistory()`. With the palette up the key belongs to the palette, which closes
    /// its History on it or switches to it, and from another window there is no focused tab to
    /// speak of.
    func showHistory() {
        if palette.isPresented || !AppModel.isMainWindow(NSApp.keyWindow) {
            present(.history)
        } else {
            model.showHistory()
        }
    }

    /// What Switch to Chat or Switch to Terminal would move the focused session to. Nil when there
    /// is no session or it cannot switch, which the menu and the palette show differently.
    var focusedSessionSwitchTarget: SessionInterface? {
        guard let session = focusedSession, model.canSwitchInterface(session.id) else { return nil }
        return session.effectiveInterface.other
    }

    func switchFocusedSessionInterface() {
        guard let id = model.focusedSessionID, let target = focusedSessionSwitchTarget else { return }
        model.requestInterfaceSwitch(target, for: id)
    }

    // MARK: Find

    /// The chat in the focused tab, which Find in the menu bar searches instead of sending the
    /// text finder actions up the responder chain.
    var focusedChat: ChatSession? {
        model.focusedSessionID.flatMap { model.chats[$0] } ?? model.focusedRunChat
    }

    /// Opens Find in the focused chat, or puts the cursor back into its field.
    func findInChat() {
        // With Settings or a sheet in front, the chat behind it is not what ⌘F is about.
        guard AppModel.isMainWindow(NSApp.keyWindow), focusedChat?.showFind() == true else {
            NSSound.beep()
            return
        }
    }

    func stepFindInChat(forward: Bool) {
        guard AppModel.isMainWindow(NSApp.keyWindow), focusedChat?.stepFind(forward: forward) == true else {
            NSSound.beep()
            return
        }
    }

    /// The run in the focused tab.
    var focusedRun: RunEngine? {
        model.focusedRunID.flatMap { model.orchestrator.engine(for: $0) }
    }

    var focusedWebTab: ArchipelCore.Tab? {
        guard let tab = model.focusedTab, case .web = tab.content else { return nil }
        return tab
    }

    func reloadFocusedPage() {
        guard let tab = focusedWebTab else { return }
        _ = model.webPages.page(for: tab.id)?.reload()
    }

    // MARK: Zoom

    enum ZoomStep {
        case zoomIn, zoomOut, actualSize
    }

    /// What Zoom In and Zoom Out change: the focused tab's chat or terminal. Nil for the other
    /// kinds of tab, where the menu's items are off and their keys go on to the tab.
    enum ZoomTarget {
        case chat
        case terminal(TerminalSession)
    }

    var zoomTarget: ZoomTarget? {
        // A run's tab shows chats too, at the size every chat is shown at.
        guard let id = model.focusedSessionID else { return model.focusedRunID == nil ? nil : .chat }
        if model.chats[id] != nil { return .chat }
        return model.terminals[id].map(ZoomTarget.terminal)
    }

    var chatZoom: CGFloat {
        ChatZoom.clamped(UserDefaults.standard.object(forKey: LayoutDefaults.chatZoom) as? Double ?? ChatZoom.actualSize)
    }

    /// Whether `step` would change anything. A chat stops at the ends of `ChatZoom`'s stops. A
    /// terminal does not say what size it is at, so its items stay on.
    func canZoom(_ step: ZoomStep) -> Bool {
        switch zoomTarget {
        case nil: false
        case .terminal: true
        case .chat:
            switch step {
            case .zoomIn: ChatZoom.step(above: chatZoom) != nil
            case .zoomOut: ChatZoom.step(below: chatZoom) != nil
            case .actualSize: chatZoom != ChatZoom.actualSize
            }
        }
    }

    func zoom(_ step: ZoomStep) {
        // With Settings or a sheet in front, the tab behind it is not what the key is about.
        guard AppModel.isMainWindow(NSApp.keyWindow), let target = zoomTarget else {
            NSSound.beep()
            return
        }
        switch target {
        case .chat:
            let zoom: CGFloat? = switch step {
            case .zoomIn: ChatZoom.step(above: chatZoom)
            case .zoomOut: ChatZoom.step(below: chatZoom)
            case .actualSize: ChatZoom.actualSize
            }
            // Every chat reads this through its AppStorage and redraws.
            if let zoom { UserDefaults.standard.set(Double(zoom), forKey: LayoutDefaults.chatZoom) }
        case .terminal(let terminal):
            switch step {
            case .zoomIn: terminal.changeFontSize(.increase)
            case .zoomOut: terminal.changeFontSize(.decrease)
            case .actualSize: terminal.changeFontSize(.reset)
            }
        }
    }

    // MARK: Worktrees

    /// The rows picked together in the sidebar when there are several, else the selected worktree.
    /// The primary checkout is the project itself and cannot be removed, so it is left out.
    var removableWorktrees: [Worktree] {
        let picked = model.multiSelectedWorktrees
        if !picked.isEmpty { return picked.filter { !$0.isMain } }
        guard let worktree = model.selectedWorktree, !worktree.isMain else { return [] }
        return [worktree]
    }

    var removeWorktreesTitle: String {
        let count = removableWorktrees.count
        return count > 1 ? String(localized: "Remove \(count) Worktrees…") : String(localized: "Remove Worktree…")
    }

    func removeSelectedWorktree() {
        model.requestRemoval(of: removableWorktrees)
    }

    var archivableWorktrees: [Worktree] {
        removableWorktrees.filter(model.canArchive)
    }

    var archiveWorktreesTitle: String {
        let count = archivableWorktrees.count
        return count > 1 ? String(localized: "Archive \(count) Worktrees") : String(localized: "Archive Worktree")
    }

    func archiveSelectedWorktrees() {
        model.requestArchive(of: archivableWorktrees)
    }

    private var worktreesToMarkRead: [Worktree] {
        let picked = model.multiSelectedWorktrees
        return picked.isEmpty ? [model.selectedWorktree].compactMap(\.self) : picked
    }

    var selectedWorktreeHasUnread: Bool {
        worktreesToMarkRead.contains(where: model.hasUnread(in:))
    }

    func markSelectedWorktreeRead() {
        for worktree in worktreesToMarkRead { model.markRead(worktree: worktree.id) }
    }

    /// The project the Add Worktree sheet would open for. Nil without git or the repository's
    /// folder, which the sheet needs for everything it shows.
    var projectForNewWorktree: Project? {
        guard model.isGitAvailable, let project = model.project(ofWorktree: model.selectedWorktree?.id),
              !model.isPrimaryCheckoutMissing(of: project)
        else { return nil }
        return project
    }

    func addWorktree() {
        if let project = projectForNewWorktree, model.readyForSheet() { model.addWorktreeProjectID = project.id }
    }

    /// New Worktree, which skips the sheet. Off while the last one for the project is still being
    /// created, so holding the shortcut does not make a row per key repeat.
    var canStartWorktree: Bool {
        guard let project = projectForNewWorktree else { return false }
        return !model.placeholderCreations.contains(project.id)
    }

    func startWorktree() {
        if let project = projectForNewWorktree { model.startPlaceholderWorktree(in: project) }
    }

    var worktreeForBranchRename: Worktree? {
        guard let worktree = model.selectedWorktree, model.canRenameBranch(worktree.id) else { return nil }
        return worktree
    }

    func renameBranch() {
        if let worktree = worktreeForBranchRename { model.requestBranchName(for: worktree.id, purpose: .rename) }
    }

    var worktreeForBranchSwitch: Worktree? {
        guard model.isGitAvailable, let worktree = model.selectedWorktree, !model.missingWorktrees.contains(worktree.id) else { return nil }
        return worktree
    }

    func switchBranch() {
        if let worktree = worktreeForBranchSwitch { present(.branches, worktree: worktree.id) }
    }

    func sync(_ action: SyncAction) {
        if let worktree = model.selectedWorktree { model.sync(action, worktree: worktree.id) }
    }

    // MARK: Inspector and sidebar

    var isInspectorShown: Bool {
        UserDefaults.standard.object(forKey: LayoutDefaults.showsInspector) as? Bool ?? true
    }

    func toggleInspector() {
        UserDefaults.standard.set(!isInspectorShown, forKey: LayoutDefaults.showsInspector)
    }

    func revealInspector(_ tab: InspectorView.Tab) {
        LayoutDefaults.revealInspector(tab)
    }

    /// Without a pull request the inspector has no such tab and would show Changes instead.
    var hasPullRequestToShow: Bool {
        model.selectedWorktree.flatMap { model.gitState(for: $0.id)?.pullRequest } != nil
    }

    func showPullRequest() {
        guard hasPullRequestToShow else { return }
        revealInspector(.pullRequest)
    }

    var isSidebarCollapsed: Bool {
        UserDefaults.standard.bool(forKey: LayoutDefaults.collapsesSidebar)
    }

    func toggleSidebar() {
        UserDefaults.standard.set(!isSidebarCollapsed, forKey: LayoutDefaults.collapsesSidebar)
    }

    var canCommit: Bool {
        model.isGitAvailable && model.selectedWorktree != nil
    }

    /// Commit… from the keyboard: the Changes tab with the cursor in the message field, so the rest
    /// (type, ⌘↩) needs no mouse either.
    func startCommit() {
        guard canCommit else { return }
        revealInspector(.changes)
        model.focusCommitMessageRequest = true
        // A folder that is not a repository has no commit field to take the request, and a request
        // left standing would grab the cursor later, in some other worktree.
        Task { [model] in
            try? await Task.sleep(for: .seconds(1))
            model.focusCommitMessageRequest = false
        }
    }
}

// MARK: - Menus

private struct UpdateMenuItem: View {
    let updater: Updater

    var body: some View {
        Button("Check for Updates…", systemImage: "arrow.down.circle") { updater.checkForUpdates() }
            .disabled(!Updater.isEnabled || !updater.canCheckForUpdates)
    }
}

private struct FileMenuItems: View {
    let model: AppModel
    let actions: AppActions

    private static let newSessionModifiers: [EventModifiers] = [.command, [.command, .option], [.command, .shift]]

    var body: some View {
        let worktree = model.worktreeForNewSession(model.selectedWorktree?.id)
        // Every enabled agent gets an item, but only the first three get a shortcut: zipping with
        // the modifiers would drop the agents past the third from the menu altogether.
        ForEach(Array(model.agentsInMenuOrder.enumerated()), id: \.element.id) { index, agent in
            Button(String(localized: "New \(agent.displayName) Session"), symbol: agent.symbolName) {
                if let worktree { actions.inMainWindow { model.newSession(in: worktree.id, agent: agent) } }
            }
            .keyboardShortcut(index < Self.newSessionModifiers.count ? KeyboardShortcut("t", modifiers: Self.newSessionModifiers[index]) : nil)
            .disabled(worktree == nil || !model.canStartSession(with: agent))
        }
        PresetMenu(model: model, actions: actions, worktree: worktree?.id)
        NewSessionInMenu(model: model, actions: actions, worktree: worktree?.id)
        if model.settings.orchestratorEnabled {
            // Control-Command, where the presets already are: the T keys with Command, Option and
            // Shift belong to the first three agents.
            Button("New Orchestrator Run", systemImage: OrchestratorTab.symbolName) {
                if let worktree { actions.inMainWindow { model.newOrchestratorRun(in: worktree.id) } }
            }
            .keyboardShortcut("t", modifiers: [.command, .control])
            .disabled(worktree == nil || !model.canStartOrchestrator)
        }
        Divider()
        Button("Add Project…", systemImage: "folder.badge.plus") { actions.addProject() }
            .keyboardShortcut("o", modifiers: [.command, .shift])
        Button("Clone Repository…", systemImage: "square.and.arrow.down.on.square") { actions.cloneRepository() }
            .keyboardShortcut("o", modifiers: [.command, .option, .shift])
        Button("New Island…", systemImage: "plus.square.on.square") {
            if model.readyForSheet() { model.isCreatingIsland = true }
        }
        Divider()
        Button(model.focusedTab == nil ? "Close" : "Close Tab", systemImage: "xmark") { actions.closeTabOrWindow() }
            .keyboardShortcut("w")
    }
}

/// Each agent that can run either way, in the interface its plain item above does not open. No
/// shortcuts: ⌘T, ⌥⌘T and ⇧⌘T already belong to the first three agents, so there is no Option
/// alternate of them left to give.
private struct NewSessionInMenu: View {
    let model: AppModel
    let actions: AppActions
    let worktree: Worktree.ID?

    var body: some View {
        let agents = model.agentsInMenuOrder.filter { $0.acp != nil }
        if !agents.isEmpty {
            Menu("New Session In", systemImage: "rectangle.on.rectangle") {
                ForEach(agents, id: \.id) { agent in
                    let other = model.defaultInterface(for: agent).other
                    Button(String(localized: "\(agent.displayName) in \(other.title)"), symbol: agent.symbolName) {
                        if let worktree { actions.inMainWindow { model.newSession(in: worktree, agent: agent, interface: other) } }
                    }
                    .disabled(worktree == nil || !model.canStartSession(with: agent))
                }
            }
        }
    }
}

/// Launch presets as one submenu, so the File menu does not grow with every preset the user adds.
private struct PresetMenu: View {
    let model: AppModel
    let actions: AppActions
    let worktree: Worktree.ID?

    var body: some View {
        let entries = model.presetsInMenuOrder
        Menu("New Session with Preset", systemImage: "rectangle.stack") {
            ForEach(Array(entries.enumerated()), id: \.element.preset.id) { index, entry in
                let button = Button("\(entry.agent.displayName): \(entry.preset.title)", symbol: entry.agent.symbolName) {
                    if let worktree { actions.inMainWindow { model.newSession(in: worktree, agent: entry.agent, preset: entry.preset) } }
                }
                .disabled(worktree == nil || !model.canStartSession(with: entry.agent))
                // Only nine digit keys exist; the rest are reachable from the menu and the palette.
                if index < 9 {
                    button.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .control])
                } else {
                    button
                }
            }
            if entries.isEmpty { Text("No Presets") }
            Divider()
            Button("Edit Presets…") {
                SettingsView.select(.agents)
                actions.openSettings()
            }
        }
    }
}

private struct SaveMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        Button("Save", systemImage: "square.and.arrow.down") { actions.save() }
            .keyboardShortcut("s")
            .disabled(actions.unsavedFocusedFile == nil)
        Button("Save All", systemImage: "square.and.arrow.down.on.square") { model.saveAllDocuments() }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(model.documents.dirtyURLs.isEmpty)
    }
}

/// Edit > Find. A focused chat searches its conversation. Everything else gets the standard text
/// finder actions up the responder chain: the file editor's text view answers them with its find
/// bar, a terminal with Ghostty's scrollback search. The editor takes the shortcuts itself before
/// the menu sees them; a terminal hands them to the menu first.
private struct FindMenu: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        // Whether a chat has the focus is looked up on click, not read here: a menu that followed
        // the chat would be rebuilt with every chunk of a reply.
        Divider()
        Menu("Find") {
            Button("Find…", systemImage: "magnifyingglass") { find() }
                .keyboardShortcut("f")
            Button("Find Next", systemImage: "chevron.down") { step(.nextMatch) }
                .keyboardShortcut("g")
            Button("Find Previous", systemImage: "chevron.up") { step(.previousMatch) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Use Selection for Find") { Self.send(.setSearchString) }
                .keyboardShortcut("e")
        }
    }

    /// With Settings or a sheet in front, the chat behind it is not what the key is about.
    private var chatHasFocus: Bool {
        AppModel.isMainWindow(NSApp.keyWindow) && actions.focusedChat != nil
    }

    private func find() {
        if chatHasFocus { actions.findInChat() } else { Self.send(.showFindInterface) }
    }

    /// While a terminal's search is open, the keyboard is usually in its field, and the field's
    /// editor answers the finder action itself without the terminal ever hearing of it. So the
    /// search is stepped directly, which also sends off a needle that is still waiting.
    private func step(_ action: NSTextFinder.Action) {
        let forward = action == .nextMatch
        if chatHasFocus {
            actions.stepFindInChat(forward: forward)
        } else if !model.stepTerminalSearch(forward: forward) {
            Self.send(action)
        }
    }

    private static func send(_ action: NSTextFinder.Action) {
        // The tag is how performTextFinderAction(_:) tells the actions apart.
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
    }
}

/// Sits right below Show Sidebar, since it filters what the sidebar lists.
private struct SidebarFilterMenuItem: View {
    let model: AppModel

    var body: some View {
        Button(model.needsMeFilterTitle, systemImage: model.needsMeFilterSymbol) { model.toggleNeedsMeFilter() }
            .keyboardShortcut("u", modifiers: [.command, .option])
    }
}

private struct SplitMenuItem: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        Button("Split Right", systemImage: "rectangle.split.2x1") {
            if let tab = model.focusedTab { actions.inMainWindow { model.split(tab: tab.id) } }
        }
        .keyboardShortcut("\\")
        .disabled((model.selectedWorktree?.focusedPane?.tabs.count ?? 0) < 2)
    }
}

private struct InspectorMenuItems: View {
    let actions: AppActions
    @AppStorage(LayoutDefaults.showsInspector) private var showInspector = true

    var body: some View {
        Button(showInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing") { showInspector.toggle() }
            .keyboardShortcut("0", modifiers: [.command, .option])
        Button("Show Files", systemImage: "folder") { actions.revealInspector(.files) }
            .keyboardShortcut("1", modifiers: [.command, .option])
        Button("Show Changes", systemImage: "plus.forwardslash.minus") { actions.revealInspector(.changes) }
            .keyboardShortcut("2", modifiers: [.command, .option])
        // Read here and not in the App's body, which would redraw with every pull request change.
        Button("Show Pull Request", systemImage: "arrow.triangle.pull") { actions.showPullRequest() }
            .keyboardShortcut("3", modifiers: [.command, .option])
            .disabled(!actions.hasPullRequestToShow)
    }
}

/// View > Actual Size, Zoom In and Zoom Out, for the focused chat or terminal.
///
/// Ghostty binds the same three keys to its font size and lets the menu have them first, so for a
/// terminal the items hand the change back to it.
private struct ZoomMenuItems: View {
    let model: AppModel
    let actions: AppActions
    /// Read so the items at the ends of the stops turn off as the zoom gets there.
    @AppStorage(LayoutDefaults.chatZoom) private var chatZoom = Double(ChatZoom.actualSize)

    var body: some View {
        Button("Actual Size", systemImage: "1.magnifyingglass") { actions.zoom(.actualSize) }
            .keyboardShortcut("0")
            .disabled(!actions.canZoom(.actualSize))
        Button("Zoom In", systemImage: "plus.magnifyingglass") { actions.zoom(.zoomIn) }
            .keyboardShortcut("+")
            .disabled(!actions.canZoom(.zoomIn))
        Button("Zoom Out", systemImage: "minus.magnifyingglass") { actions.zoom(.zoomOut) }
            .keyboardShortcut("-")
            .disabled(!actions.canZoom(.zoomOut))
    }
}

/// All navigation in one menu: the palette's pickers, tabs, panes and islands.
private struct GoMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let hasOtherPane = (model.selectedWorktree?.panes.count ?? 0) > 1
        let islands = model.workspace.islands
        Button("Go to…", systemImage: "arrow.right.circle") { actions.present(.goTo) }
            .keyboardShortcut("k")
        Button("Open Quickly…", systemImage: "doc.text.magnifyingglass") { actions.present(.openFile) }
            .keyboardShortcut("p")
            .disabled(model.selectedWorktree == nil)
        // Safari's key for its history.
        Button("History…", systemImage: "clock.arrow.circlepath") { actions.showHistory() }
            .keyboardShortcut("y")
            .disabled(!model.canShowHistory)
        Divider()
        Button("Next Tab", systemImage: "chevron.right") { actions.inMainWindow { model.selectAdjacentTab(offset: 1) } }
            .keyboardShortcut("]", modifiers: [.command, .shift])
        Button("Previous Tab", systemImage: "chevron.left") { actions.inMainWindow { model.selectAdjacentTab(offset: -1) } }
            .keyboardShortcut("[", modifiers: [.command, .shift])
        // The shortcut is shown for discoverability only; the key monitor takes Ctrl-Tab
        // first so it can keep the panel up while Control is held.
        Button("Switch to Recent Tab", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
            actions.switcher.press(offset: 1, app: model)
            actions.switcher.commit()
        }
        .keyboardShortcut(.tab, modifiers: .control)
        Divider()
        // The keys Ghostty and Terminal use for moving between splits.
        Button("Focus Next Pane", systemImage: "arrow.right.square") { actions.inMainWindow { model.focusAdjacentPane(offset: 1) } }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!hasOtherPane)
        Button("Focus Previous Pane", systemImage: "arrow.left.square") { actions.inMainWindow { model.focusAdjacentPane(offset: -1) } }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!hasOtherPane)
        Divider()
        Button("Next Session Needing Attention", systemImage: "bell.badge") { actions.inMainWindow { model.selectNextNeedingAttention() } }
            .keyboardShortcut("u", modifiers: [.command, .shift])
        Divider()
        Button("Next Island", systemImage: "chevron.right") { actions.inMainWindow { model.selectAdjacentIsland(offset: 1) } }
            .keyboardShortcut("]", modifiers: [.command, .control])
            .disabled(islands.count < 2)
        Button("Previous Island", systemImage: "chevron.left") { actions.inMainWindow { model.selectAdjacentIsland(offset: -1) } }
            .keyboardShortcut("[", modifiers: [.command, .control])
            .disabled(islands.count < 2)
        ForEach(Array(islands.prefix(9).enumerated()), id: \.element.id) { index, island in
            Button(island.name, systemImage: island.symbol) { actions.inMainWindow { model.selectIsland(at: index) } }
                // A key equivalent swallows the key even when its item does nothing. With a single
                // island there is nowhere to switch to, and Ctrl-1 belongs to the terminal.
                .keyboardShortcut(islands.count > 1 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .control) : nil)
        }
    }
}

private struct ProjectMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let worktree = model.selectedWorktree
        let project = model.project(ofWorktree: worktree?.id)
        // A missing folder has nowhere to run, as for the New Session items.
        let canRun = model.worktreeForNewSession(worktree?.id) != nil
        Button("Run", systemImage: "play") {
            if let worktree { actions.inMainWindow { model.runProject(in: worktree.id) } }
        }
        .keyboardShortcut("r")
        .disabled(!canRun)
        Button("Run Setup Script", systemImage: "wrench.and.screwdriver") {
            if let worktree { actions.inMainWindow { model.startScript(.setup, in: worktree.id) } }
        }
        .disabled(!canRun || project?.scripts.setupCommand == nil)
        Divider()
        Button(model.preferredEditor.map { String(localized: "Open in \($0.name)") } ?? String(localized: "Open in Editor"), systemImage: "chevron.left.forwardslash.chevron.right") {
            if let worktree { model.openInEditor(worktree.path) }
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        .disabled(worktree == nil || model.preferredEditor == nil)
        Divider()
        Button("New Worktree", systemImage: "plus.square.dashed") { actions.startWorktree() }
            .keyboardShortcut("n", modifiers: [.command, .option])
            .disabled(!actions.canStartWorktree)
        Button("Add Worktree…", systemImage: "plus") { actions.addWorktree() }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(actions.projectForNewWorktree == nil)
        Button("Switch Branch…", systemImage: "arrow.triangle.swap") { actions.switchBranch() }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(actions.worktreeForBranchSwitch == nil)
        Button("Rename Branch…", systemImage: "pencil") { actions.renameBranch() }
            .disabled(actions.worktreeForBranchRename == nil)
        Button(actions.archiveWorktreesTitle, systemImage: "archivebox") { actions.archiveSelectedWorktrees() }
            // Mail's shortcut for Archive.
            .keyboardShortcut("a", modifiers: [.command, .control])
            .disabled(actions.archivableWorktrees.isEmpty)
        Button(actions.removeWorktreesTitle, systemImage: "minus.circle") { actions.removeSelectedWorktree() }
            .disabled(actions.removableWorktrees.isEmpty)
        Button("Show Archive…", systemImage: "archivebox") { model.showArchive() }
            .disabled(model.archiveEntries.isEmpty)
        Divider()
        Button("Commit…", systemImage: "checkmark.circle") { actions.startCommit() }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(!actions.canCommit)
        SyncMenuItems(model: model, actions: actions)
        Divider()
        Button("Mark as Read", systemImage: "envelope.open") { actions.markSelectedWorktreeRead() }
            .disabled(!actions.selectedWorktreeHasUnread)
        Divider()
        Button("Project Settings…", systemImage: "gearshape") {
            if let project { model.openProjectSettings(project.id) }
        }
        .disabled(project == nil)
    }
}

private struct SyncMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let id = model.selectedWorktree?.id
        let publishes = model.pushPublishes(id)
        Button("Pull", systemImage: "arrow.down") { actions.sync(.pull) }
            .disabled(!model.canSync(.pull, id))
        Button(model.pushTitle(id), systemImage: publishes ? "icloud.and.arrow.up" : "arrow.up") { actions.sync(.push) }
            .disabled(!model.canSync(.push, id))
        Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { actions.sync(.fetch) }
            .disabled(!model.canSync(.fetch, id))
    }
}

private struct SessionMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let session = actions.focusedSession
        Button("Rename Session…", systemImage: "pencil") { actions.renameFocusedSession() }
            .disabled(session == nil)
        Button("Restart Session", systemImage: "arrow.clockwise") { actions.restartFocusedSession() }
            .disabled(session == nil)
            .modifierKeyAlternate(.option) {
                // Without a conversation there is nothing a plain restart would resume.
                Button("Restart with a New Conversation", systemImage: "plus.bubble") { actions.restartFocusedSession(fresh: true) }
                    .disabled(session?.agentSessionID == nil)
            }
        // Named after where it goes even when disabled, so the item does not read as missing.
        let target = actions.focusedSessionSwitchTarget ?? session?.effectiveInterface.other ?? .acp
        Button("Switch to \(target.title)", systemImage: target.symbolName) { actions.switchFocusedSessionInterface() }
            .keyboardShortcut("c", modifiers: [.command, .control])
            .disabled(actions.focusedSessionSwitchTarget == nil)
        // A run left in a tab from when the orchestrator was on can still be paused.
        if model.settings.orchestratorEnabled || actions.focusedRun != nil {
            Section("Run") {
                let run = actions.focusedRun
                let pause = run.flatMap { OrchestratorTab.pauseAction(for: $0.run) }
                // Named even when disabled, so the item does not read as missing.
                Button(pause?.title ?? String(localized: "Pause Run"), systemImage: pause?.symbol ?? "pause") {
                    if let run, let pause { OrchestratorTab.perform(pause, on: run) }
                }
                .disabled(pause == nil)
            }
        }
        Divider()
        Button("Reload Page", systemImage: "arrow.clockwise") { actions.reloadFocusedPage() }
            .disabled(actions.focusedWebTab == nil)
    }
}
