import ArchipelCore
import GitKit
import RemoteFolderKit
import RemoteKit
import SwiftUI
import UISupport

/// A project's section header: its icon in the project color, its name, and at the trailing edge either
/// the add button (on hover) or, while collapsed, whatever its hidden rows would be signalling.
struct SidebarProjectHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let project: Project
    @Binding var renaming: RenameTarget?
    @Environment(\.sidebarDensity) private var density
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.projectReorder) private var reorder
    @State private var isHovered = false
    /// True from a press on the header until the pointer next moves with no button down.
    @State private var isPressed = false
    @State private var isOverAddButton = false
    @State private var pressMonitor: Any?

    var body: some View {
        let summary = attentionSummary(of: project, activities: model.activities)
        HStack(spacing: 8) {
            // The rows' icon column, so a worktree sits exactly one indent step right of its project.
            ProjectIconView(project: project, size: density.projectIconSize)
                // For its worktrees, whose rows are not there to play it while it is collapsed. Not
                // a light around the header: its content runs wider than a row's card, which would
                // cut through the badge at the trailing edge.
                .statusSpot(model.projectPulses[project.id], diameter: density.projectIconSize + 12)
                .frame(width: SidebarWorktreeRow.iconColumnWidth)
            // Primary, unlike a plain section title: the project is an item with an icon of its
            // own, the way a project or an account heads its group in Xcode and Mail. As the
            // label color and not the primary style, which comes out empty in the image a header
            // drag carries: that would be a bare icon following the pointer.
            Text(project.name)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color(nsColor: .labelColor))
                .lineLimit(1)
                .truncationMode(.tail)
                .accessibilityIdentifier("sidebar.project")
            if project.folderURL.isRemote {
                MachineGlyph(isAway: isAway)
                    .imageScale(.small)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help(machineDescription)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(machineDescription)
                    .accessibilityIdentifier("sidebar.project.machine")
            }
            // Once per project rather than on every row: the boundary is set per project or
            // island, so all its worktrees share it. Beside the name, where it travels with the
            // title and stays clear of the trailing slot the add button and badges take turns in.
            if model.settings.worktreeBoundariesEnabled, !project.folderURL.isRemote, model.boundary(of: project) == .worktreeOnly {
                Image(systemName: "lock.fill")
                    .imageScale(.small)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .help(Boundary.projectDescription)
                    .accessibilityLabel(Boundary.projectDescription)
                    .accessibilityIdentifier("sidebar.project.boundary")
            }
            Spacer(minLength: 4)
            trailing(summary: summary)
        }
        .padding(.vertical, density.projectHeaderPadding)
        // Section headers sit a few points further left than rows; this lines the columns up.
        .padding(.leading, SidebarWorktreeRow.headerAlignmentInset)
        .contentShape(.rect)
        // A drag passing over reports that it came but never that it left, which would leave
        // the hover controls of every header on its way showing.
        .onHover { hovered in
            isHovered = hovered && reorder?.lifted == nil
            watchForPress(isHovered)
        }
        // The list keeps the mouse-up of a press to itself, so the press counts as over when the
        // pointer moves again with no button down.
        .onContinuousHover { phase in
            if case .active = phase, isPressed, NSEvent.pressedMouseButtons == 0 { isPressed = false }
        }
        .onChange(of: reorder?.lifted) {
            isHovered = false
            watchForPress(false)
        }
        .onDisappear { watchForPress(false) }
        // Gone at once on a press: a fade would still be in the picture a drag takes.
        .animation(reduceMotion || isPressed ? nil : Motion.hover, value: showsHoverControls)
        .animation(reduceMotion ? nil : Motion.status, value: summary)
        .contextMenu { SidebarProjectMenu(project: project, renaming: $renaming) }
        // The menu is built before it opens, so the remote has to be known by then. Projects
        // already read are skipped, so calling this from every header is cheap.
        .task(id: project.id) { model.refreshProjectRemotes() }
        // Dragged along the list, it reorders the projects; see ProjectReorderDrop.
        .projectDragHandle(project.id)
        .accessibilityElement(children: .contain)
        .accessibilityValue(showsCollapsedSignal ? summary.accessibilityDescription : "")
        .accessibilityActions {
            // VoiceOver can't hover, so it gets the add button as an action instead.
            if canAddWorktree {
                Button("Add Worktree") { window.addWorktreeProjectID = project.id }
            }
            ProjectOrderActions(project: project.id)
        }
    }

    private var machine: Machine? { model.machine(of: project) }

    private var isAway: Bool { window.machinePresence.isAway(project.folderURL.machineID) }

    private var machineDescription: String {
        guard let machine else { return String(localized: "The machine of this project isn't in Archipel anymore. Add it again to open the project.") }
        // Before the connection: it is why there is none, and why there is no Connect in the menu.
        guard model.settings.remoteMachinesEnabled else { return String(localized: "On \(machine.name). Remote Machines is turned off in Settings.", comment: "The machine a project is on") }
        guard isAway else { return String(localized: "On \(machine.name)", comment: "The machine a project is on") }
        let state = String(localized: "\(machine.name) isn't connected", comment: "The machine a project is on")
        guard let error = model.remoteMachines.reach(of: machine.id).error else { return state }
        return state + ". " + error.localizedDescription
    }

    private var showsHoverControls: Bool { isHovered && !isPressed }

    /// The image a header drag carries is a picture of the header as it is when the drag begins,
    /// with the pointer over it, so the add button would be in that picture. It goes on the press
    /// instead, which is the last thing seen before the list takes over the mouse. A press on the
    /// button itself leaves it alone.
    private func watchForPress(_ watches: Bool) {
        if let pressMonitor { NSEvent.removeMonitor(pressMonitor) }
        pressMonitor = nil
        isPressed = false
        guard watches else { return }
        pressMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            if !isOverAddButton { isPressed = true }
            return event
        }
    }

    private var canAddWorktree: Bool { model.canAddWorktree(to: project) }

    private var isCreatingWorktree: Bool { model.placeholderCreations.contains(project.id) }

    /// The "Needs Me" list ignores collapsing and lists the project's waiting rows right below this
    /// header, so a summary of hidden rows would only repeat them.
    private var showsCollapsedSignal: Bool {
        !project.isExpanded && !window.showsOnlyNeedsMe
    }

    /// Both states stay in the tree, stacked in one slot and cross-faded, so the project name does
    /// not re-truncate under the pointer when the add button appears.
    private func trailing(summary: AttentionSummary) -> some View {
        ZStack(alignment: .trailing) {
            collapsedSignal(summary: summary)
                .inStatusColumn()
                .opacity(showsHoverControls || isCreatingWorktree ? 0 : 1)
            // New Worktree has no sheet to show its progress, and git can take a few seconds to
            // fetch the base, so the slot the add button lives in says that it is coming.
            if isCreatingWorktree {
                OrbitIndicator()
                    .controlSize(.mini)
                    .inStatusColumn()
                    .help("Creating a worktree in \(project.name)")
            }
            Button("Add Worktree", systemImage: "plus") { window.addWorktreeProjectID = project.id }
                // Also while hidden: full keyboard access would otherwise stop on a button nobody can see.
                .disabled(!canAddWorktree || !isHovered)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                // Drawn like the disclosure chevron beside it: same gray, same stroke weight, and a
                // gap so the two read as separate buttons. Gray also matches the buttons above the sidebar.
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
                .help("Add a worktree to \(project.name)")
                .opacity(showsHoverControls && !isCreatingWorktree ? 1 : 0)
                .allowsHitTesting(isHovered && !isCreatingWorktree)
                .onHover { isOverAddButton = $0 }
                // Hidden from accessibility even while hovered. Otherwise SwiftUI merges its name
                // into the title's label ("fixture, Add Worktree"). The header's action covers it.
                .accessibilityHidden(true)
        }
        // Creating starts and ends with no animation around it, from the menu or from git.
        .animation(reduceMotion ? nil : Motion.hover, value: isCreatingWorktree)
    }

    @ViewBuilder
    private func collapsedSignal(summary: AttentionSummary) -> some View {
        // Expanded, the rows say all of this themselves.
        if showsCollapsedSignal {
            if let signal = summary.dominant {
                SidebarAttentionBadge(signal: signal)
            } else if project.worktrees.count > 1 {
                Text(project.worktrees.count, format: .number)
                    .font(.caption)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(project.worktrees.count)))
                    .animation(reduceMotion ? nil : Motion.change, value: project.worktrees.count)
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel("\(project.worktrees.count) worktrees")
            }
        }
    }
}

/// Only the moves that can happen; a disabled action is just noise in the rotor. A view of its own for
/// the same reason as the menu below.
private struct ProjectOrderActions: View {
    @Environment(AppModel.self) private var model
    let project: Project.ID

    var body: some View {
        if model.canMoveProject(project, by: -1) {
            Button("Move Up") { model.moveProject(project, by: -1) }
        }
        if model.canMoveProject(project, by: 1) {
            Button("Move Down") { model.moveProject(project, by: 1) }
        }
    }
}

/// A project's context menu. A view of its own, so that the header isn't drawn again for things only
/// the menu reads, such as the other islands.
private struct SidebarProjectMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let project: Project
    @Binding var renaming: RenameTarget?

    var body: some View {
        let canAddWorktree = model.canAddWorktree(to: project)
        if let machine = connectableMachine {
            Button("Connect", systemImage: RemoteMachinesFeaturePreview.symbolName) { window.connect(to: machine) }
            Divider()
        }
        Button("New Worktree", systemImage: "plus.square.dashed") { model.startPlaceholderWorktree(in: project, window: window.id) }
            .disabled(!canAddWorktree || model.placeholderCreations.contains(project.id))
        Button("Add Worktree…", systemImage: "plus") { window.addWorktreeProjectID = project.id }
            .disabled(!canAddWorktree)
        if !project.dismissedWorktreePaths.isEmpty {
            Button("Show Dismissed Worktrees", systemImage: "eye") { model.restoreDismissedWorktrees(in: project.id) }
        }
        if !project.archivedWorktrees.isEmpty {
            Button("Show Archive…", systemImage: "archivebox") { model.showArchive() }
        }
        Divider()
        Button("Rename…", systemImage: "pencil") {
            renaming = RenameTarget(kind: .project(project.id), name: project.name)
        }
        Button("Project Settings…", systemImage: "gearshape") { window.openProjectSettings(project.id) }
        Divider()
        let missingMain = project.worktrees.first { $0.isMain && model.missingWorktrees.contains($0.id) }
        // The panel it opens shows the folders of this Mac.
        if let missingMain, !project.folderURL.isRemote {
            // The repository itself was moved, which is fixed here rather than by re-adding it.
            Button("Locate Folder…", systemImage: "questionmark.folder") { model.locateFolder(of: missingMain.id) }
        }
        FolderActions(folder: project.folderURL, isMissing: missingMain != nil)
        if let remote = model.projectRemotes[project.id], let url = remote.webURL {
            Button(SidebarProjectHeader.openRepositoryTitle(on: remote.forge), systemImage: "globe") {
                model.openWebLink(url, in: project.worktrees.first(where: \.isMain)?.id)
            }
        }
        Divider()
        orderButtons
        // The project's own island, not the selected one: the "Needs Me" list shows projects of every island.
        let home = model.workspace.island(containingProject: project.id)?.id
        let others = model.workspace.islands.filter { $0.id != home }
        if !others.isEmpty {
            Divider()
            Menu("Move to Island", systemImage: "arrow.right.square") {
                ForEach(others) { island in
                    Button(island.name, systemImage: island.symbol) {
                        model.moveProject(project.id, to: island.id)
                    }
                }
            }
        }
        Divider()
        Button("Remove Project…", systemImage: "trash", role: .destructive) {
            // Presented by the window. With a dialog on each header, SwiftUI built the message on every
            // redraw, and that looks up the processes of all the project's sessions.
            window.projectAwaitingRemoval = project
        }
    }

    /// Dragging a header in the sidebar does the same; these work without a pointer.
    @ViewBuilder
    private var orderButtons: some View {
        Button("Move Up", systemImage: "arrow.up") { model.moveProject(project.id, by: -1) }
            .disabled(!model.canMoveProject(project.id, by: -1))
        Button("Move Down", systemImage: "arrow.down") { model.moveProject(project.id, by: 1) }
            .disabled(!model.canMoveProject(project.id, by: 1))
    }

    /// Nil while there is nothing to do about the connection.
    private var connectableMachine: Machine? {
        guard model.settings.remoteMachinesEnabled, let machine = model.machine(of: project) else { return nil }
        switch model.remoteMachines.reach(of: machine.id) {
        case .retrying, .disconnected: return machine
        case .connecting, .connected: return nil
        }
    }
}

extension SidebarProjectHeader {
    static func openRepositoryTitle(on forge: Forge) -> String {
        if let name = forge.name {
            String(localized: "Open Repository on \(name)", comment: "Project menu item; the name is a site such as GitHub or GitLab")
        } else {
            String(localized: "Open Repository Website", comment: "Project menu item for a host the app doesn't recognize")
        }
    }
}

private extension AppModel {
    func machine(of project: Project) -> Machine? {
        guard let id = project.folderURL.machineID else { return nil }
        return remoteMachines.machines.first { $0.id == id }
    }

    /// The sheet needs git and the repository's folder; without either it could only fail.
    func canAddWorktree(to project: Project) -> Bool {
        isGitAvailable && !isPrimaryCheckoutMissing(of: project)
    }
}

private extension View {
    /// In line with the worktrees' status glyphs, so a signal doesn't jump sideways when the project
    /// is collapsed.
    func inStatusColumn() -> some View {
        frame(minWidth: SidebarWorktreeRow.statusWidth)
            .padding(.trailing, SidebarWorktreeRow.headerStatusInset)
    }
}

#if DEBUG
private enum ProjectHeaderSamples {
    static let root = PreviewFixtures.root

    static let unreadSession = Session(title: "Claude Code", agent: .claude)
    static let workingSession = Session(title: "Codex", agent: .codex)

    static let waiting = {
        var project = PreviewFixtures.appProject
        project.isExpanded = false
        return project
    }()
    static let unread = Project(
        name: "Blog",
        folderURL: root.appending(path: "blog", directoryHint: .isDirectory),
        isExpanded: false,
        worktrees: [Worktree(path: root.appending(path: "blog", directoryHint: .isDirectory), branch: "main", isMain: true, sessions: [unreadSession])],
        tint: .orange
    )
    static let working = Project(
        name: "Infra",
        folderURL: root.appending(path: "infra", directoryHint: .isDirectory),
        isExpanded: false,
        worktrees: [Worktree(path: root.appending(path: "infra", directoryHint: .isDirectory), branch: "main", isMain: true, sessions: [workingSession])],
        tint: .teal,
        icon: .symbol("server.rack")
    )
    static let quiet = Project(
        name: "Design System Tokens and Component Library",
        folderURL: root.appending(path: "tokens", directoryHint: .isDirectory),
        isExpanded: false,
        worktrees: ["main", "feat/dark-mode", "fix/contrast"].map {
            Worktree(path: root.appending(path: "tokens-\($0)", directoryHint: .isDirectory), branch: $0, isMain: $0 == "main")
        },
        tint: .purple
    )
    static let expanded = PreviewFixtures.blogProject

    static let projects = [waiting, unread, working, quiet, expanded]

    static func model() -> AppModel {
        var activities = PreviewFixtures.activities
        activities[unreadSession.id] = SessionActivity(status: .finished, unread: true, completedTurn: true)
        activities[workingSession.id] = SessionActivity(status: .working)
        return AppModel(preview: Workspace(islands: [Island(name: "Work", projects: projects)]), activities: activities)
    }
}

private struct ProjectHeadersPreview: View {
    @State private var model = ProjectHeaderSamples.model()

    var body: some View {
        List {
            ForEach(ProjectHeaderSamples.projects) { project in
                Section(isExpanded: .constant(project.isExpanded)) {
                    Text("Worktree").padding(.leading, SidebarWorktreeRow.indent)
                } header: {
                    SidebarProjectHeader(project: project, renaming: .constant(nil))
                }
            }
        }
        .listStyle(.sidebar)
        .previewEnvironment(model)
    }
}

// Collapsed headers show, in order: a waiting count, an unread dot, a spinner, a worktree count.
#Preview("Comfortable") {
    ProjectHeadersPreview()
        .frame(width: 260, height: 300)
}

#Preview("Compact") {
    ProjectHeadersPreview()
        .environment(\.sidebarDensity, .compact)
        .frame(width: 260, height: 260)
}

#Preview("Spacious") {
    ProjectHeadersPreview()
        .environment(\.sidebarDensity, .spacious)
        .frame(width: 260, height: 340)
}

#Preview("Dark") {
    ProjectHeadersPreview()
        .frame(width: 260, height: 300)
        .preferredColorScheme(.dark)
}

// Blog and the long name are kept to their worktrees and show the lock; Orbit has full access.
#Preview("Boundary") {
    let model = AppModel.boundaryPreview()
    var long = ProjectHeaderSamples.quiet
    long.boundary = .worktreeOnly
    long.isExpanded = true
    return List {
        ForEach(model.workspace.islands[0].projects + [long]) { project in
            Section(isExpanded: .constant(true)) {
                Text("Worktree").padding(.leading, SidebarWorktreeRow.indent)
            } header: {
                SidebarProjectHeader(project: project, renaming: .constant(nil))
            }
        }
    }
    .listStyle(.sidebar)
    .previewEnvironment(model)
    .frame(width: 260, height: 240)
}

/// Orbit is on a connected machine and Blog on one that is away, with its rows dimmed.
private struct RemoteProjectsPreview: View {
    @State private var model = AppModel.remotePreview()

    var body: some View {
        List {
            ForEach(model.workspace.islands[0].projects) { project in
                Section(isExpanded: .constant(true)) {
                    ForEach(project.worktrees) { worktree in
                        HStack(spacing: 0) {
                            SidebarWorktreeRow(
                                worktree: worktree, content: model.rowContent(for: worktree), sessions: [], isSelected: false, tint: .blue,
                                removing: .constant(nil), renaming: .constant(nil)
                            )
                        }
                    }
                } header: {
                    SidebarProjectHeader(project: project, renaming: .constant(nil))
                }
            }
        }
        .listStyle(.sidebar)
        .previewEnvironment(model)
        .frame(width: 280, height: 320)
    }
}

#Preview("Remote") { RemoteProjectsPreview() }

#Preview("Remote, dark") { RemoteProjectsPreview().preferredColorScheme(.dark) }
#endif
