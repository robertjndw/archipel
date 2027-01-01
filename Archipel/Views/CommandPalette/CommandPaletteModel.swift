import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import EditorUI
import Foundation
import GitKit
import Observation
import RemoteFolderKit

/// An action offered next to the destinations in the palette.
struct PaletteCommand: Identifiable {
    let id: String
    let title: String
    let symbol: String
    /// Display only. The real shortcut lives on the menu item.
    var shortcutHint: String? = nil
    /// Evaluated when the palette opens, so unavailable commands are left out instead of shown disabled.
    var isAvailable = true
    /// False for a command that puts the keyboard somewhere itself (Commit… focuses the message field,
    /// others open a sheet or another window), which the palette's usual hand-back to the focused tab
    /// would undo.
    var refocusesTab = true
    /// Words the command is also found by but does not show, such as the name it used to have.
    var alias: String? = nil
    /// Set for a command that turns the palette into another of its lists instead of closing it.
    var opensMode: CommandPaletteModel.Mode? = nil
    let perform: @MainActor () -> Void

    /// What a query is matched against. The alias comes last, so the positions of a title match
    /// are positions in the title.
    var searchKey: String { alias.map { title + " " + $0 } ?? title }

    /// The palette shows these in this order when the query is empty. They do what the menu items of
    /// the same name do, through the same `AppActions`.
    ///
    /// The window's palette keeps these commands, so they go through `actions`, which holds the
    /// window weakly, and must not capture `window`.
    static func standard(model: AppModel, actions: AppActions) -> [PaletteCommand] {
        let window = actions.window
        let worktree = window.openWorktree
        let worktreeID = worktree?.id
        // Only a folder on this Mac can be handed to another app.
        let isLocal = worktree?.path.isRemote == false
        let project = model.project(ofWorktree: worktreeID)
        let remote = project.flatMap { model.projectRemotes[$0.id] }
        let session = actions.focusedSession
        let publishes = model.pushPublishes(worktreeID)
        // Unavailable commands are left out, so the fallback never shows.
        let switchTarget = actions.focusedSessionSwitchTarget ?? .acp

        // Same rule as the File menu: every agent is listed, the first three show a shortcut.
        let shortcutHints = ["⌘T", "⌥⌘T", "⇧⌘T"]
        let canStartSession = model.worktreeForNewSession(worktreeID) != nil
        let newSessions = model.agentsInMenuOrder.enumerated().flatMap { index, agent in
            let isAvailable = canStartSession && model.canStartSession(with: agent, on: worktree?.path.machineID)
            var commands = [PaletteCommand(
                id: "new-\(agent.id)",
                title: String(localized: "New \(agent.displayName) Session"),
                symbol: agent.symbolName,
                shortcutHint: index < shortcutHints.count ? shortcutHints[index] : nil,
                isAvailable: isAvailable
            ) {
                if let worktreeID { model.newSession(in: worktreeID, agent: agent) }
            }]
            if let other = model.alternateInterface(for: agent, on: worktree?.path.machineID) {
                commands.append(PaletteCommand(
                    id: "new-\(agent.id)-\(other.rawValue)",
                    title: other == .acp ? String(localized: "New \(agent.displayName) Chat") : String(localized: "New \(agent.displayName) Terminal Session"),
                    symbol: agent.symbolName,
                    isAvailable: isAvailable,
                    // The File menu's wording, so either phrasing finds it.
                    alias: "New \(agent.displayName) Session in \(other.title)"
                ) {
                    if let worktreeID { model.newSession(in: worktreeID, agent: agent, interface: other) }
                })
            }
            return commands
        }

        // Flat entries rather than a submenu, so typing a preset's name finds the command.
        let presetSessions = model.presetsInMenuOrder.enumerated().map { index, entry in
            PaletteCommand(
                id: "new-preset-\(entry.preset.id.uuidString)",
                title: String(localized: "New \(entry.agent.displayName) Session: \(entry.preset.title)"),
                symbol: entry.agent.symbolName,
                shortcutHint: index < 9 ? "⌃⌘\(index + 1)" : nil,
                isAvailable: canStartSession && model.canStartSession(with: entry.agent, on: worktree?.path.machineID)
            ) {
                if let worktreeID { model.newSession(in: worktreeID, agent: entry.agent, preset: entry.preset) }
            }
        }

        let stayAwake = model.stayAwake
        let stayAwakeModes = StayAwake.Mode.allCases.map { mode in
            PaletteCommand(
                id: "stay-awake-\(mode.rawValue)",
                title: String(localized: "Stay Awake: \(mode.title)"),
                symbol: mode == .off ? "cup.and.saucer" : "cup.and.heat.waves.fill",
                isAvailable: stayAwake.mode != mode
            ) { stayAwake.mode = mode }
        }

        let island = window.selectedIsland
        let hasOtherIslands = model.workspace.islands.count > 1
        // Flat entries, like the presets, so typing the island's name finds the move.
        let projectMoves = model.workspace.islands.filter { $0.id != island?.id }.map { destination in
            PaletteCommand(
                id: "move-project-\(destination.id.uuidString)",
                title: String(localized: "Move Project to \(destination.name)"),
                symbol: destination.symbol,
                isAvailable: project != nil,
                alias: "Move to Island"
            ) {
                if let project { model.moveProject(project.id, to: destination.id) }
            }
        }
        // Every island, the window's own included: a second window on the same island is allowed.
        let islandWindows = model.workspace.islands.map { island in
            PaletteCommand(
                id: "open-island-window-\(island.id.uuidString)",
                title: String(localized: "Open \(island.name) in New Window"),
                symbol: island.symbol,
                refocusesTab: false
            ) { model.openNewWindow(on: island.id) }
        }
        let islandCommands = islandWindows + [
            PaletteCommand(id: "edit-island", title: String(localized: "Edit Island…"), symbol: "pencil", isAvailable: island != nil, refocusesTab: false) {
                if let island, actions.window.readyForSheet() { actions.window.islandBeingEdited = island }
            },
            // Refocuses the tab of the island that takes its place. A confirmation, asked only when an
            // agent is at work, is a sheet, which the refocus leaves alone.
            PaletteCommand(id: "archive-island", title: String(localized: "Archive Island"), symbol: "archivebox", isAvailable: island.map { model.canArchive($0) } ?? false) {
                if let island { model.requestArchive(of: island, in: actions.window) }
            },
            PaletteCommand(
                id: "delete-island",
                // The ellipsis promises a confirmation, which an empty island does not get.
                title: island?.projects.isEmpty == true ? String(localized: "Delete Island") : String(localized: "Delete Island…"),
                symbol: "trash",
                isAvailable: island != nil && hasOtherIslands,
                refocusesTab: false
            ) {
                if let island { actions.window.requestDeletion(of: island) }
            },
        ]
        let projectCommands = projectMoves + [
            PaletteCommand(id: "remove-project", title: String(localized: "Remove Project…"), symbol: "trash", isAvailable: project != nil, refocusesTab: false, alias: "Delete Project") {
                if let project, actions.window.readyForSheet() { actions.window.projectAwaitingRemoval = project }
            },
        ]

        let focusedRun = actions.focusedRun
        let runPause = focusedRun.flatMap { OrchestratorTab.pauseAction(for: $0.run) }
        let runCommands = [
            PaletteCommand(
                id: "new-orchestrator-run",
                title: String(localized: "New Orchestrator Run"),
                symbol: OrchestratorTab.symbolName,
                shortcutHint: "⌃⌘T",
                isAvailable: canStartSession && model.settings.orchestratorEnabled && model.canStartOrchestrator(on: model.machineID(ofWorktree: worktreeID))
            ) {
                if let worktreeID { model.newOrchestratorRun(in: worktreeID) }
            },
            PaletteCommand(
                id: "pause-run",
                title: runPause?.title ?? String(localized: "Pause Run"),
                symbol: runPause?.symbol ?? "pause",
                isAvailable: runPause != nil,
                alias: "Pause Run Resume Run"
            ) {
                if let focusedRun, let runPause { OrchestratorTab.perform(runPause, on: focusedRun) }
            },
        ]

        return newSessions + runCommands + [
            PaletteCommand(id: "add-project", title: String(localized: "Add Project…"), symbol: "folder.badge.plus", shortcutHint: "⇧⌘O", refocusesTab: false) { actions.addProject() },
            PaletteCommand(
                id: "add-remote-project", title: String(localized: "Add Remote Project…"), symbol: RemoteMachinesFeaturePreview.symbolName,
                isAvailable: model.settings.remoteMachinesEnabled, refocusesTab: false
            ) { actions.addRemoteProject() },
            PaletteCommand(id: "clone-repository", title: String(localized: "Clone Repository…"), symbol: "square.and.arrow.down.on.square", shortcutHint: "⌥⇧⌘O", refocusesTab: false) { actions.cloneRepository() },
            PaletteCommand(id: "new-island", title: String(localized: "New Island…"), symbol: "plus.square.on.square", refocusesTab: false) {
                if actions.window.readyForSheet() { actions.window.isCreatingIsland = true }
            },
            PaletteCommand(
                id: "toggle-inspector",
                title: actions.isInspectorShown ? String(localized: "Hide Inspector") : String(localized: "Show Inspector"),
                symbol: "sidebar.trailing",
                shortcutHint: "⌥⌘0",
                // The title names what it will do now; people still look for it by what it is.
                alias: "Toggle Inspector"
            ) { actions.toggleInspector() },
            PaletteCommand(id: "show-files", title: String(localized: "Show Files"), symbol: "folder", shortcutHint: "⌥⌘1") { actions.revealInspector(.files) },
            PaletteCommand(id: "show-changes", title: String(localized: "Show Changes"), symbol: "plus.forwardslash.minus", shortcutHint: "⌥⌘2") {
                actions.revealInspector(.changes)
            },
            PaletteCommand(
                id: "show-pull-request", title: String(localized: "Show Pull Request"), symbol: "arrow.triangle.pull", shortcutHint: "⌥⌘3",
                isAvailable: actions.hasPullRequestToShow
            ) {
                actions.showPullRequest()
            },
            PaletteCommand(
                id: "toggle-sidebar",
                title: actions.isSidebarCollapsed ? String(localized: "Show Sidebar") : String(localized: "Hide Sidebar"),
                symbol: "sidebar.leading",
                shortcutHint: "⌃⌘S"
            ) { actions.toggleSidebar() },
            PaletteCommand(
                id: "split-right",
                title: String(localized: "Split Right"),
                symbol: "rectangle.split.2x1",
                shortcutHint: "⌘\\",
                isAvailable: model.canSplit(worktree?.focusedPane, in: worktree?.id)
            ) {
                if let tab = actions.window.focusedTab { model.splitRight(tab: tab.id) }
            },
            PaletteCommand(
                id: "focus-next-pane",
                title: String(localized: "Focus Next Pane"),
                symbol: "arrow.right.square",
                shortcutHint: "⌘]",
                isAvailable: (worktree?.panes.count ?? 0) > 1,
                // Puts the keyboard into the pane itself, after the palette has let go of it.
                refocusesTab: false
            ) { actions.window.focusAdjacentPane(offset: 1) },
            PaletteCommand(
                id: "focus-previous-pane",
                title: String(localized: "Focus Previous Pane"),
                symbol: "arrow.left.square",
                shortcutHint: "⌘[",
                isAvailable: (worktree?.panes.count ?? 0) > 1,
                refocusesTab: false
            ) { actions.window.focusAdjacentPane(offset: -1) },
            PaletteCommand(id: "next-tab", title: String(localized: "Next Tab"), symbol: "chevron.right", shortcutHint: "⇧⌘]", isAvailable: actions.hasOtherTab) {
                actions.window.selectAdjacentTab(offset: 1)
            },
            PaletteCommand(id: "previous-tab", title: String(localized: "Previous Tab"), symbol: "chevron.left", shortcutHint: "⇧⌘[", isAvailable: actions.hasOtherTab) {
                actions.window.selectAdjacentTab(offset: -1)
            },
            PaletteCommand(id: "close-tab", title: String(localized: "Close Tab"), symbol: "xmark", shortcutHint: "⌘W", isAvailable: window.focusedTab != nil) {
                if let tab = actions.window.focusedTab { actions.window.close(tab: tab.id) }
            },
            PaletteCommand(id: "new-window", title: String(localized: "New Window"), symbol: "macwindow.badge.plus", shortcutHint: "⌘N", refocusesTab: false) {
                actions.newWindow()
            },
            PaletteCommand(id: "close-window", title: String(localized: "Close Window"), symbol: "xmark.rectangle", shortcutHint: "⇧⌘W", refocusesTab: false) {
                actions.closeWindow()
            },
            PaletteCommand(
                id: "reload-page", title: String(localized: "Reload Page"), symbol: "arrow.clockwise", shortcutHint: "⌘R",
                isAvailable: actions.focusedWebTab != nil
            ) {
                actions.reloadFocusedPage()
            },
            PaletteCommand(id: "zoom-in", title: String(localized: "Zoom In"), symbol: "plus.magnifyingglass", shortcutHint: "⌘+", isAvailable: actions.canZoom(.zoomIn)) {
                actions.zoom(.zoomIn)
            },
            PaletteCommand(id: "zoom-out", title: String(localized: "Zoom Out"), symbol: "minus.magnifyingglass", shortcutHint: "⌘-", isAvailable: actions.canZoom(.zoomOut)) {
                actions.zoom(.zoomOut)
            },
            PaletteCommand(
                id: "actual-size", title: String(localized: "Actual Size"), symbol: "1.magnifyingglass", shortcutHint: "⌘0",
                isAvailable: actions.canZoom(.actualSize), alias: "Reset Zoom"
            ) {
                actions.zoom(.actualSize)
            },
            PaletteCommand(
                id: "wrap-lines", title: LineWrapping.isOn ? String(localized: "Stop Wrapping Lines") : String(localized: "Wrap Lines"),
                symbol: "arrow.turn.down.left", isAvailable: actions.canWrapLines
            ) {
                LineWrapping.isOn.toggle()
            },
            PaletteCommand(id: "save", title: String(localized: "Save"), symbol: "square.and.arrow.down", shortcutHint: "⌘S", isAvailable: actions.unsavedFocusedFile != nil) {
                // Not `actions.save()`: that asks the first responder first, which is the palette's
                // own text field while this runs.
                if let url = actions.unsavedFocusedFile { try? model.documents.save(url) }
            },
            PaletteCommand(
                id: "save-all",
                title: String(localized: "Save All"),
                symbol: "square.and.arrow.down.on.square",
                shortcutHint: "⌥⌘S",
                isAvailable: !model.documents.dirtyURLs.isEmpty
            ) { Task { await model.saveAllDocumentsAndWait() } },
            PaletteCommand(
                id: "rename-session",
                title: String(localized: "Rename Session…"),
                symbol: "pencil",
                isAvailable: session != nil,
                refocusesTab: false
            ) { actions.renameFocusedSession() },
            PaletteCommand(id: "restart-session", title: String(localized: "Restart Session"), symbol: "arrow.clockwise", isAvailable: session != nil) {
                actions.restartFocusedSession()
            },
            PaletteCommand(
                id: "restart-session-fresh",
                title: String(localized: "Restart with a New Conversation"),
                symbol: "plus.bubble",
                isAvailable: session?.agentSessionID != nil
            ) { actions.restartFocusedSession(fresh: true) },
            PaletteCommand(
                id: "open-quickly",
                title: String(localized: "Open Quickly…"),
                symbol: "doc.text.magnifyingglass",
                shortcutHint: "⌘P",
                isAvailable: actions.canOpenQuickly,
                alias: "Open File Find File",
                opensMode: .openFile
            ) {},
            PaletteCommand(
                id: "conversation-history",
                title: String(localized: "History…"),
                symbol: "clock.arrow.circlepath",
                shortcutHint: "⌘Y",
                isAvailable: model.canShowHistory(in: window),
                // The menu item's old name, and what people look for when they want one back.
                alias: "Conversation History Past Sessions Resume",
                opensMode: .history
            ) {},
            PaletteCommand(
                id: "switch-interface",
                title: String(localized: "Switch to \(switchTarget.title)"),
                symbol: switchTarget.symbolName,
                shortcutHint: "⌃⌘C",
                isAvailable: actions.focusedSessionSwitchTarget != nil
            ) { actions.switchFocusedSessionInterface() },
            PaletteCommand(
                id: "find-in-conversation",
                title: String(localized: "Find in Conversation…"),
                symbol: "magnifyingglass",
                shortcutHint: "⌘F",
                isAvailable: actions.focusedChat?.canFind == true,
                refocusesTab: false
            ) { actions.findInChat() },
            PaletteCommand(
                id: "next-attention",
                title: String(localized: "Next Session Needing Attention"),
                symbol: "bell.badge",
                shortcutHint: "⇧⌘U",
                isAvailable: actions.hasSessionNeedingAttention
            ) { actions.window.selectNextNeedingAttention() },
            PaletteCommand(
                id: "needs-me-filter",
                title: window.needsMeFilterTitle,
                symbol: window.needsMeFilterSymbol,
                shortcutHint: "⌥⌘U"
            ) { actions.window.toggleNeedsMeFilter() },
            PaletteCommand(id: "mark-read", title: String(localized: "Mark as Read"), symbol: "envelope.open", isAvailable: actions.selectedWorktreeHasUnread) {
                actions.markSelectedWorktreeRead()
            },
            PaletteCommand(id: "run", title: String(localized: "Run"), symbol: "play", shortcutHint: actions.focusedWebTab == nil ? "⌘R" : nil, isAvailable: actions.worktreeForRun != nil) {
                actions.run()
            },
            PaletteCommand(
                id: "run-setup",
                title: String(localized: "Run Setup Script"),
                symbol: "wrench.and.screwdriver",
                isAvailable: actions.worktreeForSetup != nil
            ) { actions.runSetup() },
            PaletteCommand(
                id: "commit",
                title: String(localized: "Commit…"),
                symbol: "checkmark.circle",
                shortcutHint: "⌥⌘C",
                isAvailable: actions.canCommit,
                refocusesTab: false
            ) { actions.startCommit() },
            PaletteCommand(id: "pull", title: String(localized: "Pull"), symbol: "arrow.down", isAvailable: model.canSync(.pull, worktreeID)) { actions.sync(.pull) },
            PaletteCommand(
                id: "push",
                title: model.pushTitle(worktreeID),
                symbol: publishes ? "icloud.and.arrow.up" : "arrow.up",
                isAvailable: model.canSync(.push, worktreeID)
            ) { actions.sync(.push) },
            PaletteCommand(id: "fetch", title: String(localized: "Fetch"), symbol: "arrow.triangle.2.circlepath", isAvailable: model.canSync(.fetch, worktreeID)) { actions.sync(.fetch) },
            PaletteCommand(
                id: "open-in-editor",
                title: model.preferredEditor.map { String(localized: "Open in \($0.name)") } ?? String(localized: "Open in Editor"),
                symbol: "chevron.left.forwardslash.chevron.right",
                shortcutHint: "⇧⌘E",
                isAvailable: isLocal && model.preferredEditor != nil
            ) {
                if let worktree { model.openInEditor(worktree.path) }
            },
            PaletteCommand(
                id: "open-repository",
                title: remote.map { SidebarProjectHeader.openRepositoryTitle(on: $0.forge) } ?? "",
                symbol: "globe",
                isAvailable: remote?.webURL != nil
            ) {
                if let url = remote?.webURL { model.openWebLink(url, in: worktreeID) }
            },
            PaletteCommand(id: "show-in-finder", title: String(localized: "Show in Finder"), symbol: "folder", isAvailable: isLocal) {
                if let worktree { model.revealInFinder(worktree.path) }
            },
            PaletteCommand(id: "open-in-terminal", title: String(localized: "Open in Terminal"), symbol: "apple.terminal", isAvailable: isLocal) {
                if let worktree { model.openInTerminal(worktree.path) }
            },
            PaletteCommand(
                id: "copy-branch-name",
                title: String(localized: "Copy Branch Name"),
                symbol: "arrow.triangle.branch",
                isAvailable: worktree?.branch != nil
            ) {
                if let branch = worktree?.branch { model.copyToPasteboard(branch) }
            },
            PaletteCommand(
                id: "new-worktree",
                title: String(localized: "New Worktree"),
                symbol: "plus.square.dashed",
                shortcutHint: "⌥⌘N",
                isAvailable: actions.canStartWorktree
            ) { actions.startWorktree() },
            PaletteCommand(
                id: "add-worktree",
                title: String(localized: "Add Worktree…"),
                symbol: "plus",
                shortcutHint: "⇧⌘N",
                isAvailable: actions.projectForNewWorktree != nil,
                refocusesTab: false
            ) { actions.addWorktree() },
            PaletteCommand(
                id: "switch-branch",
                title: String(localized: "Switch Branch…"),
                symbol: "arrow.triangle.swap",
                shortcutHint: "⇧⌘B",
                isAvailable: actions.worktreeForBranchSwitch != nil,
                // What git calls it.
                alias: "Checkout Branch Check Out New Branch Create Branch",
                opensMode: .branches
            ) {},
            PaletteCommand(
                id: "rename-branch",
                title: String(localized: "Rename Branch…"),
                symbol: "pencil",
                isAvailable: actions.worktreeForBranchRename != nil,
                refocusesTab: false
            ) { actions.renameBranch() },
            // Refocuses the tab of the worktree selected next, as Remove does not since it always asks.
            // The confirmation archiving sometimes needs is a sheet, which the refocus leaves alone.
            PaletteCommand(
                id: "archive-worktree",
                title: actions.archiveWorktreesTitle,
                symbol: "archivebox",
                shortcutHint: "⌃⌘A",
                isAvailable: !actions.archivableWorktrees.isEmpty
            ) { actions.archiveSelectedWorktrees() },
            PaletteCommand(
                id: "remove-worktree",
                title: actions.removeWorktreesTitle,
                symbol: "trash",
                isAvailable: !actions.removableWorktrees.isEmpty,
                refocusesTab: false,
                alias: "Delete Worktree Trash"
            ) { actions.removeSelectedWorktree() },
            PaletteCommand(
                id: "show-archive",
                title: String(localized: "Show Archive…"),
                symbol: "archivebox",
                isAvailable: !model.archiveEntries.isEmpty,
                alias: "Archived Worktrees Islands Restore Unarchive",
                opensMode: .archive
            ) {},
            PaletteCommand(id: "project-settings", title: String(localized: "Project Settings…"), symbol: "gearshape", isAvailable: project != nil, refocusesTab: false) {
                if let project { actions.window.openProjectSettings(project.id) }
            },
        ] + projectCommands + islandCommands + stayAwakeModes + [
            PaletteCommand(id: "settings", title: String(localized: "Settings…"), symbol: "gearshape", shortcutHint: "⌘,", refocusesTab: false, alias: "Preferences") { actions.openSettings() },
            PaletteCommand(
                id: "check-for-updates",
                title: String(localized: "Check for Updates…"),
                symbol: "arrow.down.circle",
                isAvailable: Updater.isEnabled && actions.updater.canCheckForUpdates,
                refocusesTab: false
            ) { actions.updater.checkForUpdates() },
            PaletteCommand(id: "help", title: String(localized: "Archipel Help"), symbol: "questionmark.circle", refocusesTab: false) {
                NSWorkspace.shared.open(AppActions.helpURL)
            },
        ] + presetSessions
    }
}

/// One line in the palette, already matched and ready to draw.
struct PaletteRow: Identifiable {
    let id: String
    let symbol: String
    var title: String
    let titleMatches: Set<Int>
    var subtitle: String?
    let subtitleMatches: Set<Int>
    let activity: SessionActivity?
    let shortcutHint: String?
    var refocusesTab = true
    /// Everything the row shows but the shortcut, for VoiceOver.
    var spokenLabel: String {
        [title, activity?.statusDescription, subtitle, trailingText].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: ", ")
    }
    /// Quiet text at the trailing edge, such as when a conversation last changed.
    var trailingText: String? = nil
    var accessibilityIdentifier = "palette.row"
    /// The palette switches to this list instead of running `perform`.
    var opensMode: CommandPaletteModel.Mode? = nil
    /// What Option-Return does, and the name of where it goes for the key hint. Nil: the same as
    /// Return.
    var alternatePerform: (@MainActor () -> Void)? = nil
    var alternateTitle: String? = nil
    /// What Command-Delete does. Nil where nothing can be deleted.
    var delete: (@MainActor () -> Void)? = nil
    /// False for a row that is listed to say why it cannot be chosen. Drawn dimmed.
    var isEnabled = true
    /// The row's action takes a moment and the palette shows it running, so `perform` is called
    /// with the palette still up and closes it itself.
    var staysOpen = false
    /// The row's action is under way: its trailing text shimmers and the other rows are dimmed.
    var isWorking = false
    var help: String? = nil
    /// What an archived worktree comes back with, for the line under the list.
    var archiveContents: String? = nil
    var perform: @MainActor () -> Void
}

@Observable
final class CommandPaletteModel {
    enum Mode {
        case goTo
        case openFile
        /// The selected worktree's earlier conversations, of every agent that lists them.
        case history
        /// The branches a worktree can switch to, and the offer to create the one typed.
        case branches
        /// Archived worktrees and islands, to restore or delete.
        case archive
    }

    /// The one line under History's list.
    enum HistoryFooter: Equatable {
        /// The keys, with where Option-Return opens the selected conversation.
        case hint(alternate: String?)
        /// A deletion that Undo can still take back.
        case deleted(title: String)
        case deletionFailed(String)
        /// An agent's list could not be fetched; Try Again asks that agent again.
        case loadFailed(String, agentID: String)
        /// An agent's chat adapter, which lists its conversations, was never installed.
        case needsAdapter(agentName: String, agentID: String, isInstalling: Bool)
    }

    private(set) var isPresented = false
    /// How often the palette was opened. Reopened during its fade-out it keeps the same text field,
    /// which needs this to know that it should take the keyboard again.
    private(set) var presentationCount = 0
    private(set) var mode = Mode.goTo
    private(set) var query = ""
    private(set) var rows: [PaletteRow] = []
    private(set) var isLoadingFiles = false
    var selection = 0
    /// The lists History shows, in the agents' menu order.
    private(set) var historySources: [AppModel.HistorySource] = []
    /// Agents whose chat adapter History is installing.
    private(set) var installingAdapters: Set<String> = []

    @ObservationIgnored private weak var app: AppModel?
    /// The window the palette is drawn over, which owns it.
    @ObservationIgnored private weak var window: WindowModel?
    @ObservationIgnored private var commands: [PaletteCommand] = []
    @ObservationIgnored private var destinations: [WorkspaceDestinationEntry] = []
    /// Why the files of a worktree on another machine can't be listed.
    private(set) var filesFailure: String?
    @ObservationIgnored private var files: [String] = []
    @ObservationIgnored private var filesRoot: URL?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var rankTask: Task<Void, Never>?
    /// Bumped whenever results become stale, so a ranking that finishes late is dropped.
    @ObservationIgnored private var generation = 0
    /// Set while a file ranking is in flight, when `rows` still belong to an earlier query.
    @ObservationIgnored private var isRanking = false
    @ObservationIgnored private var activatesWhenRanked = false
    /// Arrow presses made while a ranking is in flight. They move through rows of the previous
    /// query, so they are played again on the new rows once those arrive.
    @ObservationIgnored private var movesWhileRanking = 0
    @ObservationIgnored private weak var previousResponder: NSResponder?
    @ObservationIgnored private var historyWorktreeID: Worktree.ID?
    /// Bumped whenever History's rows are rebuilt or History closes, so only the latest
    /// observation of its lists rebuilds them.
    @ObservationIgnored private var historyGeneration = 0
    /// Bumped with the rows when a deletion took one of them away or its undo brought it back, the
    /// changes of History's rows that are animated.
    private(set) var historyRowMoves = 0
    /// The deletion that was pending when the rows were last built.
    @ObservationIgnored private var builtDeletion: ChatHistory.PendingDeletion?

    /// The branch list has not heard from git yet and shows what was known before.
    private(set) var isLoadingBranches = false
    /// Why there is no branch list, shown in its place.
    private(set) var branchLoadFailure: String?
    /// The branch a switch is under way to. The list stays up until git is done.
    private(set) var switchingToBranch: String?
    /// Why git refused the last switch, shown under the list until the query changes.
    private(set) var branchSwitchFailure: BranchSwitchRefusal?
    /// The worktree the branch list switches. Not always the selected one: the sidebar's menu
    /// asks for the row it was opened on.
    @ObservationIgnored private var branchWorktreeID: Worktree.ID?
    @ObservationIgnored private var requestedBranchWorktreeID: Worktree.ID?
    @ObservationIgnored private var branches = BranchList()
    /// The last list git gave for each worktree. Shown while git is asked again, so that reopening
    /// the list does not shrink it to one row for a moment.
    @ObservationIgnored private var knownBranches: [Worktree.ID: BranchList] = [:]
    /// What each of `rows` stands for, in the same order.
    @ObservationIgnored private var branchSuggestions: [BranchSuggestion] = []
    /// The typed name git rejected as a branch name.
    @ObservationIgnored private var invalidBranchName: String?
    @ObservationIgnored private var branchLoadTask: Task<Void, Never>?
    @ObservationIgnored private var branchNameTask: Task<Void, Never>?
    /// Bumped whenever the branch list opens or closes, so a load or a switch that finishes
    /// after that leaves the palette alone.
    @ObservationIgnored private var branchGeneration = 0

    /// The name of the archived worktree a restore is under way for. The list stays up until git
    /// is done.
    private(set) var restoringArchiveName: String?
    @ObservationIgnored private var restoringArchiveID: Worktree.ID?
    /// Bumped whenever the archive list opens or closes, so a restore that finishes after that
    /// reports its outcome instead of touching the palette.
    @ObservationIgnored private var archiveGeneration = 0
    /// Bumped whenever the archive's rows are rebuilt or the list closes, so only the latest
    /// observation of the archive rebuilds them.
    @ObservationIgnored private var archiveRowsGeneration = 0

    private static let destinationLimit = 200
    nonisolated private static let fileLimit = 60
    nonisolated private static let chunkSize = 5_000
    nonisolated private static let maxEnumeratedFiles = 20_000

    // MARK: Presenting

    /// `worktree` is the one the branch list is for; without it that is the window's open one.
    func present(_ mode: Mode, in window: WindowModel, commands: [PaletteCommand], worktree: Worktree.ID? = nil) {
        let app = window.app
        self.window = window
        requestedBranchWorktreeID = worktree
        if isPresented {
            if self.mode == mode {
                dismiss()
                return
            }
        } else {
            // Nothing to list without a worktree; the menu item is disabled then.
            if mode == .history, window.openWorktree == nil { return }
            if mode == .branches, worktree == nil, window.openWorktree == nil { return }
            previousResponder = NSApp.keyWindow?.firstResponder
            presentationCount += 1
        }
        show(mode, app: app, commands: commands.filter(\.isAvailable))
    }

    /// Fills the palette for `mode`, whether it was closed or showing another list.
    private func show(_ mode: Mode, app: AppModel, commands: [PaletteCommand]) {
        if self.mode == .history { leaveHistory() }
        if self.mode == .branches { leaveBranches() }
        if self.mode == .archive { leaveArchive() }
        self.app = app
        self.commands = commands
        destinations = app.workspace.destinationEntries(runTitle: app.runTitle)
        self.mode = mode
        query = ""
        selection = 0
        rows = []
        files = []
        filesRoot = nil
        filesFailure = nil
        loadTask?.cancel()
        isLoadingFiles = false
        isPresented = true
        if mode == .openFile { loadFiles(for: app) }
        if mode == .history { enterHistory(app: app) }
        if mode == .branches { enterBranches(app: app) }
        requestedBranchWorktreeID = nil
        refresh()
    }

    func dismiss(restoringFocus: Bool = true) {
        guard isPresented else { return }
        isPresented = false
        if mode == .history { leaveHistory() }
        if mode == .branches { leaveBranches() }
        if mode == .archive { leaveArchive() }
        loadTask?.cancel()
        rankTask?.cancel()
        generation += 1
        isRanking = false
        activatesWhenRanked = false
        movesWhileRanking = 0
        // Keep the rows until the next present. The panel is still fading out at this point and an
        // empty list would flash "No results".
        files = []
        destinations = []
        if restoringFocus { restoreFocus() }
    }

    func activate(_ index: Int, alternate: Bool = false) {
        // A switch or a restore cannot be taken back halfway, and a second one would only run into it.
        guard rows.indices.contains(index), switchingToBranch == nil, restoringArchiveName == nil else { return }
        let row = rows[index]
        guard row.isEnabled else { return NSSound.beep() }
        if row.staysOpen { return row.perform() }
        if let mode = row.opensMode, let app {
            // The field stays where it is, and so does what had the keyboard before the palette.
            show(mode, app: app, commands: commands)
            return
        }
        // Dismiss first so the action sees a window without the palette's text field in it.
        dismiss(restoringFocus: false)
        if alternate, let perform = row.alternatePerform { perform() } else { row.perform() }
        if row.refocusesTab { focusFocusedSession() }
    }

    /// Option-Return.
    func activateAlternate() {
        activate(selection, alternate: true)
    }

    func activateSelection() {
        // Return right after typing must open a hit of the query in the field, not of the previous one.
        if isRanking {
            activatesWhenRanked = true
            return
        }
        activate(selection)
    }

    func move(_ delta: Int) {
        if isRanking { movesWhileRanking += delta }
        guard !rows.isEmpty else { return }
        selection = (selection + delta + rows.count) % rows.count
    }

    func setQuery(_ text: String) {
        guard text != query else { return }
        query = text
        branchSwitchFailure = nil
        refresh()
    }

    // MARK: Focus

    /// The palette's text field takes first responder, so closing it without navigating has to hand the keyboard
    /// back, or a terminal that had it would stay deaf until clicked.
    private func restoreFocus() {
        let previous = previousResponder
        Task { @MainActor [weak self] in
            guard let self, !isPresented, let window = NSApp.keyWindow else { return }
            if let view = previous as? NSView, view.window === window {
                window.makeFirstResponder(view)
            } else {
                focusFocusedSession()
            }
        }
    }

    private func focusFocusedSession() {
        window?.focusFocusedTab()
    }

    // MARK: Ranking

    private func refresh() {
        rankTask?.cancel()
        generation += 1
        isRanking = false
        activatesWhenRanked = false
        movesWhileRanking = 0
        if mode == .history {
            // Back to the top match, which is what Return should open after typing.
            rebuildHistoryRows(keepingSelection: false)
            return
        }
        if mode == .branches {
            rebuildBranchRows(keepingSelection: false)
            checkBranchName()
            return
        }
        if mode == .archive {
            rebuildArchiveRows(keepingSelection: false)
            return
        }
        let restrictsToCommands = query.hasPrefix(">")
        let text = restrictsToCommands ? String(query.dropFirst()) : query

        if restrictsToCommands {
            rows = commandRows(matching: text, limit: 50)
            selection = 0
        } else if mode == .goTo {
            rows = goToRows(matching: text)
            selection = 0
        } else {
            rankFiles(matching: text)
        }
    }

    private func commandRows(matching text: String, limit: Int) -> [PaletteRow] {
        FuzzyMatcher.rank(commands, query: text, limit: limit, key: \.searchKey).map { command, match in
            row(for: command, matches: match)
        }
    }

    private func goToRows(matching text: String) -> [PaletteRow] {
        guard let app else { return [] }
        let isEmpty = text.allSatisfy(\.isWhitespace)

        if isEmpty {
            var attention: [PaletteRow] = []
            var rest: [PaletteRow] = []
            for entry in destinations.prefix(Self.destinationLimit) {
                let row = row(for: entry, matches: nil, app: app)
                switch entry.destination {
                case .session(let id) where app.activity(for: id).attention == .needsUser, .run(let id) where app.activity(for: id).attention == .needsUser:
                    attention.append(row)
                default:
                    rest.append(row)
                }
            }
            return attention + rest + commands.map { row(for: $0, matches: nil) }
        }

        // The subtitle rides along at the end of the key, so it matches too, but the title's start and boundary
        // bonuses make a title hit outrank a context-only hit.
        let ranked = FuzzyMatcher.rank(destinations, query: text, limit: Self.destinationLimit) { $0.title + " " + $0.subtitle }
        let rankedCommands = FuzzyMatcher.rank(commands, query: text, limit: 20, key: \.searchKey)

        var merged: [(score: Int, row: PaletteRow)] = []
        for (entry, match) in ranked { merged.append((match.score, row(for: entry, matches: match, app: app))) }
        for (command, match) in rankedCommands { merged.append((match.score, row(for: command, matches: match))) }
        // Swift's sort is not guaranteed stable, so equal scores fall back to the order they were appended in.
        let order = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($1.row.id, $0) })
        merged.sort { $0.score != $1.score ? $0.score > $1.score : order[$0.row.id]! < order[$1.row.id]! }
        return merged.map(\.row)
    }

    private func row(for command: PaletteCommand, matches match: FuzzyMatch?) -> PaletteRow {
        PaletteRow(
            id: "command:\(command.id)",
            symbol: command.symbol,
            title: command.title,
            // A hit in the alias has nothing in the title to highlight.
            titleMatches: Set((match?.positions ?? []).filter { $0 < command.title.count }),
            subtitle: nil,
            subtitleMatches: [],
            activity: nil,
            shortcutHint: command.shortcutHint,
            refocusesTab: command.refocusesTab,
            opensMode: command.opensMode,
            perform: command.perform
        )
    }

    private func row(for entry: WorkspaceDestinationEntry, matches match: FuzzyMatch?, app: AppModel) -> PaletteRow {
        let titleCount = entry.title.count
        let positions = match?.positions ?? []
        let titleMatches = Set(positions.filter { $0 < titleCount })
        // The key was "title subtitle", so subtitle offsets are shifted by the title and the joining space.
        let subtitleMatches = Set(positions.filter { $0 > titleCount }.map { $0 - titleCount - 1 })

        let id: String
        let symbol: String
        var activity: SessionActivity?
        let perform: @MainActor () -> Void
        switch entry.destination {
        case .island(let islandID):
            id = "island:\(islandID)"
            symbol = app.workspace.island(id: islandID)?.symbol ?? "square.stack.3d.up"
            perform = { [weak self] in self?.window?.select(island: islandID) }
        case .worktree(let worktreeID):
            id = "worktree:\(worktreeID)"
            symbol = "arrow.triangle.branch"
            activity = app.workspace.worktree(id: worktreeID).flatMap { app.activity(for: $0) }
            perform = { [weak self] in self?.window?.select(worktree: worktreeID) }
        case .session(let sessionID):
            id = "session:\(sessionID)"
            symbol = (app.effectiveAgent(for: sessionID)?.adapter ?? ShellAdapter()).symbolName
            activity = app.activity(for: sessionID)
            perform = { [weak self] in self?.window?.select(session: sessionID) }
        case .run(let runID):
            id = "run:\(runID)"
            symbol = OrchestratorTab.symbolName
            activity = app.activity(for: runID)
            // Finds the tab of a run as well.
            perform = { [weak self] in self?.window?.select(session: runID) }
        }
        return PaletteRow(
            id: id,
            symbol: symbol,
            title: entry.title,
            titleMatches: titleMatches,
            subtitle: entry.subtitle,
            subtitleMatches: subtitleMatches,
            activity: activity,
            shortcutHint: nil,
            perform: perform
        )
    }

    // MARK: History

    private func enterHistory(app: AppModel) {
        guard let worktreeID = window?.openWorktree?.id else { return }
        historyWorktreeID = worktreeID
        // Also tells each list which conversations a tab holds now, for the "Open" marks.
        historySources = app.historySources(in: worktreeID)
        app.refreshHistory(in: worktreeID, trigger: .panel)
    }

    /// Sends what is waiting out its undo window, as closing the list always has, and stops
    /// following the lists.
    private func leaveHistory() {
        historyGeneration += 1
        for source in historySources {
            source.model.commitPendingDeletion()
            source.model.dismissDeletionError()
        }
        historySources = []
        historyWorktreeID = nil
    }

    /// The rows for the query, rebuilt again whenever a list they come from changes: lists
    /// arrive one agent at a time while the panel is open, and deletions come and go.
    private func rebuildHistoryRows(keepingSelection: Bool) {
        guard isPresented, mode == .history else { return }
        let selectedID = rows.indices.contains(selection) ? rows[selection].id : nil
        let previous = selection
        historyGeneration += 1
        let current = historyGeneration
        let text = query
        let previousIDs = rows.map(\.id)
        rows = withObservationTracking {
            historyRows(matching: text)
        } onChange: { [weak self] in
            // Called before the change is made, so the rows are built once it is.
            Task { @MainActor [weak self] in
                guard let self, self.historyGeneration == current else { return }
                self.rebuildHistoryRows(keepingSelection: true)
            }
        }
        if keepingSelection, let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            selection = index
        } else if keepingSelection {
            // A deleted row's place goes to the one that moves up into it.
            selection = rows.isEmpty ? 0 : min(previous, rows.count - 1)
        } else {
            selection = 0
        }
        let deletion = pendingDeletion
        if keepingSelection, deletion != builtDeletion, rows.map(\.id).difference(from: previousIDs).count == 1 { historyRowMoves += 1 }
        builtDeletion = deletion
        loadMoreWhileSearching()
    }

    /// Only the loaded pages are searched, so a match further back would otherwise never show.
    private func loadMoreWhileSearching() {
        guard let app, let worktree = historyWorktreeID.flatMap({ app.workspace.worktree(id: $0) }) else { return }
        for source in historySources where source.model.shouldLoadMore(forQuery: query) {
            app.loadMoreHistory(for: source.key, in: worktree)
        }
    }

    /// What History's list ends with when it is not all there is.
    enum HistoryRest: Equatable {
        /// Fetched once the end of the list is on screen.
        case more
        /// Only a chat of the agent can fetch it.
        case cut(agentName: String)
    }

    var historyRest: HistoryRest? {
        if historySources.contains(where: { $0.model.hasMore && !$0.model.hasFailed }) { return .more }
        return historySources.first { $0.model.isCut }.map { .cut(agentName: $0.agent.displayName) }
    }

    var isLoadingMoreHistory: Bool {
        historySources.contains { $0.model.hasMore && $0.model.phase == .loading }
    }

    func loadMoreHistory() {
        guard let app, let worktree = historyWorktreeID.flatMap({ app.workspace.worktree(id: $0) }) else { return }
        for source in historySources where source.model.hasMore && !source.model.hasFailed {
            app.loadMoreHistory(for: source.key, in: worktree)
        }
    }

    private func historyRows(matching text: String) -> [PaletteRow] {
        guard let app, let worktreeID = historyWorktreeID else { return [] }
        let lists = historySources.map { source in
            source.model.entries(current: nil).map { (source: source, entry: $0) }
        }
        let merged = HistoryMerge.merge(lists) { $0.entry.updatedAt }
        if text.allSatisfy(\.isWhitespace) {
            return merged.map { historyRow(for: $0.entry, from: $0.source, matches: [], app: app, worktreeID: worktreeID) }
        }
        // An untitled conversation has only a placeholder to match, which says nothing about it.
        let titled = merged.filter(\.entry.hasTitle)
        return FuzzyMatcher.rank(titled, query: text, limit: titled.count) { $0.entry.title }.map { item, match in
            historyRow(for: item.entry, from: item.source, matches: Set(match.positions), app: app, worktreeID: worktreeID)
        }
    }

    private func historyRow(
        for entry: ChatHistory.Entry, from source: AppModel.HistorySource, matches: Set<Int>, app: AppModel, worktreeID: Worktree.ID
    ) -> PaletteRow {
        let agent = source.agent
        let model = source.model
        let machine = app.machineID(ofWorktree: worktreeID)
        let interfaces = app.historyInterfaces(for: entry.id, agent: agent, keptHere: app.keepsClaudeHere(agent, on: machine))
        let preferred = app.defaultInterface(for: agent, on: machine)
        // Return opens where the agent usually runs, or the one place this conversation can.
        let primary = interfaces.contains(preferred) ? preferred : interfaces.first
        let alternate: SessionInterface? = !entry.isOpen && primary == preferred && interfaces.contains(preferred.other) ? preferred.other : nil
        // The id, not the window: the palette owns these rows and the window owns the palette.
        let windowID = window?.id
        var openAlternate: (@MainActor () -> Void)?
        if let alternate {
            openAlternate = { app.openConversation(entry, agent: agent, in: worktreeID, interface: alternate, window: windowID) }
        }
        var delete: (@MainActor () -> Void)?
        if model.canDelete, !entry.isOpen {
            delete = { [weak self] in model.delete(entry.id, among: self?.historySources.map(\.model) ?? []) }
        }
        return PaletteRow(
            id: "history:\(agent.id):\(entry.id)",
            symbol: agent.symbolName,
            title: entry.title,
            titleMatches: matches,
            subtitle: agent.displayName,
            subtitleMatches: [],
            activity: nil,
            shortcutHint: nil,
            trailingText: entry.isInRun ? String(localized: "In a run") : entry.isOpen ? String(localized: "Open") : HistoryTime.text(for: entry.updatedAt),
            accessibilityIdentifier: "palette.history.row.\(entry.id)",
            alternatePerform: openAlternate,
            alternateTitle: alternate?.title,
            delete: delete
        ) {
            // A conversation open in a tab only needs its tab selected, whatever it runs in.
            guard entry.isOpen || primary != nil else { return NSSound.beep() }
            app.openConversation(entry, agent: agent, in: worktreeID, interface: primary, window: windowID)
        }
    }

    /// Command-Delete. Nothing at all for a row that cannot go: no deletion, and no beep either.
    func deleteSelection() {
        guard mode == .history || mode == .archive, rows.indices.contains(selection), let delete = rows[selection].delete else { return }
        delete()
        if mode == .history, let title = pendingDeletion?.title { Self.announce(String(localized: "Deleted \(title)")) }
    }

    /// The deletion Undo would take back, of whichever list holds it.
    var pendingDeletion: ChatHistory.PendingDeletion? {
        historySources.lazy.compactMap(\.model.pendingDeletion).first
    }

    /// Command-Z or the Undo link while a deletion waits.
    func undoDeletion() {
        for source in historySources {
            guard let pending = source.model.pendingDeletion else { continue }
            source.model.undoDelete()
            Self.announce(String(localized: "Restored \(pending.title)"))
            return
        }
    }

    func retryHistory(agentID: String) {
        guard let app, let worktree = historyWorktreeID.flatMap({ app.workspace.worktree(id: $0) }),
              let source = historySources.first(where: { $0.agent.id == agentID })
        else { return }
        app.refreshHistory(for: source.key, in: worktree, trigger: .retry)
    }

    /// Only ever on the user's click: History downloads nothing by itself.
    func installAdapter(agentID: String) {
        guard let app, let worktreeID = historyWorktreeID, !installingAdapters.contains(agentID),
              let source = historySources.first(where: { $0.agent.id == agentID })
        else { return }
        installingAdapters.insert(agentID)
        Task { [weak self] in
            await app.installHistoryAdapter(for: source.key, in: worktreeID)
            self?.installingAdapters.remove(agentID)
        }
    }

    var historyFooter: HistoryFooter {
        for source in historySources {
            if let pending = source.model.pendingDeletion { return .deleted(title: pending.title) }
        }
        for source in historySources {
            if let error = source.model.deletionError { return .deletionFailed(error) }
        }
        for source in historySources {
            if case let .failed(message) = source.model.phase { return .loadFailed(message, agentID: source.agent.id) }
        }
        for source in historySources where source.model.needsAdapter || installingAdapters.contains(source.agent.id) {
            return .needsAdapter(
                agentName: source.agent.displayName, agentID: source.agent.id,
                isInstalling: installingAdapters.contains(source.agent.id)
            )
        }
        let selected = rows.indices.contains(selection) ? rows[selection] : nil
        return .hint(alternate: selected?.alternateTitle)
    }

    /// Some list is still on its way, so an empty one may not stay empty.
    var isLoadingHistory: Bool {
        // A list that just arrived is in its model a moment before it is in the rows, and saying
        // "none" for that moment would flash by under the rows as they come in.
        if rows.isEmpty, query.allSatisfy(\.isWhitespace),
           historySources.contains(where: { !$0.model.entries(current: nil).isEmpty }) { return true }
        return historySources.contains { source in
            let model = source.model
            guard model.isSupported else { return false }
            if model.phase == .loading || installingAdapters.contains(source.agent.id) { return true }
            if case .failed = model.phase { return false }
            return !model.hasLoaded || model.shouldLoadMore(forQuery: query)
        }
    }

    /// Rows are not focusable, so VoiceOver hears about what changed under the keyboard this way.
    static func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    #if DEBUG
    /// History over lists filled in by hand, for previews, which have no agent to ask.
    func previewHistory(_ lists: [(agent: any AgentAdapter, model: ChatHistory)], in window: WindowModel, query: String = "") {
        app = window.app
        self.window = window
        mode = .history
        isPresented = true
        historyWorktreeID = window.openWorktree?.id
        historySources = lists.map {
            AppModel.HistorySource(agent: $0.agent, key: ChatHistories.Key(agentID: $0.agent.id, path: "/"), model: $0.model)
        }
        self.query = query
        rebuildHistoryRows(keepingSelection: false)
    }
    #endif

    // MARK: Branches

    private func enterBranches(app: AppModel) {
        guard let id = requestedBranchWorktreeID ?? window?.openWorktree?.id,
              let worktree = app.workspace.worktree(id: id), let project = app.workspace.project(containingWorktree: id)
        else { return }
        branchWorktreeID = id
        // The branch the sidebar shows is there at once, so the list does not open empty. After
        // a switch it is also newer than the remembered list.
        branches = knownBranches[id] ?? BranchList()
        branches.current = worktree.branch
        isLoadingBranches = true
        let generation = branchGeneration
        let git = app.git
        branchLoadTask = Task { [weak self] in
            var loaded = BranchList()
            var failure: String?
            // Without git even asking would bring up the system's install dialog.
            if !app.isGitAvailable {
                failure = AppModel.gitMissingMessage
            } else {
                do {
                    if try await git.checkIsRepository(worktree.path) {
                        loaded = try await BranchList.load(for: worktree, in: project, git: git)
                    } else {
                        failure = String(localized: "\(worktree.path.lastPathComponent) isn't a git repository, so it has no branches.")
                    }
                } catch {
                    failure = error.localizedDescription
                }
            }
            guard let self, branchGeneration == generation else { return }
            branches = loaded
            knownBranches[id] = failure == nil ? loaded : nil
            branchLoadFailure = failure
            isLoadingBranches = false
            rebuildBranchRows(keepingSelection: true)
            checkBranchName()
        }
    }

    private func leaveBranches() {
        branchGeneration += 1
        branchLoadTask?.cancel()
        branchNameTask?.cancel()
        branchWorktreeID = nil
        branchSuggestions = []
        invalidBranchName = nil
        isLoadingBranches = false
        branchLoadFailure = nil
        switchingToBranch = nil
        branchSwitchFailure = nil
    }

    /// What typing would create. Nil until git has answered: the name may belong to a branch that
    /// just isn't listed yet.
    private var branchNameToCreate: String? {
        guard let app, !isLoadingBranches, branchLoadFailure == nil else { return nil }
        return branches.createName(app.newBranchName(fromTyped: query), typed: query)
    }

    private func rebuildBranchRows(keepingSelection: Bool) {
        guard isPresented, mode == .branches else { return }
        let selectedID = rows.indices.contains(selection) ? rows[selection].id : nil
        guard let app, let id = branchWorktreeID, branchLoadFailure == nil else {
            branchSuggestions = []
            rows = []
            selection = 0
            return
        }
        let project = app.workspace.project(containingWorktree: id)
        branchSuggestions = branches.suggestions(
            matching: query, createName: branchNameToCreate, baseBranch: project?.baseBranch ?? branches.current ?? "HEAD"
        ) { path in
            project?.worktrees.first { $0.path.standardizedFileURL.path == path.standardizedFileURL.path }
        }
        rows = branchSuggestions.map { branchRow(for: $0, app: app) }
        selection = keepingSelection ? selectedID.flatMap { id in rows.firstIndex { $0.id == id } } ?? 0 : 0
    }

    private func branchRow(for suggestion: BranchSuggestion, app: AppModel) -> PaletteRow {
        var row = PaletteRow(
            id: "branch:\(suggestion.id)",
            symbol: suggestion.symbol,
            title: suggestion.title,
            titleMatches: Set(suggestion.matches),
            subtitle: nil,
            subtitleMatches: [],
            activity: nil,
            shortcutHint: nil,
            help: suggestion.help,
            perform: {}
        )
        switch suggestion.kind {
        case .current:
            // Return on it closes the palette: that branch is where the worktree already is.
            row.trailingText = String(localized: "Current")
        case .local, .remote:
            row.staysOpen = true
            row.perform = { [weak self] in self?.switchBranch(to: suggestion) }
        case .elsewhere(let worktreeID):
            row.trailingText = suggestion.detail
            row.isEnabled = worktreeID != nil
            if let worktreeID { row.perform = { [weak self] in self?.window?.select(worktree: worktreeID) } }
        case .create:
            let isInvalid = invalidBranchName == suggestion.title
            row.title = String(localized: "Create Branch \u{201C}\(suggestion.title)\u{201D}")
            row.subtitle = isInvalid ? String(localized: "Not a valid branch name") : suggestion.detail
            row.isEnabled = !isInvalid
            row.staysOpen = true
            row.perform = { [weak self] in self?.switchBranch(to: suggestion) }
        }
        return row
    }

    /// Asks git whether the typed name is a valid branch name, once per pause in typing. Until
    /// it answers the name counts as fine; a Return that comes sooner is refused by git itself.
    private func checkBranchName() {
        branchNameTask?.cancel()
        guard let app, let name = branchNameToCreate,
              let project = branchWorktreeID.flatMap({ app.workspace.project(containingWorktree: $0) })
        else { return }
        let generation = branchGeneration
        let git = app.git
        branchNameTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let isValid = await git.isValidBranchName(name, in: project.folderURL)
            guard !Task.isCancelled, let self, branchGeneration == generation else { return }
            let invalid = isValid ? nil : name
            guard invalid != invalidBranchName else { return }
            invalidBranchName = invalid
            rebuildBranchRows(keepingSelection: true)
        }
    }

    private func switchBranch(to suggestion: BranchSuggestion) {
        guard let app, let window, let id = branchWorktreeID, switchingToBranch == nil else { return }
        let target: GitSwitchTarget
        switch suggestion.kind {
        case .local: target = .local(suggestion.title)
        case .remote: target = .remote(suggestion.title)
        case .create: target = .new(suggestion.title, base: app.workspace.project(containingWorktree: id)?.baseBranch)
        case .current, .elsewhere: return
        }
        switchingToBranch = suggestion.title
        let generation = branchGeneration
        branchSwitchFailure = nil
        Task { [weak self] in
            // Not tied to the palette: a checkout that has started runs to its end.
            let outcome = await app.attemptBranchSwitch(of: id, to: target, askingIn: window)
            guard let self, branchGeneration == generation else {
                // The list was closed meanwhile, so an alert is the only place left to say it.
                if case .refused(let message) = outcome { app.reportBranchSwitchRefusal(message) }
                return
            }
            switch outcome {
            case .switched: dismiss()
            // The question has the keyboard now.
            case .awaitingRelease: dismiss(restoringFocus: false)
            case .cancelled: switchingToBranch = nil
            case .refused(let message):
                // The list stays, so another branch is one keystroke away.
                switchingToBranch = nil
                let refusal = BranchSwitchRefusal(branch: suggestion.title, message: message)
                branchSwitchFailure = refusal
                Self.announce(refusal.spokenSummary)
            }
        }
    }

    /// The line under the branch list: what Return does to the selected row, and what the user
    /// should know before a switch.
    var branchFooter: String {
        if let switchingToBranch { return String(localized: "Switching to \(switchingToBranch)…") }
        var parts: [String] = []
        if rows.indices.contains(selection), branchSuggestions.indices.contains(selection) {
            switch branchSuggestions[selection].kind {
            // Return does nothing here, so the hint points at the arrow keys instead.
            case .current: parts.append(String(localized: "↑ ↓ to choose"))
            case .local, .remote: parts.append(String(localized: "↩ to switch"))
            case .create: if rows[selection].isEnabled { parts.append(String(localized: "↩ to create and switch")) }
            case .elsewhere(.some): parts.append(String(localized: "↩ to go to its worktree"))
            case .elsewhere(nil): parts.append(String(localized: "In a worktree that isn't in the sidebar"))
            }
        }
        if query.allSatisfy(\.isWhitespace), branchLoadFailure == nil {
            parts.append(String(localized: "type a new name to create a branch"))
        }
        guard let app, let id = branchWorktreeID else { return parts.joined(separator: "  ·  ") }
        // A switch takes uncommitted work along and changes files under a running agent, and
        // neither should come as a surprise.
        let changed = app.gitState(for: id)?.summary?.changedFiles ?? 0
        if changed > 0 {
            parts.append(changed == 1 ? String(localized: "1 uncommitted change comes along") : String(localized: "\(changed) uncommitted changes come along"))
        }
        let work = app.workspace.worktree(id: id).map(app.ongoingWork(in:)) ?? OngoingWork()
        if work.agents > 0 {
            parts.append(work.agents == 1 ? String(localized: "an agent is working here") : String(localized: "\(work.agents) agents are working here"))
        }
        if work.restingRuns > 0 { parts.append(String(localized: "an unfinished run works on this branch")) }
        if !work.commands.isEmpty {
            let names = work.commands.formatted(.list(type: .and))
            parts.append(work.commands.count == 1 ? String(localized: "\(names) is running here") : String(localized: "\(names) are running here"))
        }
        if work.unseen > 0 { parts.append(String(localized: "an agent may still be working here")) }
        return parts.joined(separator: "  ·  ")
    }

    /// The folder of the worktree the branch list is for, only when that is not the window's open
    /// one. The display name would be the branch being left.
    var branchWorktreeName: String? {
        guard let app, let id = branchWorktreeID, id != window?.openWorktree?.id else { return nil }
        return app.workspace.worktree(id: id)?.path.lastPathComponent
    }

    #if DEBUG
    /// The branch list filled in by hand, for previews, which have no repository to ask.
    func previewBranches(_ list: BranchList, in window: WindowModel, query: String = "", switchingTo: String? = nil, failure: String? = nil) {
        app = window.app
        self.window = window
        mode = .branches
        isPresented = true
        branchWorktreeID = window.openWorktree?.id
        branches = list
        self.query = query
        rebuildBranchRows(keepingSelection: false)
        switchingToBranch = switchingTo
        branchSwitchFailure = failure.map { BranchSwitchRefusal(branch: query, message: $0) }
    }
    #endif

    // MARK: Archive

    private func leaveArchive() {
        archiveGeneration += 1
        archiveRowsGeneration += 1
        restoringArchiveName = nil
        restoringArchiveID = nil
    }

    /// The rows for the query, rebuilt whenever the archive changes while the list is open: a
    /// worktree archived or restored elsewhere, or one that finished arriving.
    private func rebuildArchiveRows(keepingSelection: Bool) {
        guard isPresented, mode == .archive else { return }
        let selectedID = rows.indices.contains(selection) ? rows[selection].id : nil
        let previous = selection
        archiveRowsGeneration += 1
        let current = archiveRowsGeneration
        let text = query
        rows = withObservationTracking {
            archiveRows(matching: text)
        } onChange: { [weak self] in
            // Called before the change is made, so the rows are built once it is.
            Task { @MainActor [weak self] in
                guard let self, self.archiveRowsGeneration == current else { return }
                // The row being restored has left the archive, and the list is about to close on it.
                // Without it the selection would jump to a neighbour while the panel fades.
                if let id = self.restoringArchiveID, self.app?.workspace.archivedWorktree(id: id) == nil { return }
                self.rebuildArchiveRows(keepingSelection: true)
            }
        }
        if keepingSelection, let selectedID, let index = rows.firstIndex(where: { $0.id == selectedID }) {
            selection = index
        } else if keepingSelection {
            // The selected row is gone, so select whichever row took its place.
            selection = rows.isEmpty ? 0 : min(previous, rows.count - 1)
        } else {
            selection = 0
        }
    }

    private func archiveRows(matching text: String) -> [PaletteRow] {
        guard let app else { return [] }
        let entries = app.archiveEntries
        if text.allSatisfy(\.isWhitespace) {
            return entries.map { archiveRow(for: $0, matches: nil, app: app) }
        }
        // The key ends with the project name, as in Go to, so typing a project finds its worktrees
        // and a match in the worktree's own name still ranks first.
        return FuzzyMatcher.rank(entries, query: text, limit: entries.count) { entry in
            Self.archiveSubtitle(for: entry).map { entry.title + " " + $0 } ?? entry.title
        }.map { entry, match in
            archiveRow(for: entry, matches: match, app: app)
        }
    }

    /// The project a worktree comes back to. Only for worktrees: an island's project count says
    /// nothing anyone would type.
    private static func archiveSubtitle(for entry: ArchiveEntry) -> String? {
        guard case .worktree(_, let project) = entry.kind else { return nil }
        return project.name
    }

    private func archiveRow(for entry: ArchiveEntry, matches match: FuzzyMatch?, app: AppModel) -> PaletteRow {
        let titleCount = entry.title.count
        let positions = match?.positions ?? []
        let symbol = switch entry.kind {
        case .worktree: "arrow.triangle.branch"
        case .island(let archived): archived.island.symbol
        }
        var row = PaletteRow(
            id: "archive:\(entry.id)",
            symbol: symbol,
            title: entry.title,
            titleMatches: Set(positions.filter { $0 < titleCount }),
            subtitle: Self.archiveSubtitle(for: entry),
            // The key was "title subtitle", so subtitle offsets are shifted by the title and the space.
            subtitleMatches: Set(positions.filter { $0 > titleCount }.map { $0 - titleCount - 1 }),
            activity: nil,
            shortcutHint: nil,
            trailingText: HistoryTime.text(for: entry.archivedAt),
            accessibilityIdentifier: "palette.archive.row.\(entry.title)",
            perform: {}
        )
        switch entry.kind {
        case .worktree(let archived, _):
            let id = archived.id
            let name = entry.title
            row.archiveContents = Self.archiveContents(of: archived)
            if app.restoringWorktrees.contains(id) {
                // Restored from somewhere else, such as Undo or the Add Worktree sheet, or by this
                // list before it was closed and opened again.
                row.trailingText = String(localized: "Restoring…")
                row.isWorking = true
                row.isEnabled = false
            } else {
                row.staysOpen = true
                row.perform = { [weak self] in self?.restoreArchivedWorktree(id, name: name) }
                row.delete = { [weak self] in self?.deleteArchived { $0.requestArchiveDeletion(ofWorktree: id, in: $1) } }
            }
        case .island(let archived):
            let id = archived.id
            let count = archived.island.projects.count
            row.subtitle = count == 1 ? String(localized: "1 project") : String(localized: "\(count) projects")
            // Nothing on disk changes, so this is instant and needs no progress.
            row.perform = { app.restoreArchivedIsland(id) }
            row.delete = { [weak self] in self?.deleteArchived { $0.requestArchiveDeletion(ofIsland: id, in: $1) } }
        }
        return row
    }

    private func restoreArchivedWorktree(_ id: Worktree.ID, name: String) {
        guard let app, restoringArchiveName == nil else { return }
        restoringArchiveName = name
        restoringArchiveID = id
        let generation = archiveGeneration
        let window = window?.id
        Task { [weak self] in
            // Not tied to the palette: the restore finishes and reports its result even if the
            // list is closed in the meantime.
            let outcome: Result<String?, any Error>
            do {
                outcome = .success(try await app.restoreArchivedWorktree(id, in: window))
            } catch {
                outcome = .failure(error)
            }
            let isShowing = self.map { $0.isPresented && $0.mode == .archive && $0.archiveGeneration == generation } ?? false
            switch outcome {
            case .success(let note):
                if isShowing {
                    // The restored worktree is selected now, so its tab gets the keyboard, as
                    // after any row that goes somewhere.
                    self?.dismiss(restoringFocus: false)
                    self?.focusFocusedSession()
                }
                if let note { app.problem = note }
            case .failure(is CancellationError):
                // Its project was removed meanwhile, which takes the row along.
                if isShowing {
                    self?.restoringArchiveName = nil
                    self?.restoringArchiveID = nil
                    self?.rebuildArchiveRows(keepingSelection: true)
                }
            case .failure(let error):
                // Shown as an alert because git's reason can be too long for the footer.
                if isShowing { self?.dismiss() }
                app.problem = String(localized: "The worktree \(name) couldn't be restored. \(error.localizedDescription)")
            }
        }
    }

    /// Command-Delete asks first, in a dialog of its own, which the palette must not sit over.
    private func deleteArchived(_ request: @MainActor (AppModel, WindowModel) -> Void) {
        guard let app, let window else { return }
        dismiss(restoringFocus: false)
        request(app, window)
        // Nothing was asked (the entry is busy or went meanwhile), so the keyboard goes back to
        // where it was, as on Escape.
        if window.archiveDeletionRequest == nil { restoreFocus() } else { window.returnsToArchive = true }
    }

    /// The line under the archive list: the keys, and what the selected worktree comes back with.
    var archiveFooter: String {
        let restore = String(localized: "↩ to restore")
        let delete = String(localized: "⌘⌫ to delete")
        guard rows.indices.contains(selection) else { return "" }
        let contents = rows[selection].archiveContents
        return [contents.map { restore + " " + $0 } ?? restore, delete].joined(separator: "  ·  ")
    }

    private static func archiveContents(of archived: ArchivedWorktree) -> String? {
        let hasChanges = archived.snapshot != nil
        switch (archived.worktree.sessions.count, hasChanges) {
        case (0, false): return nil
        case (0, true): return String(localized: "with its uncommitted changes")
        case (1, false): return String(localized: "with its session")
        case (1, true): return String(localized: "with its session and uncommitted changes")
        case (let count, false): return String(localized: "with its \(count) sessions")
        case (let count, true): return String(localized: "with its \(count) sessions and uncommitted changes")
        }
    }

    #if DEBUG
    /// The file list of a worktree on a machine that can't be reached.
    func previewFiles(app: AppModel, failure: String) {
        self.app = app
        mode = .openFile
        isPresented = true
        filesFailure = failure
    }

    /// The archive list as the user sees it right after `present`, without a window to hand the
    /// keyboard back to.
    func previewArchive(app: AppModel, query: String = "", restoring: String? = nil) {
        self.app = app
        mode = .archive
        isPresented = true
        self.query = query
        rebuildArchiveRows(keepingSelection: false)
        restoringArchiveName = restoring
    }
    #endif

    // MARK: Files

    private func loadFiles(for app: AppModel) {
        guard let root = window?.openWorktree?.path else { return }
        filesRoot = root
        isLoadingFiles = true
        let git = app.git
        loadTask = Task { [weak self] in
            var listed: [String] = []
            var failure: String?
            if root.isRemote {
                do {
                    listed = try await RemoteFiles.paths(below: root, limit: Self.maxEnumeratedFiles) { try await git.listFiles(in: root) }
                } catch {
                    failure = error.localizedDescription
                }
            } else {
                listed = await Self.localFiles(in: root, git: app.isGitAvailable ? git : nil)
            }
            guard !Task.isCancelled, let self else { return }
            files = listed
            filesFailure = failure
            isLoadingFiles = false
            refresh()
        }
    }

    /// `git` is nil when there is none. Even asking would bring up the system's install dialog.
    private static func localFiles(in root: URL, git: GitClient?) async -> [String] {
        if let git, let listed = try? await git.listFiles(in: root) { return listed }
        // Not a repository (or git failed): walk the folder instead.
        let walk = Task.detached(priority: .userInitiated) { enumerateFiles(in: root, limit: maxEnumeratedFiles) }
        return await withTaskCancellationHandler { await walk.value } onCancel: { walk.cancel() }
    }

    private func rankFiles(matching text: String) {
        guard let root = filesRoot, !files.isEmpty else {
            rows = []
            return
        }
        isRanking = true
        let paths = files
        let current = generation
        rankTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let hits = Self.rank(paths, query: text, limit: Self.fileLimit) else { return }
            await self?.applyFileHits(hits, root: root, generation: current)
        }
    }

    private func applyFileHits(_ hits: [FileHit], root: URL, generation hitGeneration: Int) {
        guard isPresented, hitGeneration == generation, let app else { return }
        let windowID = window?.id
        rows = hits.map { hit in
            let url = root.appending(path: hit.path)
            let characters = Array(hit.path)
            let slash = characters.lastIndex(of: "/")
            let nameStart = slash.map { $0 + 1 } ?? 0
            let directory = slash.map { String(characters[..<$0]) }
            return PaletteRow(
                id: "file:\(hit.path)",
                symbol: "doc.text",
                title: String(characters[nameStart...]),
                titleMatches: Set(hit.positions.filter { $0 >= nameStart }.map { $0 - nameStart }),
                subtitle: directory,
                subtitleMatches: Set(hit.positions.filter { $0 < nameStart - 1 }),
                activity: nil,
                shortcutHint: nil,
                perform: { app.openFile(url, window: windowID, preview: false) }
            )
        }
        // Clamped rather than wrapped: an Up pressed on the old rows should not land on the last hit.
        selection = rows.isEmpty ? 0 : min(max(movesWhileRanking, 0), rows.count - 1)
        movesWhileRanking = 0
        isRanking = false
        if activatesWhenRanked {
            activatesWhenRanked = false
            activateSelection()
        }
    }

    nonisolated struct FileHit: Sendable {
        let path: String
        let positions: [Int]
    }

    /// `FuzzyMatcher.rank` cannot be cancelled, so a long list is ranked in chunks and the top hits of each chunk
    /// are merged. Returns nil when the surrounding task was cancelled.
    nonisolated private static func rank(_ paths: [String], query: String, limit: Int) -> [FileHit]? {
        if query.allSatisfy(\.isWhitespace) {
            return paths.prefix(limit).map { FileHit(path: $0, positions: []) }
        }
        var candidates: [(score: Int, order: Int, hit: FileHit)] = []
        var start = 0
        var sequence = 0
        while start < paths.count {
            if Task.isCancelled { return nil }
            let end = min(start + chunkSize, paths.count)
            let chunk = Array(paths[start..<end])
            // Each chunk comes back best first and in input order for ties, so `sequence` keeps that order globally.
            for (path, match) in FuzzyMatcher.rank(chunk, query: query, limit: limit, key: { $0 }) {
                candidates.append((match.score, sequence, FileHit(path: path, positions: match.positions)))
                sequence += 1
            }
            start = end
        }
        if Task.isCancelled { return nil }
        candidates.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        return candidates.prefix(limit).map(\.hit)
    }

    nonisolated private static let skippedDirectories: Set<String> = ["node_modules", ".build", "DerivedData"]

    /// Paths relative to `root`, skipping hidden directories and build output, capped so a huge tree stays cheap.
    nonisolated private static func enumerateFiles(in root: URL, limit: Int) -> [String] {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [] }
        let prefix = root.standardizedFileURL.path + "/"
        var result: [String] = []
        while let url = enumerator.nextObject() as? URL {
            if Task.isCancelled || result.count >= limit { break }
            let name = url.lastPathComponent
            let isDirectory = (try? url.resourceValues(forKeys: Set(keys)).isDirectory) == true
            if isDirectory {
                if name.hasPrefix(".") || skippedDirectories.contains(name) { enumerator.skipDescendants() }
                continue
            }
            let path = url.standardizedFileURL.path
            if path.hasPrefix(prefix) { result.append(String(path.dropFirst(prefix.count))) }
        }
        return result.sorted()
    }
}
