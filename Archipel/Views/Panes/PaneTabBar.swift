import AgentKit
import AppKit
import ArchipelCore
import EditorUI
import InspectorUI
import RemoteFolderKit
import SwiftUI
import TipKit
import UISupport

/// The tab row of one pane. With the window's own title bar gone this is the
/// top edge of the content area, so the first and last pane also carry the
/// controls that would otherwise sit in a toolbar.
///
/// The row is part of the pane, not of the window: it takes the color of what
/// the pane shows and has no line under it, so row and content read as one
/// surface. Only the focused pane's selected tab gets glass.
private typealias TabSlot = ReorderDifference<ArchipelCore.Tab.ID, ReorderableSingleCollectionIdentifier>.Destination.Position

/// The row is reused when the window switches to another worktree. SwiftUI leaks any view with a
/// reorder container once it has been hit-tested (macOS 27.3), so making a new row for each switch
/// leaked about a thousand objects every time.
struct PaneTabBar: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let worktree: Worktree
    let pane: Pane
    let isFocused: Bool
    /// The first pane, which is the one that can end up under the window buttons.
    let isLeading: Bool
    /// The color of what the pane shows, which the row is filled with.
    let background: Color
    @State private var renaming: RenameTarget?
    /// While the pointer is in the bar, tabs keep the width they had for this many tabs, so the
    /// next close button lands under the pointer (Safari does the same). Cleared on leave.
    ///
    /// Set on hover, not in `onChange` after a close: that runs a frame late, so the tabs would
    /// start to widen, snap back, and flicker their truncated titles.
    @State private var frozenTabCount: Int?
    @State private var isPointerInRow = false
    @State private var insertion = InsertionPoint()
    @State private var shown = ShownPane()
    /// Whether a tab drag started in this row and has not ended yet, see `tabDrag`.
    @State private var isDragSource = false
    @State private var scrollPosition = ScrollPosition()
    @State private var scroll = HorizontalScroll()
    /// Where the mouse wheel is scrolling the row to. Further notches add to this and not to the
    /// offset, which is still on its way there.
    @State private var wheelTarget: CGFloat?

    static let height: CGFloat = 36
    /// Below this a tab stops shrinking and the row scrolls instead. It leaves the icon, the
    /// status glyph and a few characters of title, and three tabs still fit in a pane of half a
    /// default window (about 370pt).
    static let minimumTabWidth: CGFloat = 100
    /// Fits a long title plus the badges and a dev server link.
    static let maximumTabWidth: CGFloat = 240
    private static let tabSpacing: CGFloat = 2
    /// Inside the scroll view, so the selected tab's glass shadow is not clipped.
    private static let rowInset = EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// With one pane there is nothing to tell apart, so it always reads as active.
    private var isActive: Bool { isFocused || worktree.panes.count == 1 }

    /// Not one from another window: a tab stays with its worktree, and that is not this one.
    private var acceptsTabs: Bool { model.tabDrag == nil || model.tabDrag?.window == window.id }

    /// ⌘R is Reload Page while a web tab has the focus.
    private var isReloadKey: Bool {
        if case .web? = worktree.focusedPane?.selectedTab?.content { true } else { false }
    }

    fileprivate static let controlSpacing: CGFloat = 6

    /// True while the row switches to another pane. The tabs are different ones then, not the old ones
    /// moved or closed, so nothing should animate.
    private var isNewToRow: Bool { shown.pane != pane.id }

    /// Tabs share the row evenly, clamped to the min and max width. Leftover space stays empty.
    /// Without the cap a single tab stretches across the pane and looks like a title bar.
    ///
    /// `rowWidth` is the width of the scrolling part of the row.
    private func tabWidth(in rowWidth: CGFloat) -> CGFloat {
        let count = CGFloat(max(pane.tabs.count, isNewToRow ? 0 : frozenTabCount ?? 0, 1))
        let available = rowWidth - Self.rowInset.leading - Self.rowInset.trailing - Self.tabSpacing * (count - 1)
        return min(Self.maximumTabWidth, max(Self.minimumTabWidth, (available / count).rounded(.down)))
    }

    /// Scrolls the row until the selected tab is fully visible. Scrolling to the tab's id would stop at
    /// the tab's edge, which leaves the room after the last tab out of view and the edge fade over the tab.
    private func revealSelection(from offset: CGFloat) {
        let rowWidth = shown.rowWidth
        guard rowWidth > 0, let index = pane.tabs.firstIndex(where: { $0.id == pane.selectedTab?.id }) else { return }
        let row = TabRowLayout(
            rowWidth: rowWidth, tabWidth: tabWidth(in: rowWidth), tabCount: pane.tabs.count,
            spacing: Self.tabSpacing, inset: Self.rowInset.leading, fade: TabRowEdgeFade.width
        )
        let target = row.offset(showing: index, from: offset)
        if target != offset { scrollPosition.scrollTo(x: target) }
    }

    /// Parent folder for file and diff tabs whose names clash, like Xcode and VS Code show it.
    /// Tabs with a unique name aren't in the result.
    private var subtitles: [ArchipelCore.Tab.ID: String] {
        let paths: [(id: ArchipelCore.Tab.ID, path: String, staged: Bool?)] = pane.tabs.compactMap { tab in
            switch tab.content {
            case .file(let url): (tab.id, url.pathOnItsMachine, nil)
            case .diff(let path, let staged): (tab.id, path, staged)
            case .session, .web, .orchestrator: nil
            }
        }
        let byName = Dictionary(grouping: paths) { ($0.path as NSString).lastPathComponent }
        var result: [ArchipelCore.Tab.ID: String] = [:]
        for group in byName.values where group.count > 1 {
            for entry in group {
                // Staged and working tree diffs of the same file have the same folder, so show
                // the side instead.
                let sameDiffTwice = entry.staged != nil
                    && group.contains { $0.id != entry.id && $0.staged != nil && $0.path == entry.path }
                if sameDiffTwice, let staged = entry.staged {
                    result[entry.id] = staged ? String(localized: "Staged") : String(localized: "Working Tree")
                } else {
                    let folder = ((entry.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
                    if !folder.isEmpty { result[entry.id] = folder }
                }
            }
        }
        return result
    }

    var body: some View {
        let isNewToRow = isNewToRow
        let animates = !reduceMotion && !isNewToRow
        HStack(spacing: Self.controlSpacing) {
            // Read during layout instead of measured into state. State arrives a frame late, so
            // while the pane width animated (sidebar sliding) the tabs lagged a frame behind, and
            // the scroll view positioned a full row from the stale width, which made the tabs jump.
            GeometryReader { geometry in
                let rowWidth = geometry.size.width
                let tabWidth = tabWidth(in: rowWidth)
                let _ = shown.rowWidth = rowWidth
                ScrollView(.horizontal) {
                    let subtitles = subtitles
                    HStack(spacing: Self.tabSpacing) {
                        ForEach(pane.tabs) { tab in
                            TabButton(
                                tab: tab,
                                session: session(of: tab),
                                isRemote: worktree.path.isRemote,
                                subtitle: subtitles[tab.id],
                                isSelected: tab.id == pane.selectedTab?.id,
                                isActive: isActive,
                                room: TabRoom(width: tabWidth)
                            )
                            .frame(width: tabWidth)
                            .anchorPreference(key: TabFrames.self, value: .bounds) { [tab.id: $0] }
                            .transition(reduceMotion ? .fadeIn : .tab)
                            .contextMenu { TabMenu(tab: tab, pane: pane, worktree: worktree, renaming: $renaming) }
                            .modifier(TabDropTarget(tab: tab))
                            // Not on the whole row: its empty part should still move the window.
                            .blocksWindowDrag()
                        }
                        .reorderable()
                    }
                    // The drag and reorder containers below give the row accessibility of its own. With
                    // no element to hold it, SwiftUI folds it into the first tab, which then reports
                    // the whole row's frame, and a click on its center lands on another tab.
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Tabs")
                    // Left-aligns the tabs and makes the empty area part of the drop target, so a tab dropped
                    // there is added at the end. Has to come before the containers.
                    .frame(minWidth: max(0, rowWidth - Self.rowInset.leading - Self.rowInset.trailing), alignment: .leading)
                    // Without a shape the empty area doesn't accept drops. Only added during a tab drag, because
                    // that area is also used to move the window.
                    .background { if model.tabDrag != nil { Color.clear.contentShape(.rect) } }
                    .reorderContainer(for: ArchipelCore.Tab.self, isEnabled: acceptsTabs) { difference in
                        insertion.slot = nil
                        Self.move(difference.sources, to: difference.destination.position, in: pane, of: model)
                    }
                    .dragContainer(for: TabDragItem.self) { ids in ids.map(TabDragItem.init) }
                    // The tabs' paste targets get in the way of a tab drag, see TabDropTarget.
                    .onDragSessionUpdated { session in
                        switch session.phase {
                        case .initial, .active, .ending: isDragSource = true
                        default: isDragSource = false
                        }
                        model.tabDrag = isDragSource ? TabDrag(window: window.id, tab: session.draggedItemIDs(for: ArchipelCore.Tab.ID.self).first) : nil
                    }
                    // reorderContainer only handles this pane's tabs. This picks up tabs
                    // dragged in from other panes.
                    //
                    // Don't capture `self` here. The reorder container puts this closure into the environment of
                    // the tabs, and SwiftUI keeps that alive after the row is gone (macOS 27.3).
                    .dropDestination(for: TabDragItem.self, isEnabled: acceptsTabs) { [model, pane, insertion] items, session in
                        let foreign = items.map(\.id).filter { id in !pane.tabs.contains { $0.id == id } }
                        // Taking the last tab of a pane removes that pane and its row, whose
                        // drag session then never reports its end. The drag is over here.
                        model.tabDrag = nil
                        insertion.slot = nil
                        Self.move(foreign, to: session.reorderDestination(for: ArchipelCore.Tab.self)?.position ?? .end, in: pane, of: model)
                    }
                    // One tick per slot the insertion point passes through, never while it stays put.
                    .onDropSessionUpdated { session in
                        let slot = session.reorderDestination(for: ArchipelCore.Tab.self)?.position
                        guard slot != insertion.slot else { return }
                        if case .active = session.phase, insertion.slot != nil, slot != nil { Haptics.alignment() }
                        insertion.slot = slot
                    }
                    .backgroundPreferenceValue(TabFrames.self) { frames in
                        GeometryReader { geometry in
                            if let id = pane.selectedTab?.id, let anchor = frames[id] {
                                let frame = geometry[anchor]
                                SelectionCapsule(isActive: isActive)
                                    .frame(width: frame.width, height: frame.height)
                                    .offset(x: frame.minX, y: frame.minY)
                            }
                        }
                    }
                    // The model mutates tabs without animation, so the row animates them itself.
                    .animation(animates ? Motion.selection : nil, value: pane.tabs.map(\.id))
                    .animation(animates ? Motion.selection : nil, value: pane.selectedTab?.id)
                    // As the pane's own dimming, which changes with it.
                    .animation(animates ? Motion.hover : nil, value: isActive)
                    // The tabs' transitions have their own animations, which the lines above don't stop.
                    // Without this the last pane's titles would fade out over the new ones.
                    .transaction(value: pane.id) {
                        $0.animation = nil
                        $0.disablesAnimations = true
                    }
                    .padding(Self.rowInset)
                }
                // .hidden still shows a scroller when the system is set to always show them.
                .scrollIndicators(.never)
                .scrollPosition($scrollPosition)
                .onScrollGeometryChange(for: HorizontalScroll.self) { geometry in
                    HorizontalScroll(
                        offset: geometry.contentOffset.x,
                        maxOffset: max(0, geometry.contentSize.width - geometry.containerSize.width)
                    )
                } action: { _, new in
                    scroll = new
                    if let target = wheelTarget, abs(new.offset - target) < 0.5 || target > new.maxOffset { wheelTarget = nil }
                }
                .tabRowEdgeFade(background)
                // Selecting a tab from elsewhere (Ctrl-Tab, the palette, a notification) can pick one
                // scrolled out of view; without this the bar shows no selection at all.
                .onChange(of: pane.selectedTab?.id) { _, id in
                    guard id != nil, !isNewToRow else { return }
                    wheelTarget = nil
                    withAnimation(reduceMotion ? nil : Motion.selection) { revealSelection(from: scroll.offset) }
                }
                .onAppear {
                    // On appear the row has not been laid out yet and scrolling does nothing.
                    Task { @MainActor in revealSelection(from: 0) }
                }
                .onChange(of: pane.id) {
                    scrollPosition.scrollTo(x: 0)
                    revealSelection(from: 0)
                    // Again after layout: with a different number of panes the row has a different width.
                    Task { @MainActor in revealSelection(from: scroll.offset) }
                }
            }

            TabRowControls {
                // One pane is enough to carry the tip, and the active one is where the user is.
                NewSessionMenu(worktree: worktree.id, pane: pane.id, showsTip: isActive)

                if pane.id == worktree.panes.last?.id {
                    // Only once there is something to run. Setting a script up is rare and lives in
                    // the project settings; ⌘R still leads there.
                    if model.project(ofWorktree: worktree.id)?.scripts.runCommand != nil {
                        Button("Run", systemImage: "play") { model.runProject(in: worktree.id) }
                            // As in the Project menu: a missing folder has nowhere to run.
                            .disabled(model.worktreeForNewSession(worktree.id) == nil)
                            .help(isReloadKey ? "Run this project's run script" : "Run this project's run script (⌘R)")
                    }
                    InspectorButton()
                }
            }
            .padding(.trailing, 8)
        }
        .modifier(WindowButtonRoom(isLeading: isLeading))
        .frame(height: Self.height)
        .background(background)
        .onHover { inside in
            isPointerInRow = inside
            wheelTarget = nil
            if inside {
                frozenTabCount = pane.tabs.count
            } else if frozenTabCount != nil {
                withAnimation(reduceMotion ? nil : Motion.selection) { frozenTabCount = nil }
            }
        }
        .localEventMonitor(.scrollWheel, while: isPointerInRow, handle: scrollSideways)
        // Tabs opened while hovering get room through the max in `tabWidth`. Raising the count
        // keeps that width when they're closed again.
        .onChange(of: pane.tabs.count) { _, new in
            if let frozen = frozenTabCount, new > frozen { frozenTabCount = new }
        }
        .onChange(of: pane.id, initial: true) { old, new in
            shown.pane = new
            if old != new { startOver() }
        }
        .renameAlert($renaming)
        // The same flag for a source row that goes away by any other way mid-drag.
        .onDisappear {
            if isDragSource { model.tabDrag = nil }
        }
    }

    /// Resets the state that belonged to the previous pane.
    private func startOver() {
        frozenTabCount = isPointerInRow ? pane.tabs.count : nil
        wheelTarget = nil
        insertion.slot = nil
        renaming = nil
        if isDragSource {
            isDragSource = false
            model.tabDrag = nil
        }
    }

    /// `position` refers to the order before the move, so the index is looked up with the moved
    /// tab already taken out.
    private static func move(_ ids: [ArchipelCore.Tab.ID], to position: TabSlot, in pane: Pane, of model: AppModel) {
        var landed = false
        for id in ids {
            switch position {
            case .before(let anchor):
                // Dropped on itself.
                guard anchor != id else { continue }
                let current = model.workspace.worktree(containingPane: pane.id)?.panes.first { $0.id == pane.id }?.tabs ?? pane.tabs
                let index = current.filter { $0.id != id }.firstIndex { $0.id == anchor }
                model.move(tab: id, toPane: pane.id, at: index)
                landed = true
            case .end:
                model.move(tab: id, toPane: pane.id, at: nil)
                landed = true
            }
        }
        if landed { Haptics.alignment() }
    }

    /// SwiftUI doesn't turn a vertical mouse wheel into horizontal scrolling, so do it by hand
    /// while the pointer is over the bar. Trackpads and the Magic Mouse send precise deltas and
    /// can already scroll sideways, so they're skipped.
    private func scrollSideways(_ event: NSEvent) -> Bool {
        if event.hasPreciseScrollingDeltas, wheelTarget != nil { wheelTarget = nil }
        guard !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0, event.scrollingDeltaY != 0,
              scroll.maxOffset > 0 else { return false }
        // Non-precise deltas are in lines. 24pt per line is roughly what a list scrolls.
        let x = min(max((wheelTarget ?? scroll.offset) - event.scrollingDeltaY * 24, 0), scroll.maxOffset)
        wheelTarget = x
        withAnimation(reduceMotion ? nil : Motion.scroll) { scrollPosition.scrollTo(x: x) }
        return true
    }

    /// Sessions come from the worktree the bar already holds, so a tab does not have to read the
    /// whole workspace for its title.
    private func session(of tab: ArchipelCore.Tab) -> Session? {
        guard case .session(let id) = tab.content else { return nil }
        return worktree.sessions.first { $0.id == id }
    }
}

/// A separate view, because reading the flag in the row's body would evaluate the whole row in the
/// first frame of the inspector's slide.
private struct InspectorButton: View {
    @Environment(WindowModel.self) private var window

    var body: some View {
        Button(window.showsInspector ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.trailing") { window.showsInspector.toggle() }
            // The one tinted button in the group: it is a toggle, and the tint is its "on".
            .foregroundStyle(window.showsInspector ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .help(window.showsInspector ? "Hide Inspector (⌥⌘0)" : "Show Inspector (⌥⌘0)")
    }
}

/// Leaves the start of the row free for the window buttons and for `SidebarToggle`, which is drawn
/// over this row, once the pane reaches them. Next to the sidebar it leaves nothing free.
///
/// It follows where the pane is, not whether the sidebar is shown, so it grows point by point as the
/// pane slides under the buttons and the tabs stay where they are on screen. As an animation of its own
/// it ran out of step with the slide, and the tabs wobbled.
///
/// A separate modifier, so that each frame of a slide only lays the row out again without
/// evaluating it.
private struct WindowButtonRoom: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.showsWindowButtons) private var showsWindowButtons
    let isLeading: Bool

    func body(content: Content) -> some View {
        let start = SidebarToggle.restingMinX(for: model.settings.paneStyle, showsWindowButtons: showsWindowButtons)
        let end = isLeading ? start + SidebarToggle.width + PaneTabBar.controlSpacing : 0
        GeometryReader { proxy in
            content
                .padding(.leading, max(0, end - max(0, proxy.frame(in: .global).minX)))
                .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }
}

/// A tab's context menu. A separate view because SwiftUI builds the menu together with the view it is
/// attached to. Inside the row, every tab's menu was rebuilt on each frame of a window resize.
private struct TabMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    let tab: ArchipelCore.Tab
    let pane: Pane
    let worktree: Worktree
    @Binding var renaming: RenameTarget?

    var body: some View {
        Button("Split Right", systemImage: "rectangle.split.2x1") { model.splitRight(tab: tab.id) }
            .disabled(!model.canSplit(pane, in: worktree.id))
        movesToPane
        if tab.isPreview {
            Button("Keep Open", systemImage: "pin") { model.pin(tab: tab.id) }
        }
        if case .session(let id) = tab.content, let session = worktree.sessions.first(where: { $0.id == id }) {
            Divider()
            SidebarMenuContent(entries: SessionMenuEntries.entries(window: window, session: session, renaming: $renaming) {
                window.select(tab: tab.id)
            })
            DevServerMenuItems(sessionID: id)
        }
        if case .file(let url) = tab.content {
            Divider()
            if !url.isRemote {
                Button("Show in Finder", systemImage: "folder") { model.revealInFinder(url) }
                if let editor = model.preferredEditor {
                    Button("Open in \(editor.name)", systemImage: "chevron.left.forwardslash.chevron.right") { model.openInEditor(url) }
                }
                // A file from a clone nobody has read may run when opened; those are shown instead.
                Button("Open in Default App", systemImage: "arrow.up.forward.app") { InspectorFileOpen.openOrReveal([url]) }
            }
            Button("Copy Path", systemImage: "document.on.document") { model.copyToPasteboard(url.pathOnItsMachine) }
        }
        if case .diff(let path, _) = tab.content {
            let url = worktree.path.appending(path: path)
            Divider()
            if url.isRemote {
                // Whether it was deleted only its machine knows, and the editor says so.
                Button("Open File", systemImage: "doc.text") { model.openFile(url, window: window.id, preview: false) }
            } else {
                Button("Open File", systemImage: "doc.text") { model.openFile(url, window: window.id, preview: false) }
                    // A deleted file has nothing to open or reveal.
                    .disabled(!isThere(url))
                Button("Show in Finder", systemImage: "folder") { model.revealInFinder(url) }
                    .disabled(!isThere(url))
            }
            Button("Copy Path", systemImage: "document.on.document") { model.copyToPasteboard(url.pathOnItsMachine) }
        }
        if case .web(let url) = tab.content {
            Divider()
            Button("Open in Browser", systemImage: "safari") { model.openInBrowser(url, in: worktree.id, for: tab.id) }
            Button("Copy URL", systemImage: "document.on.document") { model.copyWebAddress(url, in: worktree.id, for: tab.id) }
        }
        if case .orchestrator(let runID) = tab.content, let engine = model.orchestrator.engine(for: runID) {
            Divider()
            Button("Rename Run…", systemImage: "pencil") {
                renaming = RenameTarget(kind: .run(runID), name: engine.run.displayTitle)
            }
            if let pause = OrchestratorTab.pauseAction(for: engine.run) {
                Button(pause.title, systemImage: pause.symbol) { OrchestratorTab.perform(pause, on: engine) }
            }
        }
        Divider()
        Button("Close Tab", systemImage: "xmark") { window.close(tab: tab.id) }
        let others = pane.tabs.filter { $0.id != tab.id }
        let right = pane.tabs.drop { $0.id != tab.id }.dropFirst()
        Button("Close Other Tabs", systemImage: "xmark.circle") { window.close(tabs: others.map(\.id)) }
            .disabled(others.isEmpty)
        Button("Close Tabs to the Right", systemImage: "xmark.rectangle") { window.close(tabs: right.map(\.id)) }
            .disabled(right.isEmpty)
    }

    /// Whether a diff tab's file still exists. Reads the git status so the menu is rebuilt, and the disk
    /// checked again, when that changes.
    private func isThere(_ url: URL) -> Bool {
        _ = model.gitState(for: worktree.id)?.status
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// One button when there is a single other pane, a submenu when there are several.
    @ViewBuilder
    private var movesToPane: some View {
        let others = worktree.panes.enumerated().filter { $0.element.id != pane.id }
        if others.count == 1, let other = others.first {
            Button("Move to Other Pane", systemImage: "rectangle.righthalf.inset.filled.arrow.right") {
                model.move(tab: tab.id, toPane: other.element.id)
            }
        } else if others.count > 1 {
            Menu("Move to Pane", systemImage: "rectangle.righthalf.inset.filled.arrow.right") {
                ForEach(others, id: \.element.id) { index, other in
                    Button("Pane \(index + 1)") { model.move(tab: tab.id, toPane: other.id) }
                }
            }
        }
    }
}

/// Where a dragged tab would land. A class, because changing it doesn't need a redraw.
@MainActor
private final class InsertionPoint {
    var slot: TabSlot?
}

/// The pane the row drew last, and the row's width. A class, so updating it doesn't trigger another redraw.
@MainActor
private final class ShownPane {
    var pane: Pane.ID?
    var rowWidth: CGFloat = 0
}

private struct HorizontalScroll: Equatable {
    var offset: CGFloat = 0
    var maxOffset: CGFloat = 0
}

struct TabLabel: Equatable {
    var title: String
    /// Shown dimmed after the title when another tab has the same name.
    var subtitle: String?
    var symbol: String
    /// Shown as the tooltip.
    var detail: String?
    var activity: SessionActivity?
    /// Set on a chat session's tab. Its icon and title match the terminal's, so VoiceOver says it.
    var isChat = false
    /// What kind of tab this is, said by VoiceOver after the title, where the icon alone tells a
    /// sighted user. Nil for the kinds whose title says it.
    var kindName: String?
    var hasUnsavedChanges = false
    var devServers: [DevServerLink] = []
    /// A session kept to its worktree by its own floor, which the sidebar's lock on the project
    /// does not show: the tooltip and VoiceOver say it instead of a glyph taking title room.
    var isBoundedBySession = false
}

/// Reads the model for this tab alone. The bar above it stays out of activity, dev servers, unsaved
/// state and page titles, so a tick in one session re-evaluates only these few lookups, and
/// `TabButtonContent` is skipped unless its own label came out different.
private struct TabButton: View {
    @Environment(AppModel.self) private var model
    let tab: ArchipelCore.Tab
    /// The session a session tab shows; nil for every other kind of tab.
    let session: Session?
    let isRemote: Bool
    /// Non-nil when another tab in this pane has the same name.
    let subtitle: String?
    let isSelected: Bool
    /// Whether this tab's pane has focus; only then does the selection get glass.
    let isActive: Bool
    let room: TabRoom

    var body: some View {
        TabButtonContent(tab: tab, label: label, isSelected: isSelected, isActive: isActive, room: room)
            .equatable()
    }

    private var label: TabLabel {
        var label = baseLabel
        label.subtitle = subtitle
        return label
    }

    private var baseLabel: TabLabel {
        switch tab.content {
        case .session(let id):
            let title = session?.displayTitle ?? String(localized: "Session")
            let isChat = session?.effectiveInterface == .acp
            // Off, nothing is bounded, floors included; see `AppModel.boundary(of:in:)`.
            let isBounded = model.settings.worktreeBoundariesEnabled && !isRemote && session?.boundary == .worktreeOnly
            let context = model.context(of: id).map { ContextFormat.summary(of: $0, cache: model.promptCache(of: id), at: .now) }
            // A chat shows the conversation itself, so the tab only needs to say so where people
            // look for details: the tooltip under the title, not a badge that takes title room.
            let details = [
                isChat ? SessionInterface.acp.title : nil,
                isBounded ? Boundary.boundedDescription : nil,
                context,
            ].compactMap(\.self)
            return TabLabel(
                title: title,
                symbol: (session.map { model.effectiveAgent(for: $0).adapter } ?? ShellAdapter()).symbolName,
                detail: details.isEmpty ? nil : ([title] + details).joined(separator: "\n"),
                activity: model.activity(for: id),
                isChat: isChat,
                devServers: model.devServers.links[id] ?? [],
                isBoundedBySession: isBounded
            )
        case .file(let url):
            return TabLabel(
                title: url.lastPathComponent,
                symbol: FileIcon.symbol(for: url.lastPathComponent),
                detail: url.pathOnItsMachine,
                activity: nil,
                hasUnsavedChanges: model.documents.isDirty(url)
            )
        case .diff(let path, let staged):
            // No "(Working Tree)" suffix: the icon marks it as a diff and the diff header shows
            // the side. It just ate into the file name.
            return TabLabel(
                title: (path as NSString).lastPathComponent,
                symbol: "plus.forwardslash.minus",
                detail: path + "\n" + (staged ? String(localized: "Staged changes") : String(localized: "Working tree changes")),
                activity: nil
            )
        case .web(let url):
            let title = model.webPages.title(for: tab.id)
            return TabLabel(
                title: title ?? url.host() ?? url.absoluteString,
                symbol: "globe",
                detail: url.absoluteString,
                activity: nil
            )
        case .orchestrator(let runID):
            // The title and counts only. A worker's live status changes several times a second
            // and would redraw the tab with it.
            return TabLabel(
                title: model.runTitle(runID),
                symbol: OrchestratorTab.symbolName,
                detail: OrchestratorTab.tooltip(for: model.orchestrator.engine(for: runID)?.run, waitingFor: model.machineAwaited(byRun: runID)),
                activity: model.activity(for: runID),
                kindName: OrchestratorTab.kindName
            )
        }
    }
}

/// How much a tab has room for. The tabs get this instead of their width, which changes on every frame
/// of a slide or a resize.
private enum TabRoom {
    /// Only the status glyph.
    case narrow
    /// The globe of a dev server as well.
    case globe
    /// The badges and the dev server's link next to a readable title.
    case badges

    init(width: CGFloat) {
        self = width >= 170 ? .badges : width >= 125 ? .globe : .narrow
    }
}

/// Everything a tab draws, from values only. No closures come in: they never compare equal, and one
/// would make every tab redraw whenever the bar does. The actions go to the model directly.
private struct TabButtonContent: View, Equatable {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: ArchipelCore.Tab
    let label: TabLabel
    let isSelected: Bool
    let isActive: Bool
    let room: TabRoom
    @State private var isHovered = false
    @State private var isOverClose = false
    /// Incremented when the session finishes, to trigger one bounce.
    @State private var finishBounce = 0

    private static let iconSlot: CGFloat = 18

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.tab == rhs.tab && lhs.label == rhs.label && lhs.isSelected == rhs.isSelected
            && lhs.isActive == rhs.isActive && lhs.room == rhs.room
    }

    var body: some View {
        HStack(spacing: 6) {
            leading
            title
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .frame(height: Chrome.controlHeight)
        .animation(reduceMotion ? nil : Motion.status, value: label.devServers)
        .animation(reduceMotion ? nil : Motion.status, value: label.activity?.subagents.count)
        .animation(reduceMotion ? nil : Motion.status, value: label.activity?.backgroundTasks)
        .animation(reduceMotion ? nil : Motion.status, value: label.activity?.status)
        .animation(reduceMotion ? nil : Motion.status, value: label.activity?.unread)
        // Losing the connection to a machine changes the glyph but not the status.
        .animation(reduceMotion ? nil : Motion.status, value: label.activity?.isLastKnown)
        .background {
            if isHovered && !isSelected {
                Capsule().fill(.quinary)
            }
        }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        .contentShape(.capsule)
        // The tab-wide taps also fire for a click on the close button, which would select the tab
        // being closed and make closing it pick a neighbour. A background tap target would not
        // work instead: the title and icon sit on top of it and swallow the click.
        .gesture(TapGesture(count: 2).onEnded { if !isOverClose { model.pin(tab: tab.id) } })
        .simultaneousGesture(TapGesture().onEnded { if !isOverClose { window.select(tab: tab.id) } })
        .onHover { hovering in
            isHovered = hovering
        }
        // SwiftUI has no middle-click gesture.
        .localEventMonitor(.otherMouseUp, while: isHovered) { event in
            guard event.buttonNumber == 2 else { return false }
            window.close(tab: tab.id)
            return true
        }
        .help(label.detail ?? label.title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label.subtitle.map { "\(label.title), \($0)" } ?? label.title)
        // The label above replaces what the children would say, the dot's and the badges' included.
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("pane.tab")
        // On macOS 27.0.1 the activation point lands on the status glyph, right where the close
        // button shows up on hover, so XCUITest and VoiceOver clicks closed the tab.
        .accessibilityActivationPoint(.center)
        .accessibilityAction(.default) { window.select(tab: tab.id) }
        .accessibilityAction(named: "Close Tab") { window.close(tab: tab.id) }
    }

    private var title: some View {
        HStack(spacing: 5) {
            Text(label.title)
                .contentTransition(reduceMotion ? .identity : .interpolate)
                .animation(reduceMotion ? nil : Motion.hover, value: label.title)
                .italic(tab.isPreview)
                // Not semibold for unread: bold text is wider, so the title would shift every time
                // unread toggles.
                .foregroundStyle(isSelected || label.activity?.unread == true ? .primary : .secondary)
                // Truncate the folder before the file name.
                .layoutPriority(1)
            if let subtitle = label.subtitle {
                Text(subtitle)
                    .foregroundStyle(.tertiary)
            }
        }
        .lineLimit(1)
        .truncationMode(.tail)
    }

    private var leading: some View {
        Image(symbol: label.symbol)
            .foregroundStyle(isSelected && isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .symbolEffect(.bounce, options: .nonRepeating, value: finishBounce)
            .frame(width: Self.iconSlot)
            // Only on the switch to finished, once nothing is left running. Bouncing on every status
            // change gets noisy with a few agents running.
            .onChange(of: label.activity.map { $0.status == .finished && !$0.isUnfinished } == true) { _, finished in
                if finished, !reduceMotion { finishBounce += 1 }
            }
    }

    /// Badges and status, pinned to the trailing edge so new badges cut into the end of the
    /// title instead of shifting it.
    private var trailing: some View {
        HStack(spacing: 4) {
            // A narrow tab keeps only the status glyph, and the selected one a way to its server while
            // that leaves it a title. The counts would take all of its room; the sidebar row and
            // VoiceOver still report them, and every tab's menu has its servers.
            let isWide = room == .badges
            if isWide || isSelected && room == .globe, !label.devServers.isEmpty, case .session(let sessionID) = tab.content {
                DevServerPill(links: label.devServers, sessionID: sessionID, isCompact: !isWide)
                    .transition(reduceMotion ? .fadeIn : .scale(scale: 0.6).combined(with: .opacity))
            }
            if isWide {
                BackgroundTaskBadge(count: label.activity?.backgroundTasks ?? 0)
                SubagentBadge(count: label.activity?.subagents.count ?? 0)
            }
            closeSlot
        }
        .fixedSize()
    }

    /// The close button replaces the status glyph on hover, like Chrome and Xcode. The slot is
    /// reserved even when it's empty so the title doesn't get shorter on hover.
    private var closeSlot: some View {
        ZStack {
            Group {
                if let activity = label.activity {
                    StatusGlyph(activity: activity)
                } else if label.hasUnsavedChanges {
                    Image(systemName: "circle.fill")
                        .imageScale(.small)
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Unsaved changes")
                }
            }
            .modifier(SwapEffect(isShown: !isHovered, reduceMotion: reduceMotion))
            Button { window.close(tab: tab.id) } label: {
                Image(systemName: "xmark")
                    .imageScale(.small)
                    // The whole slot is the target, not just the glyph, so a click a little off
                    // does not select the tab instead.
                    .frame(width: Self.iconSlot, height: Chrome.controlHeight)
                    .contentShape(.rect)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            // ⌘W closes the focused pane's selected tab, so only that tab can promise it.
            .help(isSelected && isActive ? "Close Tab (\u{2318}W)" : "Close Tab")
            .accessibilityLabel("Close Tab")
            .modifier(SwapEffect(isShown: isHovered, reduceMotion: reduceMotion))
            .onHover { isOverClose = $0 }
        }
        .frame(width: Self.iconSlot)
    }

    private var accessibilityValue: String {
        if label.hasUnsavedChanges { return String(localized: "Unsaved changes") }
        let tasks = label.activity?.backgroundTasks ?? 0
        let subagents = label.activity?.subagents.count ?? 0
        return [
            label.activity?.statusDescription,
            label.isChat ? SessionInterface.acp.title : label.kindName,
            label.isBoundedBySession ? Boundary.boundedDescription : nil,
            tasks > 0 ? BackgroundTaskBadge.description(tasks) : nil,
            subagents > 0 ? SubagentBadge.description(subagents) : nil,
            label.devServers.last.map { String(localized: "Server at \($0.label)") },
        ].compactMap(\.self).joined(separator: ", ")
    }
}

/// Approximates `.contentTransition(.symbolEffect(.replace))` with scale, blur and opacity. The real
/// thing only works between two SF Symbols, and the status can be a spinner or a dot.
private struct SwapEffect: ViewModifier {
    let isShown: Bool
    let reduceMotion: Bool

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .scaleEffect(isShown || reduceMotion ? 1 : 0.5)
            .blur(radius: isShown || reduceMotion ? 0 : 2)
    }
}

/// Fades the leading or trailing edge of the tab row while tabs are cut off there, the way the
/// inspector's lists fade (`scrollEdgeFade` in InspectorUI, which is vertical only and uses the
/// inspector's background).
private struct TabRowEdgeFade: ViewModifier {
    /// What the row is filled with, so the fade lands on the same color.
    let background: Color
    @State private var clipped = ClippedEdges()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 24

    struct ClippedEdges: Equatable {
        var leading = false
        var trailing = false
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ClippedEdges.self) { geometry in
                // Half a point of slack so rubber-banding and rounding do not flicker the fade.
                let leading = geometry.contentOffset.x + geometry.contentInsets.leading > 0.5
                let trailing = geometry.visibleRect.maxX < geometry.contentSize.width - 0.5
                return ClippedEdges(leading: leading, trailing: trailing)
            } action: { _, edges in
                withAnimation(reduceMotion ? nil : Motion.hover) { clipped = edges }
            }
            // An overlay rather than a mask: a mask would also cut into the selected tab's glass.
            .overlay(alignment: .leading) { fade(from: .leading).opacity(clipped.leading ? 1 : 0) }
            .overlay(alignment: .trailing) { fade(from: .trailing).opacity(clipped.trailing ? 1 : 0) }
    }

    private func fade(from edge: HorizontalEdge) -> some View {
        LinearGradient(
            stops: [
                .init(color: background, location: 0),
                .init(color: background, location: 0.3),
                .init(color: background.opacity(0), location: 1),
            ],
            startPoint: edge == .leading ? .leading : .trailing,
            endPoint: edge == .leading ? .trailing : .leading
        )
        .frame(width: Self.width)
        .allowsHitTesting(false)
    }
}

private extension View {
    func tabRowEdgeFade(_ background: Color) -> some View {
        modifier(TabRowEdgeFade(background: background))
    }
}

/// Icon buttons at the ends of the tab row, drawn straight onto the pane's color. Glass here would
/// compete with the selected tab's glass. The squares match
/// `GlassToolbarGroup`, so the buttons sit where they did.
private struct TabRowControls<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 0) {
            content
                .labelStyle(.iconOnly)
                .buttonStyle(GlyphButtonStyle())
                .foregroundStyle(.secondary)
        }
    }
}

/// A plain glyph with a faint round highlight under the pointer, like a borderless toolbar item.
/// For icon buttons that sit straight on a surface: the ends of the tab rows, the new island button.
struct GlyphButtonStyle: ButtonStyle {
    /// The height of the controls around it, so the hover highlight matches them.
    var height = Chrome.controlHeight

    func makeBody(configuration: Configuration) -> some View {
        GlyphButton(configuration: configuration, height: height)
    }

    private struct GlyphButton: View {
        let configuration: ButtonStyleConfiguration
        let height: CGFloat
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .frame(width: height + 4, height: height)
                .background {
                    Capsule()
                        .fill(.quinary)
                        .opacity(configuration.isPressed ? 1 : isHovered ? 0.7 : 0)
                }
                .contentShape(.capsule)
                .onHover { isHovered = $0 }
                .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        }
    }
}

/// Only the focused pane's selected tab gets glass, like Safari's compact tabs.
/// Unfocused panes get the faint hover fill so their selection is still visible.
///
/// One view that slides under the selected tab instead of glass on every tab.
/// Per-tab glass merges with its neighbours when a tab opens or closes and
/// smears a blurry blob over their labels, which sometimes stays there.
private struct SelectionCapsule: View {
    let isActive: Bool

    var body: some View {
        Capsule()
            .fill(.quinary)
            .opacity(isActive ? 0 : 1)
            .glassEffect(isActive ? .regular : .identity, in: .capsule)
            // Over a black terminal the glass looks like a flat gray block. The hairline
            // border helps.
            .overlay {
                Capsule()
                    .strokeBorder(.separator, lineWidth: 0.5)
                    .opacity(isActive ? 1 : 0)
            }
    }
}

/// Tab frames, so the selection capsule knows where to go.
private struct TabFrames: PreferenceKey {
    static let defaultValue: [ArchipelCore.Tab.ID: Anchor<CGRect>] = [:]

    static func reduce(value: inout [ArchipelCore.Tab.ID: Anchor<CGRect>], nextValue: () -> [ArchipelCore.Tab.ID: Anchor<CGRect>]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Scale, fade and blur for tabs being opened.
private struct TabTransition: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .scaleEffect(phase.isIdentity ? 1 : 0.8)
            .opacity(phase.isIdentity ? 1 : 0)
            .blur(radius: phase.isIdentity ? 0 : 6)
    }
}

private extension AnyTransition {
    /// A closed tab leaves the layout right away but is still drawn while it animates out, and
    /// its neighbours slide over it. A slow blurred exit smears its title into theirs, so it
    /// just fades out fast.
    static var tab: AnyTransition {
        .asymmetric(
            insertion: AnyTransition(TabTransition()),
            removal: .opacity.animation(.easeOut(duration: 0.1))
        )
    }
}

#if DEBUG
/// Worktrees with hand-made panes for the tab bar and pane previews.
enum PanePreviews {
    static let serverSessionID = UUID(uuidString: "00000000-0000-0000-0000-0000000005E7")!

    /// The feature worktree with every kind of tab: sessions in several states, a file, a diff,
    /// a preview tab, a session running a dev server and two tabs with the same file name.
    static func mixedTabs() -> Worktree {
        var worktree = PreviewFixtures.featureWorktree
        worktree.sessions.append(Session(id: serverSessionID, title: "Dev Server", hasCustomTitle: true, agent: .shell))
        let tabs = [
            ArchipelCore.Tab(content: .session(PreviewFixtures.codexSessionID)),
            ArchipelCore.Tab(content: .session(PreviewFixtures.reviewSessionID)),
            ArchipelCore.Tab(content: .file(worktree.path.appending(path: "Sources/Sync/SyncEngine.swift"))),
            ArchipelCore.Tab(content: .diff(path: "Sources/Cache/ResponseCache.swift", staged: false)),
            ArchipelCore.Tab(content: .diff(path: "Sources/Sync/SyncEngine.swift", staged: true)),
            ArchipelCore.Tab(content: .session(serverSessionID)),
            ArchipelCore.Tab(content: .file(worktree.path.appending(path: "README.md")), isPreview: true),
        ]
        worktree.panes = [Pane(tabs: tabs, selectedTabID: tabs[0].id)]
        worktree.focusedPaneID = worktree.panes[0].id
        return worktree
    }

    /// The feature worktree split in two, the left pane focused.
    static func split() -> Worktree {
        var worktree = PreviewFixtures.featureWorktree
        let left = ArchipelCore.Tab(content: .session(PreviewFixtures.codexSessionID))
        let right = ArchipelCore.Tab(content: .session(PreviewFixtures.reviewSessionID))
        worktree.panes = [Pane(tabs: [left], selectedTabID: left.id), Pane(tabs: [right], selectedTabID: right.id)]
        worktree.focusedPaneID = worktree.panes[0].id
        return worktree
    }

    /// The fixture workspace with `worktree` swapped in and selected.
    static func model(selecting worktree: Worktree) -> AppModel {
        var workspace = PreviewFixtures.workspace
        workspace.updateWorktree(id: worktree.id) { $0 = worktree }
        if let island = workspace.island(containingWorktree: worktree.id) {
            workspace.selectedIslandID = island.id
            workspace.selectedWorktreeIDByIsland[island.id] = worktree.id
        }
        var activities = PreviewFixtures.activities
        activities[serverSessionID] = SessionActivity(status: .working)
        let model = AppModel(preview: workspace, activities: activities)
        model.showGitForPreview(PreviewFixtures.gitSummaries, pullRequests: PreviewFixtures.pullRequests)
        model.usage = PreviewFixtures.usage
        model.devServers.showForPreview([serverSessionID: [
            DevServerLink(url: URL(string: "http://localhost:8080")!)!,
            DevServerLink(url: URL(string: "http://localhost:5173/")!)!,
        ]])
        return model
    }
}

private struct PaneTabBarPreview: View {
    let model: AppModel
    var paneIndex = 0
    var isLeading = false
    var background = Color(nsColor: .textBackgroundColor)

    var body: some View {
        if let worktree = model.activeWindow.openWorktree {
            let pane = worktree.panes[paneIndex]
            PaneTabBar(
                worktree: worktree,
                pane: pane,
                isFocused: pane.id == worktree.focusedPane?.id,
                isLeading: isLeading,
                background: background
            )
            .previewEnvironment(model)
        }
    }
}

private func previewTabBars() -> some View {
    VStack(spacing: 12) {
        PaneTabBarPreview(model: PanePreviews.model(selecting: PanePreviews.mixedTabs()))
        PaneTabBarPreview(model: AppModel.preview())
        PaneTabBarPreview(model: PanePreviews.model(selecting: PreviewFixtures.fixWorktree))
        PaneTabBarPreview(model: AppModel.preview(), isLeading: true)
    }
    .frame(width: 1100)
    .padding(.vertical)
}

#Preview("Tab Bars") {
    previewTabBars()
}

#Preview("Tab Bars, Dark") {
    previewTabBars()
        .preferredColorScheme(.dark)
}

#Preview("On a Black Terminal") {
    PaneTabBarPreview(model: PanePreviews.model(selecting: PanePreviews.mixedTabs()), background: .black)
        .environment(\.colorScheme, .dark)
        .frame(width: 1100)
}

#Preview("Overflowing") {
    PaneTabBarPreview(model: PanePreviews.model(selecting: PanePreviews.mixedTabs()))
        .frame(width: 520)
}

#Preview("Narrow with a Dev Server") {
    var worktree = PanePreviews.mixedTabs()
    let _ = worktree.panes[0].selectedTabID = worktree.panes[0].tabs[5].id
    let _ = worktree.panes[0].tabs.removeSubrange(0..<4)
    PaneTabBarPreview(model: PanePreviews.model(selecting: worktree))
        .frame(width: 800)
}

#Preview("Split, Focused and Not") {
    let model = PanePreviews.model(selecting: PanePreviews.split())
    HStack(spacing: 1) {
        PaneTabBarPreview(model: model, paneIndex: 0)
        PaneTabBarPreview(model: model, paneIndex: 1)
    }
    .frame(width: 900)
}

#Preview("Unsaved File") {
    let url = PreviewFixtures.mainWorktree.path.appending(path: "Package.swift")
    let tab = ArchipelCore.Tab(content: .file(url))
    let label = TabLabel(title: "Package.swift", symbol: FileIcon.symbol(for: "Package.swift"), detail: url.path)
    var unsaved = label
    unsaved.hasUnsavedChanges = true
    return HStack(spacing: 4) {
        TabButtonContent(tab: tab, label: label, isSelected: false, isActive: true, room: .badges).frame(width: 180)
        TabButtonContent(tab: tab, label: unsaved, isSelected: false, isActive: true, room: .badges).frame(width: 180)
    }
    .padding()
    .previewEnvironment(AppModel.preview())
}
#endif

/// Clicking starts a session with the default agent, like ⌘T. Right-click for the other options.
///
/// Pops an AppKit menu instead of using a SwiftUI `Menu`. SwiftUI rewrites the items of an open
/// `Menu` on every render of the window, and rewriting the presets item closes its submenu. With a
/// session printing output that happens all the time, so the presets were nearly impossible to reach.
///
/// Same items as `NewSessionButtons`. Change one, change the other.
private struct NewSessionMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    @Environment(\.openSettings) private var openSettings
    let worktree: Worktree.ID
    let pane: Pane.ID
    let showsTip: Bool
    @State private var anchor = MenuAnchor()

    var body: some View {
        Button("New Session", systemImage: "plus", action: newDefaultSession)
            .background(MenuAnchorView(anchor: anchor))
            .overlay(ContextMenuCatcher(menu: makeMenu))
            .help("New Session")
            .accessibilityIdentifier("pane.newSession")
            .popoverTip(showsTip && window.isActive ? SidebarTips.group.currentTip as? ChatTip : nil, arrowEdge: .top)
            .tipViewStyle(CompactTipStyle())
    }

    private func newDefaultSession() {
        let agent = model.defaultAgent
        guard model.canStartSession(with: agent, on: model.machineID(ofWorktree: worktree)) else {
            // Show the menu instead of doing nothing. The disabled item explains what is missing,
            // and another agent might still work.
            let actions = MenuActions()
            // popUp blocks until the menu closes, so `actions` lives long enough.
            anchor.popUp(makeMenu(actions))
            return
        }
        model.newSession(in: worktree, agent: agent, pane: pane)
    }

    private func makeMenu(_ actions: MenuActions) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let machine = model.machineID(ofWorktree: worktree)
        for agent in model.enabledAgents {
            let canStart = model.canStartSession(with: agent, on: machine)
            let item = actions.item(String(localized: "New \(agent.displayName) Session"), enabled: canStart) {
                model.newSession(in: worktree, agent: agent, pane: pane)
            }
            if !canStart { item.toolTip = model.missingCommandHint(for: agent, on: machine) }
            menu.addItem(item)
            if let other = model.alternateInterface(for: agent, on: machine) {
                // Shown in place of the item above while Option is held, like Option in the
                // Finder's File menu.
                let alternate = actions.item(String(localized: "New \(agent.displayName) Session in \(other.title)"), enabled: canStart) {
                    model.newSession(in: worktree, agent: agent, pane: pane, interface: other)
                }
                item.keyEquivalentModifierMask = []
                alternate.keyEquivalentModifierMask = .option
                alternate.isAlternate = true
                menu.addItem(alternate)
            }
        }
        let presets = model.presetsInMenuOrder
        if !presets.isEmpty {
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for entry in presets {
                submenu.addItem(actions.item(String(localized: "\(entry.agent.displayName): \(entry.preset.title)"), enabled: model.canStartSession(with: entry.agent, on: machine)) {
                    model.newSession(in: worktree, agent: entry.agent, preset: entry.preset, pane: pane)
                })
            }
            submenu.addItem(.separator())
            submenu.addItem(actions.item(String(localized: "Edit Presets…")) {
                SettingsView.select(.agents)
                openSettings()
            })
            let presetsItem = NSMenuItem(title: String(localized: "New Session with Preset"), action: nil, keyEquivalent: "")
            presetsItem.submenu = submenu
            // The File menu has an item with the same title. The UI tests look this one up by identifier.
            presetsItem.identifier = NSUserInterfaceItemIdentifier("pane.newSession.presets")
            menu.addItem(.separator())
            menu.addItem(presetsItem)
        }
        if model.settings.orchestratorEnabled {
            menu.addItem(.separator())
            let canStart = model.canStartOrchestrator(on: model.machineID(ofWorktree: worktree))
            let run = actions.item(String(localized: "New Orchestrator Run"), enabled: canStart) {
                model.newOrchestratorRun(in: worktree)
            }
            run.identifier = NSUserInterfaceItemIdentifier("pane.newSession.orchestrator")
            if !canStart { run.toolTip = OrchestratorTab.unavailableHint }
            menu.addItem(run)
        }
        if !model.historyAgents(on: model.machineID(ofWorktree: worktree)).isEmpty {
            menu.addItem(.separator())
            let history = actions.item(String(localized: "History…")) { [window] in window.showHistory() }
            history.identifier = NSUserInterfaceItemIdentifier("pane.newSession.history")
            menu.addItem(history)
        }
        return menu
    }
}
