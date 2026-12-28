import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// An orchestrator run in a tab: one header over the outline and the detail. The same structure
/// in every phase, also before the goal is sent, so a new run does not look like a chat and
/// nothing jumps when it moves on: without a plan the outline shows the planner and a
/// placeholder for the tasks.
struct OrchestratorTabView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowModel.self) private var window
    private let runID: UUID
    private let tabID: ArchipelCore.Tab.ID
    private let worktreeID: Worktree.ID
    private let worktreeRoot: URL
    private let isFocused: Bool

    init(runID: UUID, tabID: ArchipelCore.Tab.ID, worktree: Worktree, isFocused: Bool) {
        self.runID = runID
        self.tabID = tabID
        // The worktree itself changes with every session in it; the tab needs where it is.
        worktreeID = worktree.id
        worktreeRoot = worktree.path
        self.isFocused = isFocused
    }

    var body: some View {
        Group {
            if let reason = model.orchestrator.unavailable[runID] {
                unavailable(reason)
            } else if let entry = model.orchestrator.entry(for: runID) {
                if entry.engine.isReadOnly {
                    unavailable(String(localized: "This run was made by a newer version of Archipel. Update Archipel to open it."))
                } else {
                    RunTabContent(
                        entry: entry,
                        worktreeID: worktreeID,
                        worktreeRoot: worktreeRoot,
                        isFocused: isFocused
                    )
                }
            } else {
                OrbitIndicator()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The pane's own surface, the one a chat is drawn on.
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func unavailable(_ reason: String) -> some View {
        ContentUnavailableView {
            Label("Run Unavailable", systemImage: OrchestratorTab.symbolName)
        } description: {
            Text(reason)
        } actions: {
            Button("Close Tab") { window.close(tab: tabID) }
                .buttonStyle(.glass)
                .untinted()
                .controlSize(.large)
        }
        // ContentUnavailableView only takes its ideal height.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The run itself. Reads the run once and hands each part the values it shows, so a part redraws
/// only when its own values change; the chat on the right redraws only for its own session.
private struct RunTabContent: View {
    let entry: OrchestratorStore.Entry
    let worktreeID: Worktree.ID
    let worktreeRoot: URL
    let isFocused: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCompact = false
    @State private var hasMeasuredWidth = false
    /// The outline's width while its divider is dragged; the view state keeps it once let go.
    @State private var dragWidth: CGFloat?
    @State private var dragOrigin: CGFloat?

    var body: some View {
        let engine = entry.engine
        let viewState = entry.viewState
        let run = engine.run
        let plannerAsks = engine.pendingQuestions.contains { $0.role == .planner }
        let outline = RunOutline(run, plannerAsks: plannerAsks)
        let active = RunOutline.activeItem(of: run)
        let selection = OrchestratorTab.resolvedSelection(viewState.selection, in: run)
        let showsOutline = !isCompact
        let waiting = Self.waitingItems(in: run, pending: engine.pendingPermissions)
        // A run that is only its planner has nothing to pick between.
        let picker: OrchestratorHeader.ItemPicker? = isCompact && outline.allRows.count > 1
            ? .init(outline: outline, current: selection) : nil
        VStack(spacing: 0) {
            OrchestratorHeader(
                engine: engine,
                summary: Self.summary(of: run, waiting: !waiting.isEmpty || plannerAsks, awaitedMachine: model.machineAwaited(byRun: run.id), picker: picker),
                select: select
            )
            .equatable()
            Divider()
            HStack(spacing: 0) {
                if showsOutline {
                    RunOutlineList(
                        engine: engine,
                        viewState: viewState,
                        outline: outline,
                        milestoneIDs: run.plan.milestones.map(\.id),
                        isEditing: run.isEditingPlan,
                        planProblems: run.planProblems,
                        placeholder: Self.planPlaceholder(for: run)
                    )
                    .equatable()
                    .frame(width: dragWidth ?? viewState.listWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    divider(viewState: viewState)
                        .transition(.opacity)
                }
                RunDetail(
                    engine: engine,
                    runtime: entry.runtime,
                    viewState: viewState,
                    run: run,
                    outline: outline,
                    selection: selection,
                    worktreeID: worktreeID,
                    worktreeRoot: worktreeRoot,
                    isFocused: isFocused,
                    waitingForPermission: {
                        // Without the hold, the list is only the rows with a permission request.
                        var permissionsOnly = run
                        permissionsOnly.hold = nil
                        let named = run.hold.map(Self.namesItem) == true ? active : nil
                        return Self.waitingItems(in: permissionsOnly, pending: engine.pendingPermissions)
                            .filter { $0 != selection && $0 != named }
                    }(),
                    select: select
                )
            }
            .animation(reduceMotion ? nil : Motion.page, value: showsOutline)
        }
        // Measures the room the pane offers, not what the content takes. A bar's buttons do not
        // shrink, so in a narrow layout pass the content can be wider than the pane, and that width
        // moves as the bar folds its buttons; measuring it flipped the layout back and forth at
        // launch and could leave it compact in a wide pane.
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: Bool.self) { $0.size.width < OrchestratorTab.compactWidth } action: { compact in
            // The first measurement is how the tab opens, not a change. Animated, a narrow pane
            // would slide the outline away every time it shows the run.
            guard hasMeasuredWidth else {
                hasMeasuredWidth = true
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { isCompact = compact }
                return
            }
            isCompact = compact
        }
        // While following, the selection goes where the work is.
        .onChange(of: active, initial: true) { _, active in
            guard viewState.followsActiveItem else { return }
            viewState.selection = active
        }
        // Clicking a task while editing the plan turns following off. Starting the run turns it
        // back on, or a finished run would keep showing that task instead of the summary.
        .onChange(of: run.isEditingPlan) { wasEditing, isEditing in
            guard wasEditing, !isEditing else { return }
            viewState.selection = active
            viewState.followsActiveItem = true
        }
        // A row that is gone, such as a task a re-plan dropped, gives way to the active one, so
        // some row is always highlighted.
        .onChange(of: outline) {
            if let selected = viewState.selection, !run.contains(selected) { viewState.selection = active }
        }
        // A hold is the run asking for something, so it brings its row forward even after the
        // user wandered off.
        .onChange(of: run.hold) { old, new in
            guard let new, new != old, Self.namesItem(new) else { return }
            viewState.selection = active
            viewState.followsActiveItem = true
        }
    }

    private func select(_ item: RunItemID) {
        let viewState = entry.viewState
        viewState.selection = item
        viewState.followsActiveItem = item == RunOutline.activeItem(of: entry.engine.run)
    }

    // MARK: Divider

    /// Drawn and dragged the way the panes' own divider is in `PaneStack`.
    private func divider(viewState: OrchestratorViewState) -> some View {
        Divider()
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(.rect)
                    .pointerStyle(.columnResize)
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let origin = dragOrigin ?? viewState.listWidth
                                dragOrigin = origin
                                dragWidth = min(max(origin + drag.translation.width, OrchestratorTab.minimumListWidth), OrchestratorTab.maximumListWidth)
                            }
                            .onEnded { _ in
                                if let dragWidth { viewState.listWidth = dragWidth }
                                dragWidth = nil
                                dragOrigin = nil
                            }
                    )
                    .accessibilityHidden(true)
            }
            // Above the detail, which would otherwise take the clicks on its side of the hairline.
            .zIndex(1)
    }

    // MARK: Summaries

    /// The outline's placeholder for the plan. Only a run that can still get a plan has one.
    private static func planPlaceholder(for run: OrchestratorRun) -> RunOutlineList.PlanPlaceholder? {
        guard run.isActive, !run.hasPlan else { return nil }
        // A run that is held while planning has nobody at work on the plan.
        return run.hasStarted && run.hold == nil ? .drafting : .empty
    }

    private static func summary(of run: OrchestratorRun, waiting: Bool, awaitedMachine: String?, picker: OrchestratorHeader.ItemPicker?) -> OrchestratorHeader.Summary {
        let progress = run.progress
        let (status, symbol, label) = headerStatus(of: run, waiting: waiting, awaitedMachine: awaitedMachine)
        return OrchestratorHeader.Summary(
            title: run.displayTitle,
            isActive: run.isActive,
            hasStarted: run.hasStarted,
            status: status,
            statusSymbol: symbol,
            statusLabel: label,
            done: progress.done,
            total: progress.total,
            isEditingPlan: run.isEditingPlan,
            canApprove: !run.plan.isEmpty,
            isPlanApproved: run.hasStarted && run.phase != .planning && run.phase != .awaitingPlanApproval,
            autonomy: RunAutonomy.Choice(run.settings),
            canPause: OrchestratorTab.pauseAction(for: run) == .pause,
            canResume: OrchestratorTab.pauseAction(for: run) == .resume,
            settings: run.settings,
            canChangeCheckpoints: run.attempts.isEmpty,
            picker: picker
        )
    }

    private static func headerStatus(of run: OrchestratorRun, waiting: Bool, awaitedMachine: String?) -> (RunItemStatus?, String?, String) {
        switch run.phase {
        case .completed: return (.done, nil, String(localized: "Finished"))
        case .stopped: return (nil, "stop.circle", String(localized: "Stopped"))
        default: break
        }
        switch run.hold {
        case .userPaused?, .interrupted?: return (.interrupted, nil, String(localized: "Paused"))
        case .some: return (.needsUser, nil, String(localized: "Needs you"))
        case nil: break
        }
        if waiting || run.isEditingPlan { return (.needsUser, nil, String(localized: "Needs you")) }
        if !run.hasStarted { return (nil, "circle.dashed", String(localized: "Not started")) }
        if let awaitedMachine { return (nil, "hourglass", String(localized: "Waiting for \(awaitedMachine)")) }
        if run.phase == .planning {
            let thinking = run.agentSessions.last { $0.role == .planner }.map(RunAttention.isWorking) ?? true
            return thinking ? (.working, nil, String(localized: "Planning")) : (nil, "text.bubble", String(localized: "Your turn"))
        }
        return (.working, nil, String(localized: "Working"))
    }

    /// What waits for the user, for the header's status and the bottom bars: the row a hold names,
    /// then every row with a permission request, oldest first. A pause of the user's own is not
    /// news to them.
    static func waitingItems(in run: OrchestratorRun, pending: [PendingPermission]) -> [RunItemID] {
        var items: [RunItemID] = []
        // A pause and a relaunch are quiet everywhere else in the app: the run waits, but for
        // nothing the user has to decide. The bar at the bottom says so and offers Resume.
        if let hold = run.hold, hold != .userPaused, hold != .interrupted {
            items.append(RunOutline.activeItem(of: run))
        }
        for permission in pending {
            let item: RunItemID? = switch permission.role {
            case .planner: .planner
            case .worker: permission.taskID.map { .task($0) }
            case .reviewer: run.reviews.last { $0.sessionID == permission.ask.sessionID }
                .map { .review(milestoneID: $0.milestoneID, round: $0.round) }
            }
            if let item, !items.contains(item) { items.append(item) }
        }
        return items
    }

    static func namesItem(_ hold: RunHold) -> Bool {
        switch hold {
        case .blocker, .signOff, .stalled, .reviewCapReached, .checkFailed, .checkpointFailed, .plannerNeedsUser: true
        case .userPaused, .interrupted, .limit, .agentUnavailable: false
        }
    }
}
