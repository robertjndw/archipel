import AgentKit
import ArchipelCore
import ChatUI
import EditorUI
import InspectorUI
import RemoteFolderKit
import SwiftUI
import TerminalKit

/// The menu bar. Every menu's items are a view of their own that reads the model in its own body:
/// read in the App's scene body instead, any change to the model would rebuild every menu.
struct AppCommands: Commands {
    let model: AppModel
    let updater: Updater
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        // Handed over here because the menu bar is the one thing that is built at launch and stays
        // for as long as the app runs. A view of a window could not do it: the app keeps running
        // after its windows are closed, and may be launched without one.
        let _ = model.openWindowScene = { [openWindow] id in openWindow(id: AppModel.mainWindowID, value: id) }
        // From here, before the scene opens a window of its own; see `restoreWindows()`.
        let _ = model.restoreWindows()
        let showSettings: () -> Void = { [openSettings] in openSettings() }
        // The palette's commands act on the window the palette is in, whichever is active by then.
        let _ = model.paletteCommands = { [updater] window in
            PaletteCommand.standard(model: window.app, actions: AppActions(model: window.app, pinnedWindow: window, updater: updater, openSettings: showSettings))
        }
        let actions = AppActions(model: model, updater: updater, openSettings: showSettings)
        CommandGroup(after: .appInfo) { UpdateMenuItem(updater: updater) }
        CommandGroup(replacing: .newItem) { FileMenuItems(model: model, actions: actions) }
        CommandGroup(replacing: .saveItem) { SaveMenuItems(model: model, actions: actions) }
        CommandGroup(after: .pasteboard) { FindMenu(model: model, actions: actions) }
        // Not SidebarCommands(): its item collapses the split view before the panes know that the
        // sidebar is about to slide.
        CommandGroup(after: .sidebar) {
            SidebarMenuItem(actions: actions)
            SidebarFilterMenuItem(model: model)
            InspectorMenuItems(actions: actions)
            Divider()
            SplitMenuItem(model: model, actions: actions)
            Divider()
            ZoomMenuItems(model: model, actions: actions)
            WrapLinesMenuItem(actions: actions)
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
    /// The palette's window, which its commands act on. Nil for the menu bar, which acts on the
    /// active window at the time an item is chosen. Weak, since the palette keeps its commands.
    weak var pinnedWindow: WindowModel?
    let updater: Updater
    let openSettings: () -> Void

    static let helpURL = URL(string: "https://github.com/robertjndw/archipel#readme")!

    var window: WindowModel {
        pinnedWindow ?? model.activeWindow
    }

    var palette: CommandPaletteModel {
        window.palette
    }

    var switcher: TabSwitcherModel {
        window.switcher
    }

    func addProject() {
        // The folder picker is presented by the window. Asked for with that closed, it would
        // spring up whenever the window is next opened.
        if window.readyForSheet() { window.isAddingProject = true }
    }

    func addRemoteProject() {
        window.addRemoteProject()
    }

    func cloneRepository() {
        window.cloneRepository()
    }

    // MARK: Windows

    func newWindow() {
        model.openNewWindow()
    }

    /// The palette's window, or from the menu bar whichever window is in front, Settings included.
    /// A sheet is closed by its own buttons.
    func closeWindow() {
        let target = pinnedWindow?.nsWindow ?? NSApp.keyWindow
        guard let target, target.sheetParent == nil else { return }
        target.performClose(nil)
    }

    /// Tabs and sessions live in a main window. A command that changes them with that window
    /// closed, or behind Settings, would act where nobody sees it, so the window comes forward first.
    func inMainWindow(_ action: () -> Void) {
        if !window.contains(NSApp.keyWindow) { window.bringForward() }
        action()
    }

    // MARK: Palette

    /// `worktree` is the one the branch list switches; without it that is the open one.
    func present(_ mode: CommandPaletteModel.Mode, worktree: Worktree.ID? = nil) {
        window.present(mode, worktree: worktree)
    }

    // MARK: Tabs and files

    /// ⌘W belongs to whatever is in front. Tabs live in a main window, so only with that as the
    /// key window does it close one; with Settings, the menu bar panel or a sheet in front it must
    /// not end a session in the window behind.
    ///
    /// The palette and the tab switcher are in front of the tabs, so with one of them up ⌘W
    /// dismisses it and leaves the tab behind it alone.
    func closeTabOrWindow() {
        let key = NSApp.keyWindow
        let window = model.window(for: key)
        if let window, window.palette.isPresented || window.switcher.isActive {
            window.palette.dismiss()
            if window.switcher.isActive { window.switcher.cancel() }
        } else if let window, key?.attachedSheet == nil, let tab = window.focusedTab {
            window.close(tab: tab.id)
        } else {
            key?.performClose(nil)
        }
    }

    /// The file in the focused tab, when it has edits to save.
    var unsavedFocusedFile: URL? {
        guard case .file(let url)? = window.focusedTab?.content, model.documents.isDirty(url) else { return nil }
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
        window.focusedSessionID.flatMap { model.workspace.session(id: $0) }
    }

    func renameFocusedSession() {
        guard let session = focusedSession, window.readyForSheet() else { return }
        window.renameRequest = RenameTarget(kind: .session(session.id), name: session.displayTitle)
    }

    func restartFocusedSession(fresh: Bool = false) {
        if let id = window.focusedSessionID { window.restartSession(id, fresh: fresh) }
    }

    /// History… and Command-Y. A ready chat with the keyboard shows its own panel; see
    /// `WindowModel.showHistory()`. With the palette up the key belongs to the palette, which
    /// closes its History on it or switches to it, and from another window there is no focused
    /// tab to speak of.
    func showHistory() {
        if palette.isPresented || NSApp.keyWindow == nil || NSApp.keyWindow !== window.nsWindow {
            present(.history)
        } else {
            window.showHistory()
        }
    }

    /// What Switch to Chat or Switch to Terminal would move the focused session to. Nil when there
    /// is no session or it cannot switch, which the menu and the palette show differently.
    var focusedSessionSwitchTarget: SessionInterface? {
        guard let session = focusedSession, model.canSwitchInterface(session.id) else { return nil }
        return session.effectiveInterface.other
    }

    func switchFocusedSessionInterface() {
        guard let id = window.focusedSessionID, let target = focusedSessionSwitchTarget else { return }
        window.requestInterfaceSwitch(target, for: id)
    }

    // MARK: Find

    /// The chat in the focused tab, which Find in the menu bar searches instead of sending the
    /// text finder actions up the responder chain.
    var focusedChat: ChatSession? {
        window.focusedSessionID.flatMap { model.chat(of: $0) } ?? window.focusedRunChat
    }

    /// Whether the window is the key window. False with Settings or a sheet in front.
    private var isKey: Bool {
        window.nsWindow != nil && NSApp.keyWindow === window.nsWindow
    }

    /// Opens Find in the focused chat, or puts the cursor back into its field.
    func findInChat() {
        // With Settings or a sheet in front, the chat behind it is not what ⌘F is about.
        guard isKey, focusedChat?.showFind() == true else {
            NSSound.beep()
            return
        }
    }

    func stepFindInChat(forward: Bool) {
        guard isKey, focusedChat?.stepFind(forward: forward) == true else {
            NSSound.beep()
            return
        }
    }

    /// The run in the focused tab.
    var focusedRun: RunEngine? {
        window.focusedRunID.flatMap { model.orchestrator.engine(for: $0) }
    }

    var focusedWebTab: ArchipelCore.Tab? {
        guard let tab = window.focusedTab, case .web = tab.content else { return nil }
        return tab
    }

    func reloadFocusedPage() {
        guard let tab = focusedWebTab else { return }
        model.webPages.reload(tab.id)
    }

    func goBackInFocusedPage() {
        if let tab = focusedWebTab { model.webPages.goBack(in: tab.id) }
    }

    func goForwardInFocusedPage() {
        if let tab = focusedWebTab { model.webPages.goForward(in: tab.id) }
    }

    // MARK: Zoom

    enum ZoomStep {
        case zoomIn, zoomOut, actualSize
    }

    /// What Zoom In and Zoom Out change: the focused tab's chat, terminal, file, diff or page.
    enum ZoomTarget {
        case chat
        case editor
        case terminal(TerminalSession)
        case page
    }

    var zoomTarget: ZoomTarget? {
        // A run's tab shows chats too, at the size every chat is shown at.
        guard let id = window.focusedSessionID else {
            if window.focusedRunID != nil { return .chat }
            switch window.focusedTab?.content {
            case .file, .diff: return .editor
            case .web: return .page
            default: return nil
            }
        }
        if model.chat(of: id) != nil { return .chat }
        return model.terminal(of: id).map(ZoomTarget.terminal)
    }

    private func storedZoom(_ key: String) -> CGFloat {
        ChatZoom.clamped(UserDefaults.standard.object(forKey: key) as? Double ?? ChatZoom.actualSize)
    }

    private func zoom(after step: ZoomStep, from zoom: CGFloat) -> CGFloat? {
        switch step {
        case .zoomIn: ChatZoom.step(above: zoom)
        case .zoomOut: ChatZoom.step(below: zoom)
        case .actualSize: zoom == ChatZoom.actualSize ? nil : ChatZoom.actualSize
        }
    }

    /// Whether `step` would change anything. Chats and files stop at the ends of `ChatZoom`'s stops. A
    /// terminal does not say what size it is at, and a page's is not observed, so their items stay on.
    func canZoom(_ step: ZoomStep) -> Bool {
        switch zoomTarget {
        case nil: false
        case .terminal, .page: true
        case .chat: zoom(after: step, from: storedZoom(LayoutDefaults.chatZoom)) != nil
        case .editor: zoom(after: step, from: storedZoom(LayoutDefaults.editorZoom)) != nil
        }
    }

    func zoom(_ step: ZoomStep) {
        // With Settings or a sheet in front, the tab behind it is not what the key is about.
        guard isKey, let target = zoomTarget else {
            NSSound.beep()
            return
        }
        switch target {
        case .chat: changeStoredZoom(LayoutDefaults.chatZoom, step)
        case .editor: changeStoredZoom(LayoutDefaults.editorZoom, step)
        case .terminal(let terminal):
            switch step {
            case .zoomIn: terminal.changeFontSize(.increase)
            case .zoomOut: terminal.changeFontSize(.decrease)
            case .actualSize: terminal.changeFontSize(.reset)
            }
        case .page:
            // The page alone, for as long as its tab is open: how large a site draws its text says
            // nothing about the next one.
            guard let page = window.focusedPageView else { return NSSound.beep() }
            if let zoom = zoom(after: step, from: page.pageZoom) { page.pageZoom = zoom }
        }
    }

    /// Every view drawn at this zoom reads it through its AppStorage and redraws.
    private func changeStoredZoom(_ key: String, _ step: ZoomStep) {
        if let zoom = zoom(after: step, from: storedZoom(key)) { UserDefaults.standard.set(Double(zoom), forKey: key) }
    }

    // MARK: Line wrapping

    /// Whether Wrap Lines makes a difference for the focused tab.
    var canWrapLines: Bool {
        switch window.focusedTab?.content {
        case .file: !showsProse
        case .diff: true
        default: false
        }
    }

    /// Prose always wraps, see `LineWrapping.isAlwaysOn(for:)`.
    var showsProse: Bool {
        if case .file(let url)? = window.focusedTab?.content { LineWrapping.isAlwaysOn(for: url) } else { false }
    }

    // MARK: Worktrees

    /// The rows picked together in the sidebar when there are several, else the open worktree.
    /// The primary checkout is the project itself and cannot be removed, so it is left out.
    var removableWorktrees: [Worktree] {
        let picked = window.multiSelectedWorktrees
        if !picked.isEmpty { return picked.filter { !$0.isMain } }
        guard let worktree = window.openWorktree, !worktree.isMain else { return [] }
        return [worktree]
    }

    var removeWorktreesTitle: String {
        let count = removableWorktrees.count
        return count > 1 ? String(localized: "Remove \(count) Worktrees…") : String(localized: "Remove Worktree…")
    }

    func removeSelectedWorktree() {
        window.requestRemoval(of: removableWorktrees)
    }

    var archivableWorktrees: [Worktree] {
        removableWorktrees.filter(model.canArchive)
    }

    var archiveWorktreesTitle: String {
        let count = archivableWorktrees.count
        if count == 0, !removableWorktrees.isEmpty, removableWorktrees.allSatisfy(\.path.isRemote) { return AppModel.noArchiveOnOtherMachines }
        return count > 1 ? String(localized: "Archive \(count) Worktrees") : String(localized: "Archive Worktree")
    }

    func archiveSelectedWorktrees() {
        model.requestArchive(of: archivableWorktrees, in: window)
    }

    private var worktreesToMarkRead: [Worktree] {
        let picked = window.multiSelectedWorktrees
        return picked.isEmpty ? [window.openWorktree].compactMap(\.self) : picked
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
        guard model.isGitAvailable, let project = model.project(ofWorktree: window.openWorktree?.id),
              !model.isPrimaryCheckoutMissing(of: project)
        else { return nil }
        return project
    }

    func addWorktree() {
        if let project = projectForNewWorktree, window.readyForSheet() { window.addWorktreeProjectID = project.id }
    }

    /// New Worktree, which skips the sheet. Off while the last one for the project is still being
    /// created, so holding the shortcut does not make a row per key repeat.
    var canStartWorktree: Bool {
        guard let project = projectForNewWorktree else { return false }
        return !model.placeholderCreations.contains(project.id)
    }

    func startWorktree() {
        if let project = projectForNewWorktree { model.startPlaceholderWorktree(in: project, window: window.id) }
    }

    // MARK: Scripts

    /// A missing folder has nowhere to run, as for new sessions.
    var worktreeForRun: Worktree? {
        model.worktreeForNewSession(window.openWorktree?.id)
    }

    var worktreeForSetup: Worktree? {
        guard let worktree = worktreeForRun, model.project(ofWorktree: worktree.id)?.scripts.setupCommand != nil else { return nil }
        return worktree
    }

    func run() {
        if let worktree = worktreeForRun { model.runProject(in: worktree.id) }
    }

    func runSetup() {
        if let worktree = worktreeForSetup { model.runSetupScript(in: worktree.id) }
    }

    // MARK: Navigation

    var canOpenQuickly: Bool { window.openWorktree != nil }

    var hasOtherTab: Bool {
        (window.openWorktree?.focusedPane?.tabs.count ?? 0) > 1
    }

    /// Off a count the model keeps, since the menu bar would otherwise be rebuilt with every change
    /// of any session.
    var hasSessionNeedingAttention: Bool {
        let attention = model.workspaceAttention
        return attention.needsAttention + attention.failed + attention.unread > 0
    }

    // MARK: Branches

    var worktreeForBranchRename: Worktree? {
        guard let worktree = window.openWorktree, model.canRenameBranch(worktree.id) else { return nil }
        return worktree
    }

    func renameBranch() {
        if let worktree = worktreeForBranchRename { window.requestBranchName(for: worktree.id, purpose: .rename) }
    }

    var worktreeForBranchSwitch: Worktree? {
        guard model.isGitAvailable, let worktree = window.openWorktree, !model.missingWorktrees.contains(worktree.id) else { return nil }
        return worktree
    }

    func switchBranch() {
        if let worktree = worktreeForBranchSwitch { present(.branches, worktree: worktree.id) }
    }

    func sync(_ action: SyncAction) {
        if let worktree = window.openWorktree { model.sync(action, worktree: worktree.id, askingIn: window) }
    }

    // MARK: Inspector and sidebar

    var isInspectorShown: Bool {
        window.showsInspector
    }

    func toggleInspector() {
        window.showsInspector.toggle()
    }

    func revealInspector(_ tab: InspectorView.Tab) {
        window.revealInspector(tab)
    }

    /// Without a pull request the inspector has no such tab and would show Changes instead.
    var hasPullRequestToShow: Bool {
        window.openWorktree.flatMap { model.gitState(for: $0.id)?.pullRequest } != nil
    }

    func showPullRequest() {
        guard hasPullRequestToShow else { return }
        revealInspector(.pullRequest)
    }

    var isSidebarCollapsed: Bool {
        window.isSidebarCollapsed
    }

    func toggleSidebar() {
        window.isSidebarCollapsed.toggle()
    }

    var canCommit: Bool {
        model.isGitAvailable && window.openWorktree != nil
    }

    /// Commit… from the keyboard: the Changes tab with the cursor in the message field, so the rest
    /// (type, ⌘↩) needs no mouse either.
    func startCommit() {
        guard canCommit else { return }
        revealInspector(.changes)
        let window = window
        window.focusCommitMessageRequest = true
        // A folder that is not a repository has no commit field to take the request, and a request
        // left standing would grab the cursor later, in some other worktree.
        Task {
            try? await Task.sleep(for: .seconds(1))
            window.focusCommitMessageRequest = false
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
        let worktree = model.worktreeForNewSession(model.activeWindow.openWorktree?.id)
        Button("New Window", systemImage: "macwindow.badge.plus") { actions.newWindow() }
            .keyboardShortcut("n")
        Divider()
        // Every enabled agent gets an item, but only the first three get a shortcut: zipping with
        // the modifiers would drop the agents past the third from the menu altogether.
        ForEach(Array(model.agentsInMenuOrder.enumerated()), id: \.element.id) { index, agent in
            Button(String(localized: "New \(agent.displayName) Session"), symbol: agent.symbolName) {
                if let worktree { actions.inMainWindow { model.newSession(in: worktree.id, agent: agent) } }
            }
            .keyboardShortcut(index < Self.newSessionModifiers.count ? KeyboardShortcut("t", modifiers: Self.newSessionModifiers[index]) : nil)
            .disabled(worktree == nil || !model.canStartSession(with: agent, on: worktree?.path.machineID))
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
            .disabled(worktree == nil || !model.canStartOrchestrator(on: worktree?.path.machineID))
        }
        Divider()
        Button("Add Project…", systemImage: "folder.badge.plus") { actions.addProject() }
            .keyboardShortcut("o", modifiers: [.command, .shift])
        if model.settings.remoteMachinesEnabled {
            Button("Add Remote Project…", systemImage: RemoteMachinesFeaturePreview.symbolName) { actions.addRemoteProject() }
        }
        Button("Clone Repository…", systemImage: "square.and.arrow.down.on.square") { actions.cloneRepository() }
            .keyboardShortcut("o", modifiers: [.command, .option, .shift])
        Button("New Island…", systemImage: "plus.square.on.square") {
            if actions.window.readyForSheet() { actions.window.isCreatingIsland = true }
        }
        Divider()
        Button(model.activeWindow.focusedTab == nil ? "Close" : "Close Tab", systemImage: "xmark") { actions.closeTabOrWindow() }
            .keyboardShortcut("w")
        Button("Close Window", systemImage: "xmark.rectangle") { actions.closeWindow() }
            .keyboardShortcut("w", modifiers: [.command, .shift])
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
        let machine = model.machineID(ofWorktree: worktree)
        let agents = model.agentsInMenuOrder.compactMap { agent in
            model.alternateInterface(for: agent, on: machine).map { (agent: agent, other: $0) }
        }
        if !agents.isEmpty {
            Menu("New Session In", systemImage: "rectangle.on.rectangle") {
                ForEach(agents, id: \.agent.id) { agent, other in
                    Button(String(localized: "\(agent.displayName) in \(other.title)"), symbol: agent.symbolName) {
                        if let worktree { actions.inMainWindow { model.newSession(in: worktree, agent: agent, interface: other) } }
                    }
                    .disabled(worktree == nil || !model.canStartSession(with: agent, on: machine))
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
                .disabled(worktree == nil || !model.canStartSession(with: entry.agent, on: model.machineID(ofWorktree: worktree)))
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
        Button("Save All", systemImage: "square.and.arrow.down.on.square") { Task { await model.saveAllDocumentsAndWait() } }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(model.documents.dirtyURLs.isEmpty)
    }
}

/// Edit > Find. A focused chat searches its conversation, a focused terminal its scrollback and a
/// web tab its page, whatever has the keyboard. Everything else gets the standard text finder
/// actions up the responder chain, which the file editor's text view and a diff answer with their
/// find bar. Those two take the shortcuts themselves before the menu sees them; a terminal hands
/// them to the menu first.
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
            Button("Use Selection for Find") { sendOrBeep(.setSearchString) }
                .keyboardShortcut("e")
        }
    }

    /// With Settings or a sheet in front, the chat behind it is not what the key is about.
    private var chatHasFocus: Bool {
        model.isMainWindow(NSApp.keyWindow) && actions.focusedChat != nil
    }

    private func find() {
        if chatHasFocus { return actions.findInChat() }
        if actions.window.startTerminalSearch() || actions.window.startPageFind() { return }
        // A diff opened from the inspector is in front, but the list still has the keyboard.
        if Self.send(.showFindInterface) || actions.window.focusDiffForFind() && Self.send(.showFindInterface) { return }
        NSSound.beep()
    }

    /// While a terminal's search is open, the keyboard is usually in its field, and the field's
    /// editor answers the finder action itself without the terminal ever hearing of it. So the
    /// search is stepped directly, which also sends off a needle that is still waiting.
    private func step(_ action: NSTextFinder.Action) {
        let forward = action == .nextMatch
        if chatHasFocus {
            actions.stepFindInChat(forward: forward)
        } else if !actions.window.stepTerminalSearch(forward: forward), !actions.window.stepPageFind(forward: forward) {
            sendOrBeep(action)
        }
    }

    private func sendOrBeep(_ action: NSTextFinder.Action) {
        if !Self.send(action) { NSSound.beep() }
    }

    /// Whether anything took it.
    private static func send(_ action: NSTextFinder.Action) -> Bool {
        // The tag is how performTextFinderAction(_:) tells the actions apart.
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        return NSApp.sendAction(#selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
    }
}

private struct SidebarMenuItem: View {
    let actions: AppActions

    var body: some View {
        Button(actions.isSidebarCollapsed ? "Show Sidebar" : "Hide Sidebar", systemImage: "sidebar.leading") { actions.toggleSidebar() }
            .keyboardShortcut("s", modifiers: [.control, .command])
    }
}

/// Sits right below Show Sidebar, since it filters what the sidebar lists.
private struct SidebarFilterMenuItem: View {
    let model: AppModel

    var body: some View {
        let window = model.activeWindow
        Button(window.needsMeFilterTitle, systemImage: window.needsMeFilterSymbol) { window.toggleNeedsMeFilter() }
            .keyboardShortcut("u", modifiers: [.command, .option])
    }
}

private struct SplitMenuItem: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let window = model.activeWindow
        Button("Split Right", systemImage: "rectangle.split.2x1") {
            if let tab = window.focusedTab { actions.inMainWindow { model.splitRight(tab: tab.id) } }
        }
        .keyboardShortcut("\\")
        .disabled(!model.canSplit(window.openWorktree?.focusedPane, in: window.openWorktree?.id))
    }
}

private struct InspectorMenuItems: View {
    let actions: AppActions

    var body: some View {
        Button(actions.isInspectorShown ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing") { actions.toggleInspector() }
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

/// View > Actual Size, Zoom In and Zoom Out, for the focused chat, terminal, file, diff or page.
///
/// Ghostty binds the same three keys to its font size and lets the menu have them first, so for a
/// terminal the items hand the change back to it.
private struct ZoomMenuItems: View {
    let model: AppModel
    let actions: AppActions
    /// Read so the items at the ends of the stops turn off as the zoom gets there.
    @AppStorage(LayoutDefaults.chatZoom) private var chatZoom = Double(ChatZoom.actualSize)
    @AppStorage(LayoutDefaults.editorZoom) private var editorZoom = Double(ChatZoom.actualSize)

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

/// One switch for all files and diffs.
private struct WrapLinesMenuItem: View {
    let actions: AppActions
    @AppStorage(LineWrapping.key) private var wrapsLines = false

    var body: some View {
        Toggle("Wrap Lines", systemImage: "arrow.turn.down.left", isOn: actions.showsProse ? .constant(true) : $wrapsLines)
            .disabled(!actions.canWrapLines)
    }
}

/// All navigation in one menu: the palette's pickers, tabs, panes and islands.
private struct GoMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let window = model.activeWindow
        let hasOtherPane = (window.openWorktree?.panes.count ?? 0) > 1
        let hasPageKeys = !hasOtherPane && actions.focusedWebTab != nil
        let islands = model.workspace.islands
        Button("Go to…", systemImage: "arrow.right.circle") { actions.present(.goTo) }
            .keyboardShortcut("k")
        Button("Open Quickly…", systemImage: "doc.text.magnifyingglass") { actions.present(.openFile) }
            .keyboardShortcut("p")
            .disabled(!actions.canOpenQuickly)
        // Safari's key for its history.
        Button("History…", systemImage: "clock.arrow.circlepath") { actions.showHistory() }
            .keyboardShortcut("y")
            .disabled(!model.canShowHistory(in: window))
        Divider()
        Button("Next Tab", systemImage: "chevron.right") { actions.inMainWindow { actions.window.selectAdjacentTab(offset: 1) } }
            .keyboardShortcut("]", modifiers: [.command, .shift])
            .disabled(!actions.hasOtherTab)
        Button("Previous Tab", systemImage: "chevron.left") { actions.inMainWindow { actions.window.selectAdjacentTab(offset: -1) } }
            .keyboardShortcut("[", modifiers: [.command, .shift])
            .disabled(!actions.hasOtherTab)
        // The shortcut is shown for discoverability only; the key monitor takes Ctrl-Tab
        // first so it can keep the panel up while Control is held.
        Button("Switch to Recent Tab", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
            actions.switcher.press(offset: 1, in: actions.window)
            actions.switcher.commit()
        }
        .keyboardShortcut(.tab, modifiers: .control)
        SelectTabMenu(model: model, actions: actions)
        Divider()
        // The keys Ghostty and Terminal use for moving between splits. With nothing to move between
        // they are the ones of a browser, for a web tab; see `PageMenuItems`.
        Button("Focus Next Pane", systemImage: "arrow.right.square") { actions.inMainWindow { actions.window.focusAdjacentPane(offset: 1) } }
            .keyboardShortcut(hasPageKeys ? nil : KeyboardShortcut("]", modifiers: .command))
            .disabled(!hasOtherPane)
        Button("Focus Previous Pane", systemImage: "arrow.left.square") { actions.inMainWindow { actions.window.focusAdjacentPane(offset: -1) } }
            .keyboardShortcut(hasPageKeys ? nil : KeyboardShortcut("[", modifiers: .command))
            .disabled(!hasOtherPane)
        Divider()
        Button("Next Session Needing Attention", systemImage: "bell.badge") { actions.inMainWindow { actions.window.selectNextNeedingAttention() } }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(!actions.hasSessionNeedingAttention)
        Divider()
        Button("Next Island", systemImage: "chevron.right") { actions.inMainWindow { actions.window.selectAdjacentIsland(offset: 1) } }
            .keyboardShortcut("]", modifiers: [.command, .control])
            .disabled(islands.count < 2)
        Button("Previous Island", systemImage: "chevron.left") { actions.inMainWindow { actions.window.selectAdjacentIsland(offset: -1) } }
            .keyboardShortcut("[", modifiers: [.command, .control])
            .disabled(islands.count < 2)
        ForEach(Array(islands.prefix(9).enumerated()), id: \.element.id) { index, island in
            Button(island.name, systemImage: island.symbol) { actions.inMainWindow { actions.window.selectIsland(at: index) } }
                // A key equivalent swallows the key even when its item does nothing. With a single
                // island there is nowhere to switch to, and Ctrl-1 belongs to the terminal.
                .keyboardShortcut(islands.count > 1 ? KeyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .control) : nil)
        }
    }
}

/// The focused pane's tabs by position, on the keys Safari and Terminal have for them. Numbered and
/// not named: agents retitle their sessions all the time, and each time would rebuild the menu.
private struct SelectTabMenu: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let count = model.activeWindow.openWorktree?.focusedPane?.tabs.count ?? 0
        Menu("Select Tab", systemImage: "number") {
            ForEach(1..<10) { number in
                Button(number == 9 ? String(localized: "Last Tab") : String(localized: "Tab \(number)")) {
                    actions.inMainWindow { actions.window.selectTab(forNumberKey: number) }
                }
                .keyboardShortcut(KeyEquivalent(Character(String(number))))
                .disabled(number == 9 ? count == 0 : number > count)
            }
        }
    }
}

private struct ProjectMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let worktree = model.activeWindow.openWorktree
        let project = model.project(ofWorktree: worktree?.id)
        Button("Run", systemImage: "play") { actions.inMainWindow { actions.run() } }
        // In a web tab the key reloads the page, as in a browser. Running the project instead could
        // restart the very server the page comes from.
        .keyboardShortcut(actions.focusedWebTab == nil ? KeyboardShortcut("r") : nil)
        .disabled(actions.worktreeForRun == nil)
        Button("Run Setup Script", systemImage: "wrench.and.screwdriver") { actions.inMainWindow { actions.runSetup() } }
            .disabled(actions.worktreeForSetup == nil)
        Divider()
        Button(model.preferredEditor.map { String(localized: "Open in \($0.name)") } ?? String(localized: "Open in Editor"), systemImage: "chevron.left.forwardslash.chevron.right") {
            if let worktree { model.openInEditor(worktree.path) }
        }
        .keyboardShortcut("e", modifiers: [.command, .shift])
        // Disabled and not left out for a remote one: the menu bar keeps its items.
        .disabled(worktree == nil || worktree?.path.isRemote == true || model.preferredEditor == nil)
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
        Button(actions.removeWorktreesTitle, systemImage: "trash") { actions.removeSelectedWorktree() }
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
            if let project { actions.window.openProjectSettings(project.id) }
        }
        .disabled(project == nil)
    }
}

private struct SyncMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let id = model.activeWindow.openWorktree?.id
        let publishes = model.pushPublishes(id)
        Button("Pull", systemImage: "arrow.down") { actions.sync(.pull) }
            .disabled(!model.canSync(.pull, id))
        Button(model.pushTitle(id), systemImage: publishes ? "icloud.and.arrow.up" : "arrow.up") { actions.sync(.push) }
            .disabled(!model.canSync(.push, id))
        Button("Fetch", systemImage: "arrow.triangle.2.circlepath") { actions.sync(.fetch) }
            .disabled(!model.canSync(.fetch, id))
        if let state = id.flatMap({ model.gitState(for: $0) }), let transfer = state.transfer {
            Button(transfer.stopTitle, systemImage: "xmark") { state.stopTransfer() }
        }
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
        PageMenuItems(model: model, actions: actions)
    }
}

/// The page in the focused web tab. Its keys belong to other items in every other kind of tab, so
/// only one of the two has them at a time.
private struct PageMenuItems: View {
    let model: AppModel
    let actions: AppActions

    var body: some View {
        let tab = actions.focusedWebTab?.id
        // Moving between the panes comes first: the page has its own buttons and swipes for this.
        let hasOtherPane = (model.activeWindow.openWorktree?.panes.count ?? 0) > 1
        let hasKeys = tab != nil && !hasOtherPane
        Section("Page") {
            Button("Back", systemImage: "chevron.backward") { actions.goBackInFocusedPage() }
                .keyboardShortcut(hasKeys ? KeyboardShortcut("[") : nil)
                .disabled(tab.map { !model.webPages.canGoBack(in: $0) } ?? true)
            Button("Forward", systemImage: "chevron.forward") { actions.goForwardInFocusedPage() }
                .keyboardShortcut(hasKeys ? KeyboardShortcut("]") : nil)
                .disabled(tab.map { !model.webPages.canGoForward(in: $0) } ?? true)
            Button("Reload Page", systemImage: "arrow.clockwise") { actions.reloadFocusedPage() }
                .keyboardShortcut(tab == nil ? nil : KeyboardShortcut("r"))
                .disabled(tab == nil)
        }
    }
}
