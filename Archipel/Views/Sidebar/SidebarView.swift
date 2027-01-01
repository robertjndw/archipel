import AgentKit
import AppKit
import ArchipelCore
import GitKit
import SwiftUI
import TipKit
import UISupport

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @State private var renaming: RenameTarget?
    @State private var removing: Worktree?
    @State private var islandEditor: IslandEditor.Mode?
    @State private var swipe = IslandSwipeState()
    @State private var peek = SidebarPeekModel()
    @State private var reorder = ProjectReorderState()
    @State private var revealer = SidebarRowRevealer()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A ZStack, not a Group: while the two lists cross-fade both are there, and a Group would
        // hand each of them its own copy of the header and the switcher below.
        ZStack {
            // Stays under the filter's list. Building it again on the way back held up the fade.
            IslandPager(state: swipe, isCovered: window.showsOnlyNeedsMe) { island in
                IslandList(
                    island: island,
                    selected: island.flatMap { window.place?.selectedWorktreeIDByIsland[$0.id] },
                    openElsewhere: window.worktreesOpenElsewhere(in: island),
                    rows: rows(of: .islands)
                )
            }
            if window.showsOnlyNeedsMe {
                NeedsMeList(rows: rows(of: .needsMe))
                    .transition(listSwap)
            }
        }
        .environment(\.sidebarDensity, model.settings.sidebarDensity)
        .animation(reduceMotion ? nil : Motion.disclosure, value: model.settings.sidebarDensity)
        .background { SidebarPeekKeyMonitor(peek: peek, model: window, revealer: revealer) }
        .background { MachinePresenceTracker(presence: window.machinePresence, store: model.remoteMachines) }
        .environment(peek)
        .onChange(of: window.selectedIsland?.id) { peek.close() }
        // The other list has other rows; a peek left on one of them would pop up there by itself.
        .onChange(of: window.showsOnlyNeedsMe) { peek.close() }
        // One place for every way to select a worktree that isn't a click on its row.
        .onChange(of: window.rowToReveal, initial: true) {
            guard let id = window.rowToReveal else { return }
            window.rowToReveal = nil
            revealer.revealSoon(id, in: window)
        }
        // Tips show in the active window only. TipKit shows each tip once, wherever it is attached.
        .popoverTip(window.isActive ? SidebarTips.group.currentTip as? PeekTip : nil, arrowEdge: .trailing)
        .tipViewStyle(CompactTipStyle())
        // The model keeps the counts current, but it's created before TipKit is configured, so
        // the initial values are set here.
        .onAppear { SidebarTips.workspaceChanged(model.workspace) }
        // Insets, not bars: as a bar the system draws a hairline across the sidebar next to the
        // header or the switcher whenever the pointer is over it.
        .safeAreaInset(edge: .top, spacing: 0) {
            SidebarHeader()
        }
        // Over the list instead of in the inset below, which would push a scrolled list up.
        .overlay(alignment: .bottom) { ArchiveNoticeView() }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Hidden rather than disabled: while the list spans every island there is no current one to move from.
            if !window.showsOnlyNeedsMe {
                IslandSwitcher()
                    .popoverTip(window.isActive ? SidebarTips.group.currentTip as? IslandSwipeTip : nil, arrowEdge: .top)
                    .tipViewStyle(CompactTipStyle())
                    .transition(switcherSwap)
                    // Its tip has no place while the filter takes the switcher away.
                    .onAppear { SidebarTips.islandSwitcherVisibilityChanged(true) }
                    .onDisappear { SidebarTips.islandSwitcherVisibilityChanged(false) }
            }
        }
        .islandSwipe(swipe, isEnabled: !window.showsOnlyNeedsMe)
        .sidebarDrops(to: model, window: window, reorder: reorder)
        .renameAlert($renaming)
        .sheet(item: $islandEditor) { mode in
            IslandEditor(mode: mode)
        }
        .sheet(item: $removing) { worktree in
            RemoveWorktreeSheet(worktree: worktree)
        }
    }

    /// The filter flips with no animation around it. Each transition brings its own, so only the
    /// lists' and the switcher's opacity move; animating the change itself would also animate the
    /// rows of the list coming in.
    private var listSwap: AnyTransition { .crossfade }

    /// The inset it leaves closes at once, under the cross-fading lists, while the switcher
    /// sinks a little and fades.
    private var switcherSwap: AnyTransition {
        reduceMotion ? .crossfade : .opacity.combined(with: .offset(y: 6)).animation(Motion.crossfade)
    }

    private func rows(of list: SidebarRows.List) -> SidebarRows {
        SidebarRows(
            list: list, window: window, peek: peek, revealer: revealer, reorder: reorder,
            renaming: $renaming, removing: $removing, islandEditor: $islandEditor
        )
    }
}

/// One island's page of the pager. Its neighbours are drawn with it while the sidebar moves
/// between them, each showing the worktree that island has selected.
///
/// What it shows is passed in. The workspace is written on every click and every title an agent
/// changes, and reading it here would evaluate every page again each time.
private struct IslandList: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let island: Island?
    let selected: Worktree.ID?
    let openElsewhere: Set<Worktree.ID>
    let rows: SidebarRows

    var body: some View {
        List(selection: rows.selection(showing: selected)) {
            ForEach(island?.projects ?? []) { project in
                Section(isExpanded: expansion(of: project)) {
                    let tint = (project.tint ?? island?.tint ?? .blue).color
                    ForEach(project.worktrees) { worktree in
                        rows.row(worktree, tint: tint, isSelected: worktree.id == selected, isOpenElsewhere: openElsewhere.contains(worktree.id))
                            .tag(worktree.id)
                            .contextMenu { rows.menu(for: worktree) }
                    }
                    let suggested = model.suggestedWorktrees(for: project)
                    if !suggested.isEmpty {
                        DetectedWorktreesRow(project: project, entries: suggested)
                    }
                } header: {
                    SidebarProjectHeader(project: project, renaming: rows.$renaming)
                }
            }
        }
        .revealsRows(of: island?.id, with: rows.revealer)
        .projectDragSource(island: island?.id)
        .sidebarDropTarget()
        // Here as well as on the sidebar: each page of the pager is a hosting view of its own,
        // which animations from outside do not reach.
        .animation(reduceMotion ? nil : Motion.disclosure, value: model.settings.sidebarDensity)
        // For Collapse and Expand All Projects, whose withAnimation stays in the header's hosting
        // view. The collapsed set rather than every flag in order, so a reorder or a new project,
        // which comes in expanded, is not animated by it.
        .animation(reduceMotion ? nil : Motion.disclosure, value: collapsedProjects(of: island))
        // Rows close up behind an archived worktree and make room for a restored one. Keyed on the
        // archive, and the modifier below on the worktrees, so that a project that comes, goes or
        // moves is not animated by either.
        .animation(reduceMotion ? nil : Motion.archive, value: archivedWorktrees(of: island))
        // Rows make room for a new worktree and close up behind a removed one.
        .modifier(ListMotion(animation: Motion.archive, value: WorktreeListing(island?.projects ?? []), isHeld: rows.reorder.lifted != nil) {
            $1.isSameProjectsWithOtherWorktrees(than: $0)
        })
        .modifier(ListMotion(animation: Motion.archive, value: suggestingProjects(of: island), isHeld: rows.reorder.lifted != nil) {
            $1.isChange(from: $0)
        })
        .accessibilityIdentifier("sidebar")
        .onDeleteCommand(perform: rows.removeSelection)
        .overlay {
            if let island, island.projects.isEmpty {
                ContentUnavailableView {
                    Label("No Projects", systemImage: "folder")
                } description: {
                    Text("Add a folder to \(island.name) to start running agents in it.")
                } actions: {
                    VStack(spacing: 8) {
                        // Glass and pill-shaped like the No Tabs actions; regular size, since only
                        // large glass buttons are capsules on their own and large crowds the sidebar.
                        Button("Add Project…") { window.isAddingProject = true }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                        // Quiet, so the sidebar's narrow width keeps one clear primary action.
                        Button("Clone Repository…") { window.cloneRepository() }
                            .buttonStyle(.link)
                            .controlSize(.small)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listContextMenu(window: window, islandEditor: rows.$islandEditor)
    }

    private func collapsedProjects(of island: Island?) -> Set<Project.ID> {
        Set((island?.projects ?? []).lazy.filter { !$0.isExpanded }.map(\.id))
    }

    private func archivedWorktrees(of island: Island?) -> Set<Worktree.ID> {
        Set((island?.projects ?? []).lazy.flatMap(\.archivedWorktrees).map(\.id))
    }

    private func suggestingProjects(of island: Island?) -> SuggestingProjects {
        // Left out until git has been asked, which is shortly after launch: the list should not move by
        // itself then.
        let known = (island?.projects ?? []).filter { model.gitWorktrees[$0.id] != nil }
        return SuggestingProjects(hasSuggestions: Dictionary(known.map { ($0.id, !model.suggestedWorktrees(for: $0).isEmpty) }) { first, _ in first })
    }

    private func expansion(of project: Project) -> Binding<Bool> {
        Binding(
            // A project folds to its header for as long as it is dragged, so that what moves and
            // the room the others make for it stay small. Only shown that way, never saved.
            get: { project.isExpanded && rows.reorder.lifted != project.id },
            set: { if rows.reorder.lifted != project.id { model.setProject(project.id, expanded: $0) } }
        )
    }
}

/// What needs the user across every island, grouped by island. It has no strip to swipe:
/// it is one list for all of them.
private struct NeedsMeList: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let rows: SidebarRows

    var body: some View {
        let needsMe = window.needsMeGroups()
        let selected = window.selectedWorktree?.id
        return List(selection: rows.selection(showing: selected)) {
            ForEach(needsMe) { group in
                Section {
                    ForEach(group.projects) { entry in
                        let tint = model.tint(of: entry.project).color
                        SidebarProjectHeader(project: entry.project, renaming: rows.$renaming)
                            .selectionDisabled()
                            .listRowSeparator(.hidden)
                        ForEach(entry.worktrees) { worktree in
                            rows.row(worktree, tint: tint, isSelected: worktree.id == selected, isOpenElsewhere: window.isOpenElsewhere(worktree.id))
                                .tag(worktree.id)
                                .contextMenu { rows.menu(for: worktree) }
                        }
                    }
                } header: {
                    NeedsMeIslandHeader(island: group.island)
                }
            }
        }
        .revealsRows(of: nil, with: rows.revealer)
        // An answered row closes up instead of vanishing from under the pointer.
        .animation(reduceMotion ? nil : Motion.archive, value: needsMe.flatMap(\.projects).flatMap(\.worktrees).map(\.id))
        .accessibilityIdentifier("sidebar")
        .onDeleteCommand(perform: rows.removeSelection)
        .overlay {
            if needsMe.isEmpty {
                ContentUnavailableView {
                    Label("Nothing Needs You", systemImage: "bell.slash")
                } description: {
                    Text("Sessions that wait for an answer or have a result you have not read show up here, from every island.")
                }
                .accessibilityIdentifier("sidebar.needsMe.empty")
                // Waits for the last row to be nearly gone, or it is drawn over it. With Reduce Motion
                // the row goes at once.
                .transition(reduceMotion ? .crossfade : .asymmetric(
                    insertion: .opacity.animation(Motion.crossfade.delay(0.2)), removal: .opacity.animation(Motion.hover)
                ))
            }
        }
        .listContextMenu(window: window, islandEditor: rows.$islandEditor)
    }
}

/// What the two lists have in common: their rows, and what a click, the keyboard and a right click do
/// with them.
private struct SidebarRows {
    enum List { case islands, needsMe }

    let list: List
    let window: WindowModel
    let peek: SidebarPeekModel
    let revealer: SidebarRowRevealer
    let reorder: ProjectReorderState
    @Binding var renaming: RenameTarget?
    @Binding var removing: Worktree?
    @Binding var islandEditor: IslandEditor.Mode?

    /// The stack looks redundant and is not. Xcode's canvas crashes inside SwiftUI's outline list
    /// (macOS 27.2) when a ForEach hands it a custom view or a helper's `some View` as the row.
    /// With an HStack on the outside it does not, so the return type has to say HStack, and the
    /// tag and the context menu are put on at the call sites.
    func row(_ worktree: Worktree, tint: Color, isSelected: Bool, isOpenElsewhere: Bool) -> HStack<some View> {
        HStack(spacing: 0) {
            ListedWorktree(
                worktree: worktree, tint: tint, isSelected: isSelected, isOpenElsewhere: isOpenElsewhere,
                list: list, peek: peek, removing: $removing, renaming: $renaming
            )
        }
    }

    /// Right-clicking a picked row acts on all picked rows. Any other row keeps its own menu, as in Finder.
    func menu(for worktree: Worktree) -> some View {
        ListedWorktreeMenu(worktree: worktree, removing: $removing)
    }

    /// A plain click selects a worktree as before. ⌘- and ⇧-click pick rows for the batch actions
    /// without changing what the window shows, since it can only show one of them.
    func selection(showing selected: Worktree.ID?) -> Binding<Set<Worktree.ID>> {
        Binding(
            get: {
                // Read so that the list is told again what is selected after a project drag, during
                // which it may have picked a row by itself (see ProjectReorderState).
                _ = reorder.selectionEpoch
                // Only what still has a row: removed or filtered-out picks must not keep a batch alive.
                let batch = window.multiSelectedWorktrees
                return batch.isEmpty ? Set([selected].compactMap(\.self)) : Set(batch.map(\.id))
            },
            set: { ids in
                guard !reorder.holdsSelection else { return }
                if ids.count > 1 {
                    window.sidebarSelection = ids
                } else {
                    window.sidebarSelection = []
                    // Deselecting down to nothing leaves the shown worktree selected, as before.
                    let picked = ids.first ?? selected
                    window.select(worktree: picked, keyboard: picked == selected || isMovedByKeys ? .browsing : .wentToTab)
                    // The row is under the pointer, and the arrow keys scroll by themselves.
                    window.rowToReveal = nil
                }
            }
        )
    }

    /// The arrows and typing a name move the list's selection from inside the key press.
    private var isMovedByKeys: Bool {
        switch NSApp.currentEvent?.type {
        case .keyDown, .keyUp, .flagsChanged: true
        default: false
        }
    }

    func removeSelection() {
        let batch = window.removableMultiSelection
        if !batch.isEmpty {
            window.requestRemoval(of: batch)
        } else if let worktree = window.selectedWorktree, !worktree.isMain,
                  // Delete is about the row the user is looking at, not one filtered out or collapsed away.
                  window.isListedInSidebar(worktree.id), window.readyForSheet() {
            removing = worktree
        }
    }
}

/// The row's content is read here, so that a change in one session doesn't evaluate the whole list
/// again.
private struct ListedWorktree: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let worktree: Worktree
    let tint: Color
    let isSelected: Bool
    let isOpenElsewhere: Bool
    let list: SidebarRows.List
    let peek: SidebarPeekModel
    @Binding var removing: Worktree?
    @Binding var renaming: RenameTarget?

    var body: some View {
        SidebarWorktreeRow(
            worktree: worktree,
            content: model.rowContent(for: worktree),
            sessions: model.sessionRows(for: worktree),
            isSelected: isSelected,
            tint: tint,
            removing: $removing,
            renaming: $renaming,
            isOpenElsewhere: isOpenElsewhere,
            opensPullRequests: true
        )
        .sidebarPeek(peek, worktree: worktree.id) { [window, list] in window.showsOnlyNeedsMe == (list == .needsMe) }
    }
}

/// A separate view, so that the picked rows aren't read where the list is built.
private struct ListedWorktreeMenu: View {
    @Environment(WindowModel.self) private var window
    let worktree: Worktree
    @Binding var removing: Worktree?

    var body: some View {
        let batch = window.multiSelectedWorktrees
        if batch.contains(where: { $0.id == worktree.id }) {
            SidebarBatchMenu(worktrees: batch)
        } else {
            SidebarWorktreeMenu(worktree: worktree, removing: $removing)
        }
    }
}

/// Which projects have the row about more worktrees on disk.
private struct SuggestingProjects: Equatable {
    let hasSuggestions: [Project.ID: Bool]

    func isChange(from old: Self) -> Bool {
        old.hasSuggestions.keys == hasSuggestions.keys && old != self
    }
}

/// Animates the list for one kind of change to its rows. On the list, because the rows below the one
/// that changes belong to its table, which an animation inside a row does not reach.
private struct ListMotion<Value: Equatable>: ViewModifier {
    let animation: Animation
    let value: Value
    /// While a project is dragged the list belongs to the drag, which measures its rows.
    let isHeld: Bool
    /// Whether going from the first value to the second is such a change. Not asked before the list
    /// has shown anything.
    let animates: (Value, Value) -> Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shown = Shown()

    /// A reference, so that noting what is on screen does not draw the list a second time.
    private final class Shown {
        var value: Value?
    }

    func body(content: Content) -> some View {
        content
            .animation(moves ? animation : nil, value: value)
            .onChange(of: value, initial: true) { _, value in shown.value = value }
    }

    private var moves: Bool {
        guard !reduceMotion, !isHeld, let old = shown.value else { return false }
        return animates(old, value)
    }
}

extension View {
    /// For the empty part of the list. Rows and project headers bring their own menus, which a
    /// list-wide selection menu would replace on the headers.
    fileprivate func listContextMenu(window: WindowModel, islandEditor: Binding<IslandEditor.Mode?>) -> some View {
        contextMenu {
            Button("Add Project…", systemImage: "folder.badge.plus") { window.isAddingProject = true }
            if window.app.settings.remoteMachinesEnabled {
                Button("Add Remote Project…", systemImage: RemoteMachinesFeaturePreview.symbolName) { window.addRemoteProject() }
            }
            Button("Clone Repository…", systemImage: "square.and.arrow.down.on.square") { window.cloneRepository() }
            Button("New Island…", systemImage: "plus.square.on.square") { islandEditor.wrappedValue = .create }
            Divider()
            ProjectsDisclosureButton()
        }
    }
}

/// Names the island a group of the "Needs Me" list belongs to, in its symbol and color.
private struct NeedsMeIslandHeader: View {
    let island: Island

    var body: some View {
        Label {
            Text(island.name)
        } icon: {
            // On the image itself: a sidebar gives a label's icon the accent color otherwise.
            Image(systemName: island.symbol)
                .foregroundStyle(island.tint.color)
        }
        .foregroundStyle(island.tint.color)
        .font(.subheadline.weight(.semibold))
        .accessibilityIdentifier("sidebar.needsMe.island")
    }
}

/// Collapses every project of the island, or expands them all again once none is open.
private struct ProjectsDisclosureButton: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let collapses = window.hasExpandedProjects
        Button(
            collapses ? "Collapse All Projects" : "Expand All Projects",
            systemImage: collapses ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
        ) {
            withAnimation(reduceMotion ? nil : Motion.disclosure) { window.setAllProjects(expanded: !collapses) }
        }
        .contentTransition(.symbolEffect(.replace))
        // Its own animation, since the state also flips when a single project is opened by hand.
        .animation(reduceMotion ? nil : Motion.disclosure, value: collapses)
        .help(collapses ? "Collapse All Projects" : "Expand All Projects")
        .disabled(window.selectedIsland?.projects.isEmpty ?? true)
    }
}

/// Sits in the strip next to the window buttons, where a toolbar would be, the way Xcode's navigator
/// and Finder's sidebar keep their controls up there.
private struct SidebarHeader: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.showsWindowButtons) private var showsWindowButtons
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Fixed slots, like toolbar items. Sized to their glyphs, the narrow collapse arrows and the
    /// wide badged folder end up with visibly uneven gaps.
    private static let slotWidth: CGFloat = 22

    var body: some View {
        // Counts every island, since the filter lists them all.
        let attention = model.workspaceAttention
        let waiting = attention.needsAttention
        HStack(spacing: 4) {
            // No title: the switcher at the bottom already names the island.
            Spacer(minLength: 0)
            Button {
                window.toggleNeedsMeFilter()
            } label: {
                Label("Show Only What Needs Me", systemImage: window.needsMeFilterSymbol)
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(window.showsOnlyNeedsMe ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .bounceOnArrival(of: waiting)
                    // The toggle runs outside any animation, and a content transition only plays
                    // inside one: without this the bell swaps and recolors in a single frame.
                    .animation(reduceMotion ? nil : Motion.disclosure, value: window.showsOnlyNeedsMe)
                    // No dot while filtering: the list already shows what's waiting.
                    .overlay(alignment: .topTrailing) {
                        StatusDot(summary: window.showsOnlyNeedsMe ? .zero : attention)
                            .offset(x: 3, y: -2)
                    }
            }
            .help(needsMeHelp(attention))
            // Beside the sidebar. Below the bell it would lie on the very rows it is about.
            .popoverTip(window.isActive ? SidebarTips.group.currentTip as? NeedsMeTip : nil, arrowEdge: .trailing)
            .tipViewStyle(CompactTipStyle())
            .accessibilityIdentifier("sidebar.needsMe")
            .accessibilityValue(needsMeValue(attention))
            .frame(width: Self.slotWidth)
            ProjectsDisclosureButton()
                .labelStyle(.iconOnly)
                .frame(width: Self.slotWidth)
                // Its target is the selected island, which the filtered list does not show.
                .disabled(window.showsOnlyNeedsMe)
            Button("Add Project", systemImage: "folder.badge.plus") { window.isAddingProject = true }
                .help("Add a folder to this island (⇧⌘O). Right-click to clone a repository instead.")
                .overlay(ContextMenuCatcher(menu: addMenu))
                // The badge shifts the drawn folder about 1.3pt right of and 0.3pt below the symbol's
                // center, which puts it close to the sidebar icon and below its neighbours.
                .offset(x: -1.5, y: -0.5)
                .disabled(window.showsOnlyNeedsMe)
                .frame(width: Self.slotWidth)
            // Room for `SidebarToggle`. The window draws it, not this row, so it can stay when
            // the sidebar slides away.
            Color.clear
                .frame(width: Self.slotWidth)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        // Monochrome like the buttons over Xcode's navigator; the accent color stays with the content.
        .foregroundStyle(.secondary)
        // The sidebar slides in and out underneath the window buttons, and these would cross them
        // on the way. They fade over the first points of that way instead, by where they are, so
        // it holds in both directions and stays in step with the slide.
        .visualEffect { [clearance = showsWindowButtons ? WindowButtons.trailingEdge(for: model.settings.paneStyle) : nil] content, proxy in
            content.opacity(Self.opacity(startingAt: proxy.frame(in: .global).minX, clearance: clearance))
        }
        // Leaves the window buttons their corner.
        .padding(.leading, showsWindowButtons ? WindowButtons.trailingEdge(for: model.settings.paneStyle) : 0)
        // Keeps the sidebar glyph 10pt from the edge; its slot is wider than the glyph.
        // `SidebarToggle.trailingInset` has to match.
        .padding(.trailing, 6.5)
        .frame(height: PaneTabBar.height)
    }

    private func addMenu(_ actions: MenuActions) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // The button is disabled while the list is filtered, and an AppKit overlay ignores that.
        let enabled = !window.showsOnlyNeedsMe
        menu.addItem(actions.item(String(localized: "Add Project…"), enabled: enabled) { [window] in window.isAddingProject = true })
        if model.settings.remoteMachinesEnabled {
            menu.addItem(actions.item(String(localized: "Add Remote Project…"), enabled: enabled) { [window] in window.addRemoteProject() })
        }
        menu.addItem(actions.item(String(localized: "Clone Repository…"), enabled: enabled) { [window] in window.cloneRepository() })
        return menu
    }

    /// 1 while the row starts where the window buttons end, 0 once it is `fade` points under them.
    private nonisolated static func opacity(startingAt minX: CGFloat, clearance: CGFloat?) -> Double {
        guard let clearance else { return 1 }
        let fade: CGFloat = 28
        return Double(min(1, max(0, 1 - (clearance - minX) / fade)))
    }

    /// What the dot stands for, the working ones left out.
    private func needsMeState(_ attention: AttentionSummary) -> String {
        var listed = attention
        listed.working = 0
        return listed.accessibilityDescription
    }

    private func needsMeValue(_ attention: AttentionSummary) -> String {
        guard !window.showsOnlyNeedsMe else { return String(localized: "On") }
        let state = needsMeState(attention)
        return state.isEmpty ? String(localized: "Off") : String(localized: "Off, \(state)")
    }

    private func needsMeHelp(_ attention: AttentionSummary) -> String {
        if window.showsOnlyNeedsMe { return String(localized: "Show everything again (⌥⌘U). ⇧⌘U jumps to the next waiting session.") }
        let action = String(localized: "Show what needs you, from every island, and jump to it (⌥⌘U)")
        let state = needsMeState(attention)
        return state.isEmpty ? action : String(localized: "\(state). \(action)")
    }
}

/// `NewSessionMenu` in the tab bar builds the same menu in AppKit. Change one, change the other.
enum NewSessionButtons {
    static func entries(
        model: AppModel, worktree: Worktree.ID, pane: Pane.ID? = nil, openSettings: OpenSettingsAction
    ) -> [SidebarMenuEntry] {
        let machine = model.machineID(ofWorktree: worktree)
        var entries: [SidebarMenuEntry] = model.enabledAgents.map { agent in
            let canStart = model.canStartSession(with: agent, on: machine)
            let item = SidebarMenuButton(
                title: String(localized: "New \(agent.displayName) Session"), symbol: agent.symbolName, isEnabled: canStart,
                help: canStart ? nil : model.missingCommandHint(for: agent, on: machine)
            ) {
                model.newSession(in: worktree, agent: agent, pane: pane)
            }
            guard let other = model.alternateInterface(for: agent, on: machine) else { return .button(item) }
            // For those who never hold Option, File > New Session In starts one the other way and a
            // tab's context menu moves a running session over.
            let alternate = SidebarMenuButton(
                title: String(localized: "New \(agent.displayName) Session in \(other.title)"), symbol: agent.symbolName, isEnabled: canStart
            ) {
                model.newSession(in: worktree, agent: agent, pane: pane, interface: other)
            }
            return .button(item, alternate: alternate)
        }
        let presets = model.presetsInMenuOrder
        if !presets.isEmpty {
            var items: [SidebarMenuEntry] = presets.map { entry in
                .button(SidebarMenuButton(
                    title: String(localized: "\(entry.agent.displayName): \(entry.preset.title)"), symbol: entry.agent.symbolName,
                    isEnabled: model.canStartSession(with: entry.agent, on: machine)
                ) {
                    model.newSession(in: worktree, agent: entry.agent, preset: entry.preset, pane: pane)
                })
            }
            items.append(.divider)
            items.append(.button(SidebarMenuButton(title: String(localized: "Edit Presets…")) {
                SettingsView.select(.agents)
                openSettings()
            }))
            entries.append(.divider)
            entries.append(.submenu(title: String(localized: "New Session with Preset"), symbol: "rectangle.stack", entries: items))
        }
        if model.settings.orchestratorEnabled {
            let canStart = model.canStartOrchestrator(on: model.machineID(ofWorktree: worktree))
            entries.append(.divider)
            entries.append(.button(SidebarMenuButton(
                title: String(localized: "New Orchestrator Run"), symbol: OrchestratorTab.symbolName, isEnabled: canStart,
                help: canStart ? nil : OrchestratorTab.unavailableHint
            ) {
                model.newOrchestratorRun(in: worktree)
            }))
        }
        return entries
    }
}

#if DEBUG
private struct SidebarPreview: View {
    @State var model: AppModel

    var body: some View {
        SidebarView()
            .listStyle(.sidebar)
            .previewEnvironment(model)
            .frame(width: 260, height: 640)
    }
}

#Preview("Populated") {
    SidebarPreview(model: .preview())
}

#Preview("Compact") {
    let model = AppModel.preview()
    model.settings.sidebarDensity = .compact
    return SidebarPreview(model: model)
}

#Preview("Spacious") {
    let model = AppModel.preview()
    model.settings.sidebarDensity = .spacious
    return SidebarPreview(model: model)
}

#Preview("Empty") {
    SidebarPreview(model: .emptyPreview())
}

#Preview("Collapsed projects") {
    var workspace = PreviewFixtures.workspace
    workspace.updateProject(id: PreviewFixtures.appProjectID) { $0.isExpanded = false }
    let model = AppModel(preview: workspace, activities: PreviewFixtures.activities)
    return SidebarPreview(model: model)
}

#Preview("Detected and missing worktrees") {
    let model = AppModel.preview()
    let worktrees = PreviewFixtures.root.appending(path: "orbit-worktrees", directoryHint: .isDirectory)
    model.gitWorktrees[PreviewFixtures.appProjectID] = [
        GitWorktreeEntry(path: worktrees.appending(path: "spike-graphql", directoryHint: .isDirectory), branch: "spike/graphql", isMain: false),
        GitWorktreeEntry(path: worktrees.appending(path: "detached", directoryHint: .isDirectory), branch: nil, isMain: false),
    ]
    model.missingWorktrees = [PreviewFixtures.fixWorktreeID]
    return SidebarPreview(model: model)
}

#Preview("Dark") {
    SidebarPreview(model: .preview())
        .preferredColorScheme(.dark)
}

// Blog is kept to its worktrees, Orbit has full access.
#Preview("Boundary") {
    SidebarPreview(model: .boundaryPreview())
}

#Preview("Boundary, dark") {
    SidebarPreview(model: .boundaryPreview())
        .preferredColorScheme(.dark)
}
#endif
