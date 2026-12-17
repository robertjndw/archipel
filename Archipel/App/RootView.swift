import ArchipelCore
import EditorUI
import InspectorUI
import SwiftUI
import UniformTypeIdentifiers

/// Where the window's layout is kept in the defaults. The menu bar and the palette change it by
/// writing these keys, since they have no way to reach the window's own state.
enum LayoutDefaults {
    static let showsInspector = "showInspector"
    static let collapsesSidebar = "sidebarCollapsed"
    /// How large chats are drawn, one of `ChatZoom`'s stops. One value for every chat, as a
    /// browser keeps one zoom for a site.
    static let chatZoom = "chatZoom"

    /// Shows the inspector on `tab`. Both are written straight to the defaults the window's and the
    /// inspector's AppStorage read. An @AppStorage for the tab on the App itself made the App body
    /// depend on it, and the window locked up re-rendering on launch.
    static func revealInspector(_ tab: InspectorView.Tab) {
        UserDefaults.standard.set(true, forKey: showsInspector)
        UserDefaults.standard.set(tab.rawValue, forKey: InspectorView.selectedTabKey)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(CommandPaletteModel.self) private var palette
    @Environment(TabSwitcherModel.self) private var switcher
    @Binding var isAddingProject: Bool
    @AppStorage(LayoutDefaults.showsInspector) private var showInspector = true
    @AppStorage(LayoutDefaults.collapsesSidebar) private var isSidebarCollapsed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var window = WindowMetrics()
    /// What the split view last reported. Not derived from `isSidebarCollapsed`: that flips the
    /// moment a toggle is asked for, and the split view follows through `sidebarSplit`, animated.
    @State private var columnVisibility: NavigationSplitViewVisibility =
        UserDefaults.standard.bool(forKey: LayoutDefaults.collapsesSidebar) ? .detailOnly : .all
    @State private var sidebarSplit = SplitColumn(behavior: .sidebar)
    /// What the inspector's column shows, for the same reason as `columnVisibility`: the split
    /// view item slides the column itself, and this follows once it has arrived.
    @State private var isInspectorPresented = UserDefaults.standard.object(forKey: LayoutDefaults.showsInspector) as? Bool ?? true
    @State private var inspectorSplit = SplitColumn(behavior: .inspector)

    var body: some View {
        @Bindable var model = model
        layout
        .windowButtons(center: WindowButtons.center(for: model.settings.paneStyle), metrics: $window)
        .environment(\.showsWindowButtons, !window.isFullScreen)
        .environment(\.windowCornerRadius, window.cornerRadius)
        .overlay { CommandPalette() }
        .overlay { TabSwitcher() }
        .background {
            TabSwitcherKeyMonitor(switcher: switcher, model: model, isBlocked: { [palette] in palette.isPresented })
        }
        .toolbar(removing: .title)
        .navigationTitle(windowTitle)
        .fileImporter(isPresented: $isAddingProject, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                model.addProjects(folders: urls)
            }
        }
        .confirmationDialog(
            "Do you want to save the changes you made to \(closingFileName)?",
            item: $model.tabAwaitingCloseDecision
        ) { tab in
            Button("Save") { model.resolveClose(of: tab, saving: true) }
            Button("Don't Save", role: .destructive) { model.resolveClose(of: tab, saving: false) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your changes will be lost if you don't save them.")
        }
        .confirmationDialog(
            model.sessionAwaitingInterruptDecision?.title ?? "",
            item: $model.sessionAwaitingInterruptDecision
        ) { interruption in
            Button(interruption.confirmLabel, role: .destructive) { model.resolve(interruption) }
            Button("Cancel", role: .cancel) {}
        } message: { interruption in
            Text(interruption.message)
        }
        .confirmationDialog(
            model.runAwaitingStopDecision?.title ?? "",
            item: $model.runAwaitingStopDecision
        ) { request in
            Button("Stop Run", role: .destructive) { model.resolve(request) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .sheet(item: projectInSettings) { project in
            ProjectSettingsSheet(project: project)
        }
        .sheet(item: projectAddingWorktree) { project in
            WorktreeSheet(project: project)
        }
        .sheet(item: branchNaming) { naming in
            BranchNameSheet(worktree: naming.worktree, purpose: naming.purpose)
        }
        // These three are what the menu bar and the palette ask for. The sidebar and the tab bar
        // present the same from their own context menus.
        .sheet(item: $model.worktreeAwaitingRemoval) { worktree in
            RemoveWorktreeSheet(worktree: worktree)
        }
        .sheet(item: $model.worktreesAwaitingRemoval) { batch in
            RemoveWorktreesSheet(worktrees: batch.worktrees)
        }
        .sheet(item: $model.cloneRequest) { request in
            CloneRepositorySheet(prefill: request.prefill)
        }
        .sheet(isPresented: $model.isCreatingIsland) {
            IslandEditor(mode: .create)
        }
        .sheet(item: $model.islandBeingEdited) { island in
            IslandEditor(mode: .edit(island))
        }
        .confirmationDialog("Delete the island \(model.islandAwaitingDeletion?.name ?? "")?", item: $model.islandAwaitingDeletion) { island in
            Button("Delete Island", role: .destructive) { model.removeIsland(island.id) }
        } message: { island in
            Text(model.deletionMessage(for: island))
        }
        .confirmationDialog("Remove the project \(model.projectAwaitingRemoval?.name ?? "")?", item: $model.projectAwaitingRemoval) { project in
            Button("Remove Project", role: .destructive) { model.removeProject(project) }
        } message: { project in
            Text(model.removalMessage(for: project))
        }
        .confirmationDialog(model.archiveConfirmation?.title ?? "", item: $model.archiveConfirmation) { confirmation in
            Button(confirmation.confirmLabel, role: confirmation.isDestructive ? .destructive : nil) { model.resolve(confirmation) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
        .confirmationDialog(model.archiveDeletionRequest?.title ?? "", item: $model.archiveDeletionRequest) { request in
            Button("Delete", role: .destructive) { model.resolve(request) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { _ in model.returnToArchive() }
        .confirmationDialog("Release \(model.branchReleaseRequest?.error.branch ?? "")?", item: $model.branchReleaseRequest) { request in
            Button("Release Branch", role: .destructive) { model.resolve(request) }
        } message: { request in
            Text(request.error.question)
        }
        .renameAlert($model.renameRequest)
        // A sidebar tip with a hidden sidebar has nowhere to show, and would keep every tip
        // after it in the group waiting. The sidebar's own appearing and disappearing cannot say
        // this: a collapsed column stays in the view tree.
        .onChange(of: isSidebarCollapsed, initial: true) {
            SidebarTips.sidebarVisibilityChanged(!isSidebarCollapsed)
        }
        .alert("Archipel ran into a problem", item: $model.problem) { _ in
            Button("OK") {}
        } message: { problem in
            Text(problem)
        }
        // Below everything presented above: a sheet takes its tint from the view it is attached to,
        // and attached outside this it would show the system accent instead of the island's color.
        .tint(model.selectedIsland?.tint.color)
    }

    /// The sidebar and the content with the inspector next to them.
    ///
    /// Before macOS 27.2 the inspector is a plain pane of a fixed width. A system inspector beside
    /// a NavigationSplitView sends AppKit into an endless round of constraint updates there, and
    /// the app goes down with "more Update Constraints in Window passes than there are views in the
    /// window" once a worktree is on screen. 27.0.1 does it and 27.2.1 does not; 27.1 was never
    /// tried, so it gets the pane too.
    @ViewBuilder
    private var layout: some View {
        if #available(macOS 27.2, *) {
            columns
                .inspector(isPresented: $isInspectorPresented) {
                    inspector
                        .modifier(TopLineInset())
                        .inspectorColumnWidth(min: 220, ideal: RootView.inspectorWidth, max: 420)
                        .ignoresSafeArea(.container, edges: .top)
                        // The inspector already paints the window surface; its divider would be the
                        // only line between it and the content. Dragging still resizes the column.
                        .hidesSplitDivider(true)
                }
                .splitColumn(inspectorSplit) { isCollapsed in
                    if showInspector == isCollapsed { showInspector = !isCollapsed }
                }
                // Every way to toggle the inspector writes the flag: the tab row's button, the
                // menu bar and the palette.
                .onChange(of: showInspector) { applyInspectorVisibility() }
                .onChange(of: isInspectorPresented) {
                    if !inspectorSplit.isAttached { showInspector = isInspectorPresented }
                }
        } else {
            // No divider before the inspector: it sits on the same surface as the content, and the
            // gap around the pane cards already sets them apart.
            HStack(spacing: 0) {
                columns
                if showInspector {
                    inspector
                        .modifier(TopLineInset())
                        .frame(width: RootView.inspectorWidth)
                        .ignoresSafeArea(.container, edges: .top)
                }
            }
        }
    }

    static let inspectorWidth: CGFloat = 280

    /// Room for the sidebar, one pane and the inspector at their narrowest. The pane that stands in
    /// for the inspector before macOS 27.2 cannot shrink, so the window has to stay wider there.
    static var minimumWindowWidth: CGFloat {
        if #available(macOS 27.2, *) { 720 } else { 780 }
    }

    private var columns: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(isAddingProject: $isAddingProject)
                // Same background as the inspector and the space around the panes instead of the
                // system's sidebar material. The divider is hidden for the same reason and can
                // still be dragged.
                .scrollContentBackground(.hidden)
                .modifier(TopLineInset())
                .background { Chrome.windowSurface.ignoresSafeArea() }
                .hidesSplitDivider(true)
                // The column width below is not enough on its own: with no saved split positions
                // (a first launch) the sidebar came up about 160 points wide, well under its minimum.
                .frame(minWidth: 220)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 400)
                .toolbar(removing: .sidebarToggle)
                .ignoresSafeArea(.container, edges: .top)
        } detail: {
            // Not a bottom safeAreaInset: the panes sit in an NSSplitView that ignores it,
            // so the terminal would extend under the status bar and hide its last row.
            VStack(spacing: 0) {
                WorktreeContentView(addProject: { isAddingProject = true }, cloneRepository: { model.cloneRepository() })
                    // The tab row replaces the title bar, so the content has to
                    // reach the top edge of the window.
                    .ignoresSafeArea(edges: .top)
                StatusBar()
            }
        }
        .splitColumn(sidebarSplit) { isCollapsed in
            if isSidebarCollapsed != isCollapsed { isSidebarCollapsed = isCollapsed }
        }
        .overlay {
            SidebarToggle(split: sidebarSplit, isCollapsed: isSidebarCollapsed, action: toggleSidebar)
        }
        // Every way to toggle the sidebar ends up here: the buttons, the palette and the menu bar
        // all write the flag.
        .onChange(of: isSidebarCollapsed) { applySidebarVisibility() }
        // Without the item there is no one to say when AppKit moved the sidebar by itself.
        .onChange(of: columnVisibility) {
            if !sidebarSplit.isAttached { isSidebarCollapsed = columnVisibility == .detailOnly }
        }
    }

    @ViewBuilder
    private var inspector: some View {
        @Bindable var model = model
        if model.isGitAvailable {
            InspectorView(
                git: model.selectedWorktree.flatMap { model.gitState(for: $0.id) },
                focusCommitMessage: $model.focusCommitMessageRequest,
                onOpenFile: { url, preview in model.openFile(url, preview: preview) },
                onOpenDiff: { path, staged, preview in model.openDiff(path: path, staged: staged, preview: preview) },
                onSwitchBranch: {
                    if let worktree = model.selectedWorktree { model.showBranches(of: worktree.id) }
                },
                // Only while the branch has its generated name. The inspector calls it in place of
                // publishing, and only for a branch without an upstream, which is `needsBranchName`.
                onPublishBranch: model.selectedWorktree?.isOnPlaceholderBranch == true ? {
                    if let worktree = model.selectedWorktree { model.requestBranchName(for: worktree.id, purpose: .publish) }
                } : nil,
                // Read here, so the button comes and goes with the setting.
                onSuggestCommitMessage: model.settings.suggests(.commitMessages) ? { root, staged in
                    await model.suggestCommitMessage(root: root, staged: staged)
                } : nil,
                onTrash: { urls in model.closeFileTabs(under: urls) },
                onProblem: { message in model.problem = message },
                pullRequestActions: model.selectedWorktree.map(pullRequestActions(for:))
            )
        } else {
            // The inspector starts git as soon as it is on screen, and without the developer
            // tools every git call brings up the system's install dialog.
            ContentUnavailableView {
                Label("Git Is Not Installed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(AppModel.gitMissingMessage)
            }
        }
    }

    /// The Pull Request tab's way to the worktree's agents, offered the way the sidebar's Fix
    /// Failing Checks is: the sessions that take prompts, and a new session of `promptAgent`.
    private func pullRequestActions(for worktree: Worktree) -> PullRequestActions {
        let worktreeID = worktree.id
        let agent = model.promptAgent
        // Same condition as the archive button in the sidebar row.
        var archive: (@MainActor () -> Void)?
        if model.suggestsArchiving(worktree) {
            archive = { [model] in model.requestArchive(of: [worktree]) }
        }
        return PullRequestActions(
            agentTargets: model.reviewTargets(in: worktree).map {
                PullRequestAgentTarget(id: $0.id, title: $0.title, symbolName: $0.symbolName)
            },
            newSessionTitle: agent.map { String(localized: "New \($0.displayName) Session") },
            isSendingFeedback: model.isSendingPullRequestFeedback(in: worktreeID),
            deliveredFeedback: model.feedbackDeliveries[worktreeID] ?? 0,
            send: { checks, threads, target in
                let destination: AgentSendTarget = switch target {
                case .session(let id): .session(id)
                case .newSession: .newSession
                }
                model.sendPullRequestFeedback(in: worktreeID, checks: checks, threads: threads, to: destination)
            },
            openURL: { url in model.openWebLink(url, in: worktreeID) },
            openFileAtLine: { url, line in
                // Asked for before opening: the editor claims the line as it loads the file.
                if let line { EditorReveal.request(url, line: line, column: nil) }
                model.openFile(url, in: worktreeID, preview: false)
            },
            archive: archive
        )
    }

    /// Brings the split view to what the flag says. The flag is what is stored, like the
    /// inspector's, so the sidebar comes back the way it was left.
    private func applySidebarVisibility() {
        if sidebarSplit.setCollapsed(isSidebarCollapsed, animated: !reduceMotion) { return }
        columnVisibility = isSidebarCollapsed ? .detailOnly : .all
    }

    /// Slides the inspector's column the way the sidebar's does. The binding is brought along once
    /// the column has arrived: set earlier, SwiftUI would move the column itself, in one frame.
    private func applyInspectorVisibility() {
        let shows = showInspector
        let didApply = inspectorSplit.setCollapsed(!shows, animated: !reduceMotion) {
            // The flag as it is by now: another toggle may have turned the column around meanwhile.
            isInspectorPresented = showInspector
        }
        if !didApply { isInspectorPresented = shows }
    }

    /// Not drawn anywhere in the window, but still what Mission Control and
    /// the Window menu show.
    private var windowTitle: String {
        guard let worktree = model.selectedWorktree else { return "Archipel" }
        let project = model.workspace.project(containingWorktree: worktree.id)?.name
        return [project, worktree.branch].compactMap(\.self).joined(separator: " - ")
    }

    private func toggleSidebar() {
        isSidebarCollapsed.toggle()
    }

    private var closingFileName: String {
        if case .file(let url)? = model.tabAwaitingCloseDecision?.content { return url.lastPathComponent }
        return String(localized: "this file")
    }

    private var projectAddingWorktree: Binding<Project?> {
        Binding(
            get: { model.addWorktreeProjectID.flatMap { model.workspace.project(id: $0) } },
            set: { model.addWorktreeProjectID = $0?.id }
        )
    }

    /// The worktree is looked up for every read, so a sheet whose worktree was removed meanwhile closes.
    private var branchNaming: Binding<BranchNaming?> {
        Binding(
            get: {
                model.branchNameRequest.flatMap { request in
                    model.workspace.worktree(id: request.worktreeID).map { BranchNaming(worktree: $0, purpose: request.purpose) }
                }
            },
            set: { model.branchNameRequest = $0.map { BranchNameRequest(worktreeID: $0.worktree.id, purpose: $0.purpose) } }
        )
    }

    private struct BranchNaming: Identifiable {
        var worktree: Worktree
        var purpose: BranchNameRequest.Purpose
        var id: Worktree.ID { worktree.id }
    }

    private var projectInSettings: Binding<Project?> {
        Binding(
            get: { model.projectSettingsID.flatMap { model.workspace.project(id: $0) } },
            set: { model.projectSettingsID = $0?.id }
        )
    }
}

#if DEBUG
// The inspector reaches for git, but the fixture paths do not exist, so no git process can start
// in them.
private func previewRoot(_ model: AppModel) -> some View {
    RootView(isAddingProject: .constant(false))
        .environment(model)
        .environment(CommandPaletteModel())
        .environment(TabSwitcherModel())
        .frame(width: 1280, height: 800)
}

#Preview("Populated") {
    previewRoot(AppModel.preview())
}

#Preview("Populated, Dark") {
    previewRoot(AppModel.preview())
        .preferredColorScheme(.dark)
}

#Preview("Fresh Install") {
    previewRoot(AppModel.emptyPreview())
}
#endif

/// Moves a column's header down to the top line of the window, the middle of the tab rows, which
/// sits lower when the pane cards keep a gap above them.
private struct TopLineInset: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content
            .padding(.top, WindowButtons.topInset(for: model.settings.paneStyle))
            .background(Chrome.windowSurface)
    }
}

