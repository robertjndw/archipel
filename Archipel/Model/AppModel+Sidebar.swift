import AgentKit
import AppKit
import ArchipelCore
import ChatUI
import EditorUI

/// Small conveniences for the sidebar and the island switcher.
extension AppModel {
    /// The agents New Session offers, in registry order. Sessions of the others keep running.
    var enabledAgents: [any AgentAdapter] {
        agentRegistry.adapters.filter { settings.isEnabled($0.id) }
    }

    /// Settings keep the default enabled, but the stored id can still point at a disabled agent,
    /// for instance one given on the command line. ⌘T then starts the first enabled agent instead.
    var defaultAgent: any AgentAdapter {
        let chosen = agentRegistry.adapter(id: settings.defaultAgentID)
        if let chosen, settings.isEnabled(chosen.id) { return chosen }
        return enabledAgents.first ?? chosen
            ?? agentRegistry.adapters.first { $0.capabilities.acceptsPrompts } ?? ShellAdapter()
    }

    /// The agent for a new session that starts with a prompt, such as an issue or failing checks.
    /// Usually the default agent, even if it isn't installed: its session then says what is
    /// missing, as with ⌘T. If the default is a shell, which would run the prompt as commands,
    /// this is the next installed agent in menu order. `machine` is where the session would run, nil
    /// for this Mac.
    func promptAgent(on machine: UUID?) -> (any AgentAdapter)? {
        let preferred = defaultAgent
        if preferred.capabilities.acceptsPrompts { return preferred }
        return agentsInMenuOrder.first { $0.capabilities.acceptsPrompts && canStartSession(with: $0, on: machine) }
    }

    /// The order of the File menu and the palette: the default agent gets ⌘T, the others follow.
    var agentsInMenuOrder: [any AgentAdapter] {
        let defaultAgent = defaultAgent
        return [defaultAgent] + enabledAgents.filter { $0.id != defaultAgent.id }
    }

    /// The presets the File menu and the palette offer, grouped by agent in menu order. Presets of
    /// agents that take no arguments, like the shell, are left out.
    var presetsInMenuOrder: [(agent: any AgentAdapter, preset: LaunchPreset)] {
        agentsInMenuOrder.filter(\.capabilities.acceptsPrompts).flatMap { agent in
            settings.launchPresets.filter { $0.agentID == agent.id }.map { (agent: agent, preset: $0) }
        }
    }

    /// False for an agent that is not installed where the session would run, which `machine` says and
    /// is nil for this Mac. The default agent is let through regardless: ⌘T should never be a dead
    /// key, and the session it opens says what is missing.
    func canStartSession(with agent: any AgentAdapter, on machine: UUID?) -> Bool {
        isInstalled(agent, on: machine) || agent.id == defaultAgent.id
    }

    /// The machine a worktree is on, nil for this Mac.
    func machineID(ofWorktree id: Worktree.ID?) -> UUID? {
        id.flatMap(workspace.worktree(id:))?.path.machineID
    }

    /// The tooltip on a start button that is disabled because the agent's executable is missing.
    func missingCommandHint(for agent: any AgentAdapter, on machine: UUID?) -> String {
        guard let machine = home(of: agent, workingOn: machine) else { return String(localized: "The \"\(agent.executableName)\" command wasn't found on your PATH") }
        let name = remoteMachines.machine(machine)?.name ?? String(localized: "the machine")
        return String(localized: "The \"\(agent.executableName)\" command wasn't found on \(name)")
    }

    func islandSummaries() -> [Island.ID: AttentionSummary] {
        islandAttention
    }

    func sessionRows(for worktree: Worktree) -> [SessionRowContent] {
        SessionRowContent.rows(
            for: worktree,
            activities: activities,
            focusedSessionID: workspace.focusedSessionID(in: worktree.id),
            agentOverrides: agentOverrides
        )
    }

    func revealInFinder(_ url: URL) {
        revealInFinder([url])
    }

    func revealInFinder(_ urls: [URL]) {
        guard urls.allSatisfy(isOnThisMac) else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    /// Terminal.app rather than the user's default terminal: there is no API that names the default
    /// one, and Terminal is always there.
    func openInTerminal(_ folder: URL) {
        guard isOnThisMac(folder) else { return }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else { return }
        NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }
}

// MARK: Removing islands and projects

/// What the confirmations say, shared by the context menus and the palette.
extension AppModel {
    func deletionMessage(for island: Island) -> String {
        let removed = island.projects.count == 1
            ? String(localized: "Its project is removed from Archipel and its sessions are closed. Nothing is deleted from disk.")
            : String(localized: "Its \(island.projects.count) projects are removed from Archipel and their sessions are closed. Nothing is deleted from disk.")
        return Self.withStopWarning(removed, for: ongoingWork(in: island.projects.flatMap(\.worktrees)))
            + Self.forgottenArchiveNote(count: island.projects.reduce(0) { $0 + $1.archivedWorktrees.count })
    }

    func removalMessage(for project: Project) -> String {
        let sessions = project.worktrees.flatMap(\.sessions)
        let removed = sessions.isEmpty
            ? String(localized: "The project is removed from Archipel. Nothing is deleted from disk.")
            : String(localized: "The project is removed from Archipel and its sessions are closed. Nothing is deleted from disk.")
        return Self.withStopWarning(removed, for: ongoingWork(in: project.worktrees))
            + Self.forgottenArchiveNote(count: project.archivedWorktrees.count)
    }

    private static func withStopWarning(_ message: String, for work: OngoingWork) -> String {
        [message, work.stopWarning].compactMap(\.self).joined(separator: " ")
    }

    /// Archived worktrees live on their project and go with it. What git holds for them stays.
    private static func forgottenArchiveNote(count: Int) -> String {
        switch count {
        case 0: ""
        case 1: String(localized: " Its archived worktree is forgotten too. Its branch and saved changes stay in the repository.")
        default: String(localized: " Its \(count) archived worktrees are forgotten too. Their branches and saved changes stay in the repository.")
        }
    }

}

extension WindowModel {
    /// An island with nothing in it goes without asking, as from its context menu.
    func requestDeletion(of island: Island) {
        guard app.workspace.islands.count > 1 else { return }
        if island.projects.isEmpty {
            app.removeIsland(island.id)
        } else if readyForSheet() {
            islandAwaitingDeletion = island
        }
    }
}

// MARK: Order

/// Islands and projects are put in order by hand. Worktrees are not: they follow git.
extension AppModel {
    /// Where the island is in the switcher, for disabling Move Left and Move Right at the ends.
    func canMoveIsland(_ id: Island.ID, by offset: Int) -> Bool {
        guard let index = workspace.islands.firstIndex(where: { $0.id == id }) else { return false }
        return workspace.islands.indices.contains(index + offset)
    }

    func moveIsland(_ id: Island.ID, by offset: Int) {
        mutate { $0.moveIsland(id: id, by: offset) }
    }

    func moveIsland(_ id: Island.ID, before target: Island.ID?) {
        mutate { $0.moveIsland(id: id, before: target) }
    }

    func canMoveProject(_ id: Project.ID, by offset: Int) -> Bool {
        guard let projects = workspace.island(containingProject: id)?.projects,
              let index = projects.firstIndex(where: { $0.id == id })
        else { return false }
        return projects.indices.contains(index + offset)
    }

    func moveProject(_ id: Project.ID, by offset: Int) {
        mutate { $0.moveProject(id: id, by: offset) }
    }

    func moveProject(_ id: Project.ID, before target: Project.ID?) {
        mutate { $0.moveProject(id: id, before: target) }
    }
}

struct NeedsMeIsland: Identifiable {
    let island: Island
    let projects: [NeedsMeProject]
    var id: Island.ID { island.id }
}

struct NeedsMeProject: Identifiable {
    let project: Project
    let worktrees: [Worktree]
    var id: Project.ID { project.id }
}

// MARK: Multi-selection

/// Several worktrees acted on together. Identifiable so it can drive `.sheet(item:)`.
struct WorktreeBatch: Identifiable {
    let id = UUID()
    let worktrees: [Worktree]
}

extension WindowModel {
    /// The worktree rows the sidebar lists right now, in its order. The "Needs Me" list has rows
    /// from every island and ignores collapsed projects; the normal one shows the window's island's
    /// expanded projects.
    var sidebarRows: [Worktree] {
        if showsOnlyNeedsMe { return needsMeGroups().flatMap { $0.projects.flatMap(\.worktrees) } }
        return (selectedIsland?.projects ?? []).filter(\.isExpanded).flatMap(\.worktrees)
    }

    func isListedInSidebar(_ id: Worktree.ID) -> Bool {
        sidebarRows.contains { $0.id == id }
    }

    /// The worktrees picked together in the sidebar, in sidebar order. Empty unless at least two of
    /// them still have a row, so callers can fall back to the selected worktree.
    var multiSelectedWorktrees: [Worktree] {
        guard sidebarSelection.count > 1 else { return [] }
        let picked = sidebarRows.filter { sidebarSelection.contains($0.id) }
        return picked.count > 1 ? picked : []
    }

    /// Drops picked worktrees that were removed. A lone survivor is not a batch any more and goes
    /// too, so its row gets its own menu back.
    func pruneSidebarSelection() {
        guard !sidebarSelection.isEmpty else { return }
        let live = sidebarSelection.filter { app.workspace.worktree(id: $0) != nil }
        let kept = live.count > 1 ? live : []
        if kept != sidebarSelection { sidebarSelection = kept }
    }

    /// The part of the multi-selection that can be removed. The primary checkout is the project
    /// itself, so it is left out rather than blocking the rest.
    var removableMultiSelection: [Worktree] {
        multiSelectedWorktrees.filter { !$0.isMain }
    }

    func requestRemoval(of worktrees: [Worktree]) {
        guard !worktrees.isEmpty, readyForSheet() else { return }
        if worktrees.count == 1 {
            worktreeAwaitingRemoval = worktrees[0]
        } else {
            worktreesAwaitingRemoval = WorktreeBatch(worktrees: worktrees)
        }
    }
}

// MARK: Needs Me

extension WindowModel {
    /// Title of the "Needs Me" toggle in the menu bar and the palette.
    var needsMeFilterTitle: String { showsOnlyNeedsMe ? String(localized: "Show All in Sidebar") : String(localized: "Show Only What Needs Me") }
    /// Filled while the filter is on.
    var needsMeFilterSymbol: String { showsOnlyNeedsMe ? "bell.fill" : "bell" }

    /// Turning the filter on also jumps to the next session that needs the user, unless the
    /// focused one already does, since they may be answering it. Turning it off never jumps.
    func toggleNeedsMeFilter() {
        guard !showsOnlyNeedsMe else {
            showsOnlyNeedsMe = false
            return
        }
        // Filter before selecting, so the selection pins the row we jump to.
        showsOnlyNeedsMe = true
        if let focused = focusedSessionID, app.activities[focused]?.needsMe == true { return }
        // The filter is this window's, so the jump stays in it.
        selectNextNeedingAttention(staying: true)
    }

    /// True while at least one project of the window's island shows its worktrees.
    var hasExpandedProjects: Bool {
        selectedIsland?.projects.contains(where: \.isExpanded) ?? false
    }

    func setAllProjects(expanded: Bool) {
        let ids = selectedIsland?.projects.map(\.id) ?? []
        app.mutate { workspace in
            for id in ids { workspace.updateProject(id: id) { $0.isExpanded = expanded } }
        }
        // The status poll skipped the projects that were collapsed.
        if expanded { app.refreshGitStatus(lookingUpPullRequests: true) }
    }

    /// What the sidebar lists while it shows only what needs the user: islands and projects in their
    /// usual order, with the worktrees that wait on the user and the selected one if it was just opened.
    func needsMeGroups() -> [NeedsMeIsland] {
        var wanted = worktreesNeedingAttention(in: app.workspace, activities: app.activities)
        if let pin = needsMePin, pin == selectedWorktree?.id { wanted.insert(pin) }
        return app.workspace.islands.compactMap { island in
            let projects = island.projects.compactMap { project -> NeedsMeProject? in
                let worktrees = project.worktrees.filter { wanted.contains($0.id) }
                return worktrees.isEmpty ? nil : NeedsMeProject(project: project, worktrees: worktrees)
            }
            return projects.isEmpty ? nil : NeedsMeIsland(island: island, projects: projects)
        }
    }
}

extension WindowModel {
    /// Focuses whatever the focused tab shows, its terminal, its chat's composer or a file's editor,
    /// so the user can type without clicking first. The short wait lets SwiftUI swap in the new tab's view.
    func focusFocusedTabSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            // A worktree taken from another window mounts here only once that window has let go of
            // its views, which can take longer than the wait above.
            for _ in 0..<40 {
                guard let self, let pane = openWorktree?.focusedPaneID, !mountedPanes.contains(pane) else { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            // The palette may have opened during the wait. It gives the keyboard back when it closes.
            guard let self, nsWindow?.attachedSheet == nil, !palette.isPresented else { return }
            if let chat = focusedRunChat {
                chat.requestComposerFocus()
            } else if let id = focusedSessionID {
                if let chat = app.chats[id] {
                    chat.requestComposerFocus()
                } else if let terminal = app.terminals[id], terminal.view.window === nsWindow {
                    // Focusing a terminal that is still in the window that showed it would move the keyboard there.
                    terminal.focus()
                }
            } else if case .file(let url)? = focusedTab?.content {
                EditorFocus.request(url)
            }
        }
    }
}
