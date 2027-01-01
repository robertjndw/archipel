import AppKit
import ArchipelCore
import ChatUI
import InspectorUI
import Observation
import RemoteKit

/// What one window owns: where it is looking, what it presents and how it is laid out. Everything
/// else, the workspace included, is the app's. One per `WindowPlace`,
/// made and dropped by `AppModel` as the workspace's windows come and go.
@Observable
final class WindowModel {
    let id: WindowPlace.ID
    /// The app owns its windows, so this never outlives it.
    @ObservationIgnored unowned let app: AppModel
    /// Set by the window's root view once it is in a window. AppKit releases a closed window, so
    /// this is nil while the window is closed, and reopening it makes a new one.
    @ObservationIgnored weak var nsWindow: NSWindow?
    /// Whether the frame saved for this window has been put on `nsWindow`. Until then the window is
    /// wherever SwiftUI first put it, which must not be saved over the frame it is about to get.
    @ObservationIgnored var isFramePlaced = false
    let palette = CommandPaletteModel()
    let switcher = TabSwitcherModel()

    // MARK: Layout

    /// Live per window, and saved with its place. The defaults keep whatever was set last in any
    /// window, which is how the next window starts out.
    var isSidebarCollapsed: Bool {
        didSet { if isSidebarCollapsed != oldValue { layoutChanged(isSidebarCollapsed, LayoutDefaults.collapsesSidebar) } }
    }
    var showsInspector: Bool {
        didSet { if showsInspector != oldValue { layoutChanged(showsInspector, LayoutDefaults.showsInspector) } }
    }
    /// Never read in the App's body: that would then depend on it, and the window once locked up
    /// re-rendering on launch because of it.
    var inspectorTab: InspectorView.Tab {
        didSet { if inspectorTab != oldValue { layoutChanged(inspectorTab.rawValue, LayoutDefaults.inspectorTab) } }
    }

    /// For the initial state of the window's root view. Not observed: that view is created in its
    /// parent's body, which would then update the whole window with every toggle.
    var unobservedColumns: (isSidebarCollapsed: Bool, showsInspector: Bool) {
        (_isSidebarCollapsed, _showsInspector)
    }

    var layout: WindowLayout {
        WindowLayout(isSidebarCollapsed: isSidebarCollapsed, showsInspector: showsInspector, inspectorTab: inspectorTab.rawValue)
    }

    private func layoutChanged(_ value: Any, _ key: String) {
        // Previews never save, and would leave their layout to the next one through the defaults.
        guard app.canSave else { return }
        UserDefaults.standard.set(value, forKey: key)
        app.saveSoon()
    }

    // MARK: Presented

    /// The folder picker of Add Project.
    var isAddingProject = false
    /// The Add Remote Project sheet.
    var remoteProjectRequest: RemoteProjectRequest?
    /// Set while ssh asks something about a machine the user connects to from this window, and until
    /// they have read why it didn't work.
    var machineAsking: Machine?
    let machinePresence = MachinePresence()
    /// Asks whether this Mac may sign in where a machine says its repository's remote is.
    var addressRequest: AddressRequest?
    /// A run the user asked to close while it was still at work.
    var runAwaitingStopDecision: AppModel.RunStopRequest?
    /// A file tab with unsaved edits that the user asked to close.
    var tabAwaitingCloseDecision: Tab?
    /// A close or restart the user asked for while the session was working or waiting on them.
    var sessionAwaitingInterruptDecision: AppModel.SessionInterruption?
    /// See AppModel+TabClosing.
    @ObservationIgnored var queuedTabCloses: QueuedTabCloses?
    /// The project whose settings sheet is open. Lives here because both the sidebar and Run open it.
    var projectSettingsID: Project.ID?
    /// Set when the sheet is opened to configure a script, so it starts on that page.
    var projectSettingsShowsScripts = false
    /// The project the Add Worktree sheet is open for. Here for the same reason as `projectSettingsID`:
    /// the sidebar, the Project menu and the palette all open it.
    var addWorktreeProjectID: Project.ID?
    /// A switch that waits for the user's word that a missing worktree holding the branch is gone.
    var branchReleaseRequest: AppModel.BranchReleaseRequest?
    /// The Rename Branch sheet, also opened by Publish for a branch that still has its generated name.
    var branchNameRequest: BranchNameRequest?
    /// Set by Commit… to put the cursor in the inspector's commit message field; the inspector clears it.
    var focusCommitMessageRequest = false
    /// What the menu bar and the palette asked to rename, remove or create. The sidebar and the tab
    /// bar keep the same for their context menus in state of their own; these are presented by the
    /// window, which is the one place a menu command can reach.
    var renameRequest: RenameTarget?
    /// The worktree itself rather than its id: the sheet stays up to report on a branch it could
    /// not delete, after the worktree has left the workspace.
    var worktreeAwaitingRemoval: Worktree?
    /// The worktrees the batch removal sheet is open for, from the sidebar's multi-selection.
    var worktreesAwaitingRemoval: WorktreeBatch?
    var isCreatingIsland = false
    /// The Clone Repository sheet. See AppModel+Clone.
    var cloneRequest: CloneRequest?
    /// What the palette asked to edit, delete or remove. The sidebar and the switcher keep the same
    /// for their context menus in state of their own.
    var islandBeingEdited: Island?
    var islandAwaitingDeletion: Island?
    var projectAwaitingRemoval: Project?
    /// An archive waiting for confirmation, because it stops agents or discards edits.
    var archiveConfirmation: ArchiveConfirmation?
    /// Deleting from the archive always asks first.
    var archiveDeletionRequest: ArchiveDeletionRequest?
    /// Set while that question is up for an entry of the archive list, which comes back after it.
    @ObservationIgnored var returnsToArchive = false

    // MARK: Sidebar

    /// The sidebar lists only the worktrees that need the user, from every island. Not persisted: a
    /// filter that hides every project would greet the next launch as a broken sidebar.
    var showsOnlyNeedsMe = false {
        didSet {
            guard showsOnlyNeedsMe != oldValue else { return }
            if showsOnlyNeedsMe { SidebarTips.needsMeFilterUsed() }
            needsMePin = nil
            // The other list may not show the rows that were picked.
            sidebarSelection = []
            // Pin the worktree that's already open, or answering its request would pull the row
            // out from under the user.
            guard showsOnlyNeedsMe, let selected = selectedWorktree?.id,
                  worktreesNeedingAttention(in: app.workspace, activities: app.activities).contains(selected)
            else { return }
            needsMePin = selected
        }
    }
    /// The worktree last selected while the filter was on. It stays listed for as long as it is the
    /// selection, since opening it is what clears its request and the row would vanish under the
    /// pointer otherwise.
    private(set) var needsMePin: Worktree.ID?
    /// The rows picked in the sidebar with ⌘- or ⇧-click, only used with two or more. Kept apart from
    /// the workspace's selection because picking rows does not change what the window shows. Cleared
    /// when the window's selected island or worktree changes.
    var sidebarSelection: Set<Worktree.ID> = []
    /// The worktree whose row the sidebar should scroll to, taken back by the sidebar once it does.
    var rowToReveal: Worktree.ID?
    /// Called right before the window's island changes, while the workspace is still unchanged.
    /// Putting the new island's content on screen keeps the main thread busy for several frames.
    /// The sidebar sends its slide to the screen from here, which only works ahead of the change:
    /// once views are waiting to update, nothing reaches the screen before they all have.
    @ObservationIgnored var islandWillSwitch: ((_ old: Island.ID?, _ new: Island.ID?) -> Void)?

    /// See `focusFocusedTab()`.
    @ObservationIgnored var keyboardHandover: Task<Void, Never>?

    // MARK: Panes

    /// See `shownWorktree`.
    private(set) var heldWorktreeID: Worktree.ID?
    @ObservationIgnored private var paneHold: Task<Void, Never>?
    /// Roughly how long the switcher takes to settle on the new island.
    private static let paneHoldDuration = Duration.milliseconds(250)
    /// Pane frames in window coordinates with a top-left origin, reported by the pane views. Not
    /// observed: it changes on every layout pass.
    @ObservationIgnored var paneFrames: [Pane.ID: CGRect] = [:]
    /// The width each pane's content keeps while a column beside the panes slides; see `holdPanes`.
    private(set) var heldPaneWidths: [Pane.ID: CGFloat] = [:]
    /// The columns that are sliding, each with the number of its latest slide.
    @ObservationIgnored private var columnSlides: [LayoutColumn: Int] = [:]
    @ObservationIgnored private var slideCount = 0
    /// The frame of the `WorktreeTraceView` shown in place of the panes, in the same coordinates as
    /// `paneFrames`. `WorktreeFlight` uses it as its destination.
    @ObservationIgnored var contentCardFrame: CGRect?
    /// Picture of the worktree that another window took, or that is moving here.
    var trace: WorktreeTrace?
    /// Set while `WorktreeFlight` moves a worktree here. The panes are already mounted, but covered
    /// until the card arrives.
    var isWorktreeArriving = false
    /// The panes whose views are in this window right now, from their appearing to their
    /// disappearing. Observed, because another window waits on it before it mounts a worktree
    /// this one showed; see `isMountedElsewhere(_:)`.
    var mountedPanes: Set<Pane.ID> = [] {
        didSet { if mountedPanes.isEmpty { app.windowDidUnmount(self) } }
    }

    init(id: WindowPlace.ID, app: AppModel) {
        self.id = id
        self.app = app
        let layout = app.workspace.window(id: id)?.layout, defaults = UserDefaults.standard
        isSidebarCollapsed = layout?.isSidebarCollapsed ?? defaults.bool(forKey: LayoutDefaults.collapsesSidebar)
        showsInspector = layout?.showsInspector ?? defaults.object(forKey: LayoutDefaults.showsInspector) as? Bool ?? true
        inspectorTab = (layout?.inspectorTab ?? defaults.string(forKey: LayoutDefaults.inspectorTab)).flatMap(InspectorView.Tab.init) ?? .files
    }

    // MARK: Selection

    var place: WindowPlace? {
        app.workspace.window(id: id)
    }

    /// What the window's sidebar shows.
    var selectedIsland: Island? {
        place?.selectedIslandID.flatMap { app.workspace.island(id: $0) }
    }

    /// What the window's sidebar highlights and its title names, even while another window shows it.
    var selectedWorktree: Worktree? {
        place?.selectedWorktreeID.flatMap { app.workspace.worktree(id: $0) }
    }

    /// The selected worktree, unless another window shows it. Its panes are in this window, and the
    /// inspector, the status bar and every command that acts on "the worktree" go by this one.
    var openWorktree: Worktree? {
        app.workspace.openWorktreeID(in: id).flatMap { app.workspace.worktree(id: $0) }
    }

    /// The worktree the content area shows. Normally the open one, but right after an island
    /// switch made with the pointer it is still the worktree of the island being left.
    ///
    /// Mounting the new island's panes blocks the main thread for many frames. At the start of the
    /// switch that lands in the middle of the switcher's animation, so the island name froze while
    /// its highlight had already moved. At the end of the switch nothing is animating anymore.
    var shownWorktree: Worktree? {
        // Not once another window has taken it: a terminal can only be in one window.
        let held = heldWorktreeID.flatMap { app.workspace.window(holding: $0) == nil ? app.workspace.worktree(id: $0) : nil }
        return held ?? openWorktree
    }

    /// The selected worktree while another window shows it. The content area offers to bring it
    /// here or to go to that window.
    var worktreeOpenElsewhere: Worktree? {
        app.workspace.isBlocked(id) ? selectedWorktree : nil
    }

    /// Whether another window still has views of the worktree's panes. A web page or a terminal is
    /// one view that can be in one window only: mounted here while the other window still had it,
    /// a web view crashed the app and a terminal was left in neither. So the panes wait for the
    /// other window's views to be gone, which is not the same moment it let go of the worktree.
    func isMountedElsewhere(_ worktree: Worktree) -> Bool {
        let panes = Set(worktree.panes.map(\.id))
        return (app.windowModels + app.closingWindows).contains { $0 !== self && !$0.mountedPanes.isDisjoint(with: panes) }
    }

    /// The sessions on screen in this window: the selected tab of every pane.
    var visibleSessionIDs: [Session.ID] {
        openWorktree.map { app.workspace.visibleSessionIDs(in: $0.id) } ?? []
    }

    var focusedSessionID: Session.ID? {
        openWorktree.flatMap { app.workspace.focusedSessionID(in: $0.id) }
    }

    var focusedTab: Tab? {
        openWorktree?.focusedPane?.selectedTab
    }

    /// The runs on screen in this window: the selected tab of each pane of the open worktree.
    var visibleRunIDs: [UUID] {
        (openWorktree?.panes ?? []).compactMap { pane in
            if case .orchestrator(let id)? = pane.selectedTab?.content { id } else { nil }
        }
    }

    var focusedRunID: UUID? {
        if case .orchestrator(let id)? = focusedTab?.content { id } else { nil }
    }

    /// The chat the focused run's tab is showing, which Find, Zoom and the keyboard go to.
    var focusedRunChat: ChatSession? {
        focusedRunID.flatMap { app.orchestrator.entry(for: $0) }.flatMap(OrchestratorTab.displayedChat(of:))
    }

    /// - Parameter holdingPane: See `shownWorktree`. Only for switches made with the pointer. After
    ///   a shortcut the user may keep typing, and until the new pane is mounted those keys would
    ///   go to the old session.
    func select(island islandID: Island.ID, holdingPane: Bool = false) {
        let isSwitch = islandID != place?.selectedIslandID
        let leaving = shownWorktree?.id
        if isSwitch { SidebarTips.islandSwitched() }
        app.changingSelection(in: id, keyboard: isSwitch ? .wentToTab : .tabChanged) { $0.selectIsland(islandID) }
        // Its list comes back the way it was left.
        rowToReveal = nil
        guard holdingPane, isSwitch, let leaving, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        heldWorktreeID = leaving
        paneHold = Task { [weak self] in
            try? await Task.sleep(for: Self.paneHoldDuration)
            guard !Task.isCancelled else { return }
            self?.heldWorktreeID = nil
        }
    }

    func select(worktree worktreeID: Worktree.ID?, keyboard: KeyboardMove = .wentToTab) {
        guard let worktreeID, app.workspace.worktree(id: worktreeID) != nil else { return }
        app.changingSelection(in: id, keyboard: keyboard) { $0.selectWorktree(worktreeID) }
    }

    func select(session sessionID: Session.ID?) {
        app.select(session: sessionID, in: id)
    }

    func select(tab tabID: Tab.ID) {
        app.select(tab: tabID, in: id)
    }

    func selectIsland(at index: Int) {
        guard app.workspace.islands.indices.contains(index) else { return }
        select(island: app.workspace.islands[index].id)
    }

    /// The island before or after the selected one, wrapping around.
    func selectAdjacentIsland(offset: Int) {
        let islands = app.workspace.islands
        guard islands.count > 1, let index = islands.firstIndex(where: { $0.id == place?.selectedIslandID }) else { return }
        select(island: islands[(index + offset + islands.count) % islands.count].id)
    }

    /// Moves to the tab before or after the current one in the focused pane, wrapping around.
    func selectAdjacentTab(offset: Int) {
        guard let pane = openWorktree?.focusedPane, let current = pane.selectedTab,
              let index = pane.tabs.firstIndex(where: { $0.id == current.id })
        else { return }
        let count = pane.tabs.count
        select(tab: pane.tabs[(index + offset + count) % count].id)
    }

    /// ⌘1 to ⌘9; see `Pane.tab(forNumberKey:)`.
    func selectTab(forNumberKey number: Int) {
        if let tab = openWorktree?.focusedPane?.tab(forNumberKey: number) { select(tab: tab.id) }
    }

    /// Goes where a jump from outside the window would, which brings that window forward.
    func selectNextNeedingAttention() {
        guard let next = nextSessionNeedingAttention(after: focusedSessionID ?? focusedRunID, in: app.workspace, activities: app.activities) else { return }
        app.jump(to: next)
    }

    func focus(pane paneID: Pane.ID) {
        guard openWorktree?.focusedPaneID != paneID else { return }
        app.mutate { $0.focusPane(id: paneID) }
    }

    /// Any other selection should show right away.
    func releasePaneHold() {
        paneHold?.cancel()
        if heldWorktreeID != nil { heldWorktreeID = nil }
    }

    /// Bookkeeping after `AppModel.changingSelection`, for the window it acted in and every window
    /// whose place it moved. `old` is the worktree it had selected.
    func selectionChanged(from old: Worktree.ID?, placeMoved: Bool) {
        if placeMoved { rowToReveal = selectedWorktree?.id }
        if showsOnlyNeedsMe {
            needsMePin = ArchipelCore.needsMePin(
                after: needsMePin, movingFrom: old, to: selectedWorktree?.id, in: app.workspace, activities: app.activities
            )
        }
        if placeMoved { sidebarSelection = [] } else { pruneSidebarSelection() }
    }

    // MARK: Window

    /// The window the menu bar and everything outside a window act on; see `AppModel.activeWindow`.
    var isActive: Bool {
        app.activeWindowID == id
    }

    /// Whether any of the window is on screen: not closed, minimized or covered.
    var isVisible: Bool {
        nsWindow?.occlusionState.contains(.visible) == true
    }

    /// Whether the session or run is on screen here with enough of it showing to be looked at. The
    /// window with the keyboard always counts; another one may lie behind the app's other windows
    /// with only an edge of it left.
    func isInSight(_ session: Session.ID) -> Bool {
        let shown: [TabContent] = [.session(session), .orchestrator(runID: session)]
        let pane = openWorktree?.panes.first { $0.selectedTab.map { shown.contains($0.content) } == true }
        guard isVisible, let nsWindow, let pane else { return false }
        if contains(NSApp.keyWindow) { return true }
        // Not laid out yet.
        guard let frame = paneFrames[pane.id], let content = nsWindow.contentView else { return true }
        // Pane frames have their origin at the top left, AppKit's window at the bottom left.
        let inWindow = NSRect(x: frame.minX, y: content.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        let front = NSApp.orderedWindows.prefix { $0 !== nsWindow }.filter {
            $0.isVisible && $0.isOnActiveSpace && $0.styleMask.contains(.titled) && !contains($0)
        }
        return PaneSight.isInSight(nsWindow.convertToScreen(inWindow), behind: front.map(\.frame))
    }

    /// Whether the command palette or the tab switcher is up. They are drawn over the panes, so a
    /// click on one lands inside a pane's frame without being meant for it.
    var isOverlayPresented: Bool {
        palette.isPresented || switcher.isActive
    }

    func revealInspector(_ tab: InspectorView.Tab) {
        showsInspector = true
        inspectorTab = tab
    }

    /// Whether `window` is this one or a sheet on it.
    func contains(_ window: NSWindow?) -> Bool {
        guard let window, let nsWindow else { return false }
        return window === nsWindow || window.sheetParent === nsWindow
    }

    /// Brings Archipel and this window forward. The app keeps running without a window while agents
    /// work, so anything that says "show this session" has to be able to bring it back.
    func bringForward() {
        NSApp.activate()
        if let nsWindow {
            if nsWindow.isMiniaturized { nsWindow.deminiaturize(nil) }
            nsWindow.makeKeyAndOrderFront(nil)
        } else {
            // A closed window is gone, and only the scene can make a new one for this place.
            app.openWindowScene?(id)
        }
    }

    // MARK: Columns

    enum LayoutColumn { case sidebar, inspector }

    /// Keeps the content of every pane at one width while `column` slides. Returns the slide's number,
    /// for `releasePanes`. Laying a chat and a terminal out again on every frame dropped more than half
    /// of the frames, and programs in the terminal got a resize for each.
    ///
    /// `change` is the width all panes gain or lose together. Growing panes keep the width they have,
    /// shrinking ones take their final width right away, so content is never cut off.
    func holdPanes(for column: LayoutColumn, changingBy change: CGFloat) -> Int {
        slideCount += 1
        // Reversed mid-slide: the content already has the smaller width.
        if columnSlides.updateValue(slideCount, forKey: column) == nil {
            let total = paneFrames.values.map(\.width).reduce(0, +)
            if total > 0 {
                heldPaneWidths = paneFrames.reduce(into: [:]) { held, pane in
                    let width = heldPaneWidths[pane.key] ?? pane.value.width
                    let share = pane.value.width / total
                    held[pane.key] = max(1, (width + min(0, change) * share).rounded(.down))
                }
            }
        }
        return slideCount
    }

    /// Lets the content fill its pane again, unless a later slide of `column` is still running.
    func releasePanes(for column: LayoutColumn, slide: Int) {
        guard columnSlides[column] == slide else { return }
        columnSlides[column] = nil
        if columnSlides.isEmpty { heldPaneWidths = [:] }
    }

    // MARK: Open elsewhere

    /// Show Here: takes the worktree from the window that shows it.
    func showHere() {
        guard let worktree = worktreeOpenElsewhere else { return }
        select(worktree: worktree.id)
    }

    /// Whether another window shows the worktree, so that selecting it here takes it from there.
    func isOpenElsewhere(_ worktreeID: Worktree.ID) -> Bool {
        app.workspace.window(holding: worktreeID).map { $0.id != id } ?? false
    }

    /// One lookup for all of the island's rows.
    func worktreesOpenElsewhere(in island: Island?) -> Set<Worktree.ID> {
        guard let island, app.workspace.windows.count > 1 else { return [] }
        return Set(island.projects.lazy.flatMap(\.worktrees).map(\.id).filter(isOpenElsewhere))
    }

    /// Go to Window: brings forward the window that shows the worktree.
    func goToWindow(showing worktreeID: Worktree.ID) {
        guard let holder = app.workspace.window(holding: worktreeID) else { return }
        app.window(id: holder.id)?.bringForward()
    }

    /// Whether a sheet may be asked for now, bringing the window forward if so, since that is where
    /// sheets attach. Menu commands stay enabled under a sheet and with the window closed. A second
    /// sheet would wait and come up after the first is dismissed, and one asked for without a window
    /// would appear whenever that is next opened, by which time what it was for may be gone. Only
    /// this window's own sheet counts: one in another window does not stand in this one's way.
    func readyForSheet() -> Bool {
        if nsWindow?.attachedSheet != nil { return false }
        if nsWindow == nil || NSApp.keyWindow !== nsWindow { bringForward() }
        return true
    }

    // MARK: Machines

    /// `machine` is the one to start with. Nil starts with the one used last.
    func addRemoteProject(on machine: Machine.ID? = nil) {
        guard app.settings.remoteMachinesEnabled, readyForSheet() else { return }
        remoteProjectRequest = RemoteProjectRequest(machineID: machine)
    }

    /// With `reportsFailure` a sheet says why it didn't work.
    func connect(to machine: Machine, reportsFailure: Bool = true) {
        app.remoteMachines.connect(machine, from: .window(id, reportsFailure: reportsFailure))
    }

    // MARK: Palette

    /// `worktree` is the one the branch list switches; without it that is the open one.
    func present(_ mode: CommandPaletteModel.Mode, worktree: Worktree.ID? = nil) {
        // The palette is drawn over the window. With that closed, or behind Settings, it would come
        // up where nobody sees it and take the keyboard along.
        let key = NSApp.keyWindow
        // A sheet covers the window's content, so the palette would open behind it.
        if let nsWindow, key?.sheetParent === nsWindow || (key === nsWindow && key?.attachedSheet != nil) { return }
        if nsWindow == nil || key !== nsWindow { bringForward() }
        palette.present(mode, in: self, commands: app.paletteCommands?(self) ?? [], worktree: worktree)
    }

    /// Opens History in the command palette, for the views that offer it.
    func presentHistory() {
        present(.history)
    }

    /// Opens the command palette's branch list for a worktree, which need not be the open one: the
    /// sidebar's menu asks for the row it was opened on.
    func showBranches(of worktreeID: Worktree.ID) {
        present(.branches, worktree: worktreeID)
    }
}
