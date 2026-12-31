import ArchipelCore
import EditorUI
import InspectorUI
import RemoteFolderKit
import SwiftUI
import UniformTypeIdentifiers

/// Where the last used layout is kept in the defaults. Each window has its own, on its WindowModel,
/// and starts out with what these say.
enum LayoutDefaults {
    static let showsInspector = "showInspector"
    static let collapsesSidebar = "sidebarCollapsed"
    static let inspectorTab = "InspectorUI.selectedTab"
    /// How large chats are drawn, one of `ChatZoom`'s stops. One value for every chat, as a
    /// browser keeps one zoom for a site.
    static let chatZoom = "chatZoom"
    /// The same for the text of files and diffs.
    static let editorZoom = "editorZoom"
}

/// One window: its sidebar, panes and inspector, and everything it presents. Puts its WindowModel,
/// palette and tab switcher into the environment for the views inside.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Bindable var window: WindowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var metrics = WindowMetrics()
    /// What the split view last reported. Not derived from `isSidebarCollapsed`: that flips the
    /// moment a toggle is asked for, and the split view follows through `sidebarSplit`, animated.
    @State private var columnVisibility: NavigationSplitViewVisibility
    @State private var sidebarSplit = SplitColumn(behavior: .sidebar)
    /// What the inspector's column shows, for the same reason as `columnVisibility`: the split
    /// view item slides the column itself, and this follows once it has arrived.
    @State private var isInspectorPresented: Bool
    @State private var inspectorSplit = SplitColumn(behavior: .inspector)

    init(window: WindowModel) {
        _window = Bindable(window)
        let columns = window.unobservedColumns
        _columnVisibility = State(initialValue: columns.isSidebarCollapsed ? .detailOnly : .all)
        _isInspectorPresented = State(initialValue: columns.showsInspector)
    }

    var body: some View {
        content
            .environment(window)
            .environment(window.palette)
            .environment(window.switcher)
    }

    private var content: some View {
        layout
        .windowButtons(center: WindowButtons.center(for: model.settings.paneStyle), metrics: $metrics)
        .environment(\.showsWindowButtons, !metrics.isFullScreen)
        .environment(\.windowCornerRadius, metrics.cornerRadius)
        .overlay { CommandPalette() }
        .overlay { TabSwitcher() }
        .background {
            TabSwitcherKeyMonitor(switcher: window.switcher, windowModel: window, isBlocked: { [palette = window.palette] in palette.isPresented })
        }
        .background { WindowRegistration(window: window) }
        .toolbar(removing: .title)
        .navigationTitle(windowTitle)
        .fileImporter(isPresented: $window.isAddingProject, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                model.addProjects(folders: urls, in: window.id)
            }
        }
        .confirmationDialog(
            "Do you want to save the changes you made to “\(closingFileName)”?",
            item: $window.tabAwaitingCloseDecision
        ) { tab in
            Button("Save") { window.resolveClose(of: tab, saving: true) }
            Button("Don't Save", role: .destructive) { window.resolveClose(of: tab, saving: false) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your changes will be lost if you don't save them.")
        }
        .confirmationDialog(
            window.sessionAwaitingInterruptDecision?.title ?? "",
            item: $window.sessionAwaitingInterruptDecision
        ) { interruption in
            Button(interruption.confirmLabel, role: .destructive) { window.resolve(interruption) }
            Button("Cancel", role: .cancel) {}
        } message: { interruption in
            Text(interruption.message)
        }
        .confirmationDialog(
            window.runAwaitingStopDecision?.title ?? "",
            item: $window.runAwaitingStopDecision
        ) { request in
            Button("Stop Run", role: .destructive) { window.resolve(request) }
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
        .sheet(item: $window.worktreeAwaitingRemoval) { worktree in
            RemoveWorktreeSheet(worktree: worktree)
        }
        .sheet(item: $window.worktreesAwaitingRemoval) { batch in
            RemoveWorktreesSheet(worktrees: batch.worktrees)
        }
        .sheet(item: $window.remoteProjectRequest) { request in
            AddRemoteProjectSheet(store: model.remoteMachines, machineID: request.machineID) {
                model.addProjects(folders: [$0], in: window.id)
            }
        }
        .machineQuestions(window: window, store: model.remoteMachines)
        .sheet(item: $window.addressRequest) { RemoteAddressSheet(request: $0) }
        .sheet(item: $window.cloneRequest) { request in
            CloneRepositorySheet(prefill: request.prefill)
        }
        .sheet(isPresented: $window.isCreatingIsland) {
            IslandEditor(mode: .create)
        }
        .sheet(item: $window.islandBeingEdited) { island in
            IslandEditor(mode: .edit(island))
        }
        .confirmationDialog("Delete the island “\(window.islandAwaitingDeletion?.name ?? "")”?", item: $window.islandAwaitingDeletion) { island in
            Button("Delete Island", role: .destructive) { model.removeIsland(island.id) }
        } message: { island in
            Text(model.deletionMessage(for: island))
        }
        .confirmationDialog("Remove the project “\(window.projectAwaitingRemoval?.name ?? "")”?", item: $window.projectAwaitingRemoval) { project in
            Button("Remove Project", role: .destructive) { model.removeProject(project) }
        } message: { project in
            Text(model.removalMessage(for: project))
        }
        .confirmationDialog(window.archiveConfirmation?.title ?? "", item: $window.archiveConfirmation) { confirmation in
            Button(confirmation.confirmLabel, role: confirmation.isDestructive ? .destructive : nil) { model.resolve(confirmation, in: window) }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
        .confirmationDialog(window.archiveDeletionRequest?.title ?? "", item: $window.archiveDeletionRequest) { request in
            Button("Delete", role: .destructive) { model.resolve(request) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.message)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndSheetNotification)) { notification in
            // This fires in every window for every sheet. Only our own dialog should reopen our list.
            guard window.contains(notification.object as? NSWindow) else { return }
            model.returnToArchive(in: window)
        }
        .confirmationDialog("Release “\(window.branchReleaseRequest?.error.branch ?? "")”?", item: $window.branchReleaseRequest) { request in
            Button("Release Branch", role: .destructive) { model.resolve(request, in: window) }
        } message: { request in
            Text(request.error.question)
        }
        .renameAlert($window.renameRequest)
        // A sidebar tip with a hidden sidebar has nowhere to show, and would keep every tip
        // after it in the group waiting. The sidebar's own appearing and disappearing cannot say
        // this: a collapsed column stays in the view tree. Tips show in the active window only, so
        // only that one speaks for the sidebar.
        .background { SidebarTipVisibility(window: window) }
        .alert("Archipel ran into a problem", item: problem) { _ in
            Button("OK") {}
        } message: { problem in
            Text(problem)
        }
        // Below everything presented above: a sheet takes its tint from the view it is attached to,
        // and attached outside this it would show the system accent instead of the island's color.
        .tint(window.selectedIsland?.tint.color)
        .environment(\.solidTint, window.selectedIsland?.tint.color ?? .accentColor)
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
                    if window.showsInspector == isCollapsed { window.showsInspector = !isCollapsed }
                }
                // Every way to toggle the inspector writes the flag: the tab row's button, the
                // menu bar and the palette.
                .background { ColumnFlagFollower { window.showsInspector } onChange: { applyInspectorVisibility() } }
                .onChange(of: isInspectorPresented) {
                    if !inspectorSplit.isAttached { window.showsInspector = isInspectorPresented }
                }
        } else {
            // No divider before the inspector: it sits on the same surface as the content, and the
            // gap around the pane cards already sets them apart.
            HStack(spacing: 0) {
                columns
                if window.showsInspector {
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
            SidebarView()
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
                WorktreeContentView(addProject: { window.isAddingProject = true }, cloneRepository: { window.cloneRepository() })
                    // The tab row replaces the title bar, so the content has to
                    // reach the top edge of the window.
                    .ignoresSafeArea(edges: .top)
                StatusBar()
            }
        }
        .splitColumn(sidebarSplit) { isCollapsed in
            if window.isSidebarCollapsed != isCollapsed { window.isSidebarCollapsed = isCollapsed }
        }
        .overlay { WindowSidebarToggle(window: window, split: sidebarSplit) }
        // Every way to toggle the sidebar ends up here: the buttons, the palette and the menu bar
        // all write the flag.
        .background { ColumnFlagFollower { window.isSidebarCollapsed } onChange: { applySidebarVisibility() } }
        // Without the item there is no one to say when AppKit moved the sidebar by itself.
        .onChange(of: columnVisibility) {
            if !sidebarSplit.isAttached { window.isSidebarCollapsed = columnVisibility == .detailOnly }
        }
    }

    @ViewBuilder
    private var inspector: some View {
        if window.worktreeOpenElsewhere != nil {
            // The worktree is open in the other window, inspector included. Saying here that
            // nothing is selected would contradict the sidebar.
            Color.clear
        } else if model.isGitAvailable {
            InspectorView(
                git: window.openWorktree.flatMap { model.gitState(for: $0.id) },
                tab: $window.inspectorTab,
                focusCommitMessage: $window.focusCommitMessageRequest,
                onOpenFile: { url, preview in model.openFile(url, window: window.id, preview: preview) },
                onOpenDiff: { path, staged, preview in model.openDiff(path: path, staged: staged, window: window.id, preview: preview) },
                onSwitchBranch: {
                    if let worktree = window.openWorktree { window.showBranches(of: worktree.id) }
                },
                // Only while the branch has its generated name. The inspector calls it in place of
                // publishing, and only for a branch without an upstream, which is `needsBranchName`.
                onPublishBranch: window.openWorktree?.isOnPlaceholderBranch == true ? {
                    if let worktree = window.openWorktree { window.requestBranchName(for: worktree.id, purpose: .publish) }
                } : nil,
                // Only for the project's own folder. One with a broken link to its repository is no plain folder.
                onCreateRepository: window.openWorktree?.isMain == true ? { createRepository() } : nil,
                // Read here, so the button comes and goes with the setting.
                onSuggestCommitMessage: model.settings.suggests(.commitMessages) ? { root, staged in
                    await model.suggestCommitMessage(root: root, staged: staged)
                } : nil,
                onTrash: { urls in window.closeFileTabs(under: urls) },
                onTrashRemotely: { try await RemoteTrash.trash($0, in: $1) },
                onProblem: { message in model.problem = message },
                changesAccessory: window.openWorktree.map { worktree in
                    AnyView(ReviewCommentsMenu(
                        root: worktree.path,
                        comments: model.reviewComments,
                        targets: model.reviewTargets(in: worktree),
                        onSend: { model.sendReviewComments(in: worktree.id, to: $0) },
                        onOpen: { model.openReviewComment($0, in: worktree.id, window: window.id) }
                    ))
                },
                pullRequestActions: window.openWorktree.map(pullRequestActions(for:))
            )
        } else {
            // The inspector starts git as soon as it is on screen, and without the developer
            // tools every git call brings up the system's install dialog.
            ContentUnavailableView {
                Label("Git Is Not Installed", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Branches, changes and worktrees need it. It comes with Apple's Command Line Tools.")
            } actions: {
                Button("Install") { DeveloperTools.install() }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        }
    }

    private func createRepository() {
        guard let project = model.project(ofWorktree: window.openWorktree?.id) else { return }
        Task {
            do {
                try await model.createRepository(in: project, window: window)
            } catch {
                model.problem = String(localized: "The repository couldn't be created. \(error.localizedDescription)")
            }
        }
    }

    /// The Pull Request tab's way to the worktree's agents, offered the way the sidebar's Fix
    /// Failing Checks is: the sessions that take prompts, and a new session of `promptAgent`.
    private func pullRequestActions(for worktree: Worktree) -> PullRequestActions {
        let worktreeID = worktree.id
        let agent = model.promptAgent(on: worktree.path.machineID)
        let destination = { (target: PullRequestSendTarget) -> AgentSendTarget in
            switch target {
            case .session(let id): .session(id)
            case .newSession: .newSession
            }
        }
        // Same condition as the archive button in the sidebar row.
        var archive: (@MainActor () -> Void)?
        if model.suggestsArchiving(worktree) {
            archive = { [model, window] in model.requestArchive(of: [worktree], in: window) }
        }
        var remove: (@MainActor () -> Void)?
        if worktree.path.isRemote, model.isMerged(worktree), !worktree.isMain {
            remove = { [window] in window.requestRemoval(of: [worktree]) }
        }
        var resolveConflicts: (@MainActor (PullRequestSendTarget) -> Void)?
        if model.settings.pullRequestFixesEnabled {
            resolveConflicts = { [model] target in model.resolveConflicts(in: worktreeID, to: destination(target)) }
        }
        return PullRequestActions(
            agentTargets: model.reviewTargets(in: worktree).map {
                PullRequestAgentTarget(id: $0.id, title: $0.title, symbolName: $0.symbolName)
            },
            newSessionTitle: agent.map { String(localized: "New \($0.displayName) Session") },
            isSendingFeedback: model.isSendingPullRequestFeedback(in: worktreeID),
            deliveredFeedback: model.feedbackDeliveries[worktreeID] ?? 0,
            send: { checks, threads, target in
                model.sendPullRequestFeedback(in: worktreeID, checks: checks, threads: threads, to: destination(target))
            },
            openURL: { url in model.openWebLink(url, in: worktreeID) },
            openFileAtLine: { url, line in
                // Asked for before opening: the editor claims the line as it loads the file.
                if let line { EditorReveal.request(url, line: line, column: nil) }
                model.openFile(url, in: worktreeID, preview: false)
            },
            archive: archive,
            remove: remove,
            sendsChecks: model.settings.pullRequestFixesEnabled,
            resolveConflicts: resolveConflicts
        )
    }

    /// Brings the split view to what the flag says. The flag is what is stored, like the
    /// inspector's, so the sidebar comes back the way it was left.
    private func applySidebarVisibility() {
        let release = holdPanes(for: .sidebar, of: sidebarSplit, collapsing: window.isSidebarCollapsed)
        if sidebarSplit.setCollapsed(window.isSidebarCollapsed, animated: !reduceMotion, completion: release) { return }
        columnVisibility = window.isSidebarCollapsed ? .detailOnly : .all
    }

    /// Holds the panes' content at one width while `column` slides. Call the returned closure when it is
    /// done.
    private func holdPanes(for column: WindowModel.LayoutColumn, of split: SplitColumn, collapsing: Bool) -> @MainActor () -> Void {
        guard !reduceMotion, let change = split.widthChange(collapsing: collapsing) else { return {} }
        let slide = window.holdPanes(for: column, changingBy: change)
        return { [window] in window.releasePanes(for: column, slide: slide) }
    }

    /// Slides the inspector's column the way the sidebar's does. The binding is brought along once
    /// the column has arrived: set earlier, SwiftUI would move the column itself, in one frame.
    private func applyInspectorVisibility() {
        let shows = window.showsInspector
        let release = holdPanes(for: .inspector, of: inspectorSplit, collapsing: !shows)
        let didApply = inspectorSplit.setCollapsed(!shows, animated: !reduceMotion) {
            release()
            // The flag as it is by now: another toggle may have turned the column around meanwhile.
            isInspectorPresented = window.showsInspector
        }
        if !didApply { isInspectorPresented = shows }
    }

    /// Not drawn anywhere in the window, but still what Mission Control and
    /// the Window menu show.
    private var windowTitle: String {
        guard let worktree = window.selectedWorktree else { return "Archipel" }
        let project = model.workspace.project(containingWorktree: worktree.id)?.name
        return [project, worktree.branch].compactMap(\.self).joined(separator: " - ")
    }

    private var closingFileName: String {
        if case .file(let url)? = window.tabAwaitingCloseDecision?.content { return url.lastPathComponent }
        return String(localized: "this file")
    }

    /// The problem alert comes up in one window only, and stays there while it is up.
    private var problem: Binding<String?> {
        Binding(
            get: { model.problemWindow === window ? model.problem : nil },
            set: { model.problem = $0 }
        )
    }

    private var projectAddingWorktree: Binding<Project?> {
        Binding(
            get: { window.addWorktreeProjectID.flatMap { model.workspace.project(id: $0) } },
            set: { window.addWorktreeProjectID = $0?.id }
        )
    }

    /// The worktree is looked up for every read, so a sheet whose worktree was removed meanwhile closes.
    private var branchNaming: Binding<BranchNaming?> {
        Binding(
            get: {
                window.branchNameRequest.flatMap { request in
                    model.workspace.worktree(id: request.worktreeID).map { BranchNaming(worktree: $0, purpose: request.purpose) }
                }
            },
            set: { window.branchNameRequest = $0.map { BranchNameRequest(worktreeID: $0.worktree.id, purpose: $0.purpose) } }
        )
    }

    private struct BranchNaming: Identifiable {
        var worktree: Worktree
        var purpose: BranchNameRequest.Purpose
        var id: Worktree.ID { worktree.id }
    }

    private var projectInSettings: Binding<Project?> {
        Binding(
            get: { window.projectSettingsID.flatMap { model.workspace.project(id: $0) } },
            set: { window.projectSettingsID = $0?.id }
        )
    }
}

/// A view of its own, because the flag starts the column's slide. Read in the window's body, it would
/// evaluate the whole window for the first frame.
private struct ColumnFlagFollower: View {
    let flag: () -> Bool
    let onChange: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: flag()) { onChange() }
    }
}

/// Separate for the same reason as `ColumnFlagFollower`.
private struct WindowSidebarToggle: View {
    let window: WindowModel
    let split: SplitColumn

    var body: some View {
        SidebarToggle(split: split, isCollapsed: window.isSidebarCollapsed) { window.isSidebarCollapsed.toggle() }
    }
}

/// Separate for the same reason as `ColumnFlagFollower`.
private struct SidebarTipVisibility: View {
    let window: WindowModel

    var body: some View {
        Color.clear
            .onChange(of: window.isActive ? !window.isSidebarCollapsed : nil, initial: true) { _, showsSidebar in
                if let showsSidebar { SidebarTips.sidebarVisibilityChanged(showsSidebar) }
            }
    }
}

#if DEBUG
// The inspector reaches for git, but the fixture paths do not exist, so no git process can start
// in them.
private func previewRoot(_ model: AppModel, width: CGFloat = 1280) -> some View {
    RootView(window: model.activeWindow)
        .environment(model)
        .frame(width: width, height: 800)
}

#Preview("Populated") {
    previewRoot(AppModel.preview())
}

#Preview("Populated, Dark") {
    previewRoot(AppModel.preview())
        .preferredColorScheme(.dark)
}

// The comments' way out of the Changes tab, for when no diff is open.
#Preview("Pending Review Comments") {
    let model = AppModel.preview()
    let _ = model.activeWindow.revealInspector(.changes)
    if let worktree = model.activeWindow.openWorktree {
        let _ = model.reviewComments.add(
            ReviewComment(path: "Sources/App.swift", staged: false, side: .new, line: 12, lineText: "let limit = 3", body: "Why three?"), in: worktree.path
        )
    }
    previewRoot(model)
}

// The window tiled to half a laptop screen: the panes share what the two columns leave them.
#Preview("Split in a Narrow Window") {
    previewRoot(PanePreviews.model(selecting: PanePreviews.split()), width: 900)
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

/// Hands the window its NSWindow once the view is in one, and puts it where it was. A closed window
/// is released, and reopening its place makes a new window with a new one of these.
private struct WindowRegistration: NSViewRepresentable {
    let window: WindowModel

    func makeNSView(context: Context) -> RegistrationView {
        RegistrationView(model: window)
    }

    func updateNSView(_ view: RegistrationView, context: Context) {}

    final class RegistrationView: NSView {
        private weak var model: WindowModel?

        init(model: WindowModel) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let model, let window, model.nsWindow !== window else { return }
            model.nsWindow = window
            model.isFramePlaced = false
            // A turn later, since this runs inside the view update that put the view into the
            // window. That is also the earliest a frame sticks: SwiftUI places every window after
            // the first itself, over a frame set from here right away.
            DispatchQueue.main.async { [weak model, weak window] in
                guard let model, let window, model.nsWindow === window else { return }
                model.app.placeFrame(of: model)
                // AppKit picks a first responder of its own for a new window, such as the sidebar.
                model.focusFocusedTab()
                // It may have become key before it had a model to say so to.
                if window.isKeyWindow { model.app.setActiveWindow(model.id) }
            }
        }
    }
}
