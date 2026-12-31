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
    @Environment(\.contentWidthHold) private var widthHold
    @State private var isCompact = false
    @State private var hasMeasuredWidth = false
    /// The outline's width while its divider is dragged; the view state keeps it once let go.
    @State private var dragWidth: CGFloat?
    @State private var dragOrigin: CGFloat?

    var body: some View {
        let engine = entry.engine
        let viewState = entry.viewState
        let run = engine.run
        let hold = run.openHold(userTurns: engine.userTurns)
        let plannerAsks = engine.pendingQuestions.contains { $0.role == .planner }
        let asking = RunOutline.items(waitingFor: engine.pendingPermissions, in: run)
        let outline = RunOutline(run, plannerAsks: plannerAsks, waiting: Set(asking), userTurns: engine.userTurns)
        let active = RunOutline.activeItem(of: run)
        let selection = OrchestratorTab.resolvedSelection(viewState.selection, in: run)
        let showsOutline = !isCompact
        let plannerIsAnswering = run.plannerSessionID.map(engine.userTurns.contains) ?? false
        // A run that is only its planner has nothing to pick between.
        let picker: OrchestratorHeader.ItemPicker? = isCompact && outline.allRows.count > 1
            ? .init(outline: outline, current: selection) : nil
        VStack(spacing: 0) {
            OrchestratorHeader(
                engine: engine,
                summary: Self.summary(
                    of: run, hold: hold, waiting: !asking.isEmpty ? .permission : plannerAsks ? .question : nil, plannerIsAnswering: plannerIsAnswering,
                    awaitedMachine: model.machineAwaited(byRun: run.id), picker: picker
                ),
                select: select,
                requestChanges: { viewState.asksForChanges = true }
            )
            .equatable()
            Divider()
            let listWidth = dragWidth ?? viewState.listWidth
            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    if showsOutline {
                        HStack(spacing: 0) {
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
                            .frame(width: listWidth)
                            divider(viewState: viewState)
                                .frame(width: Self.dividerWidth)
                        }
                        // The pane's surface, so the chat does not show through on the way.
                        .background(Color(nsColor: .textBackgroundColor))
                        .transition(reduceMotion ? .crossfade : .move(edge: .leading))
                    }
                }
                .animation(reduceMotion ? nil : Motion.page, value: showsOutline)
                // Above the detail, which would otherwise take the clicks on its side of the hairline. Not
                // written after it, so that the outline is still read first.
                .zIndex(1)
                RunDetail(
                    engine: engine,
                    runtime: entry.runtime,
                    viewState: viewState,
                    run: run,
                    hold: hold,
                    outline: outline,
                    // The outline lists these over the plan while there is room for it.
                    planProblems: showsOutline ? [] : run.planProblems,
                    selection: selection,
                    worktreeID: worktreeID,
                    worktreeRoot: worktreeRoot,
                    isFocused: isFocused,
                    waitingForPermission: {
                        let named = hold.map(Self.namesItem) == true ? active : nil
                        return asking.filter { $0 != selection && $0 != named }
                    }(),
                    select: select
                )
                .environment(\.contentWidthHold, widthHold.inset(by: showsOutline ? listWidth + Self.dividerWidth : 0))
                // The detail takes its final width at once and only the outline moves, over the room
                // that leaves. Animated along, a long chat would rewrap on every frame, often while a
                // sidebar is resizing the pane as well.
                .padding(.leading, showsOutline ? listWidth + Self.dividerWidth : 0)
            }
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
        .sheet(isPresented: Bindable(viewState).asksForChanges) {
            RequestChangesSheet(isOptional: RequestChangesSheet.isOptional(for: run.hold)) { engine.requestChanges($0) }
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

    private static let dividerWidth: CGFloat = 1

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
    }

    // MARK: Summaries

    /// The outline's placeholder for the plan. Only a run that can still get a plan has one.
    private static func planPlaceholder(for run: OrchestratorRun) -> RunOutlineList.PlanPlaceholder? {
        guard run.isActive, !run.hasPlan else { return nil }
        // A run that is held while planning has nobody at work on the plan.
        return run.hasStarted && run.hold == nil ? .drafting : .empty
    }

    private static func summary(
        of run: OrchestratorRun, hold: RunHold?, waiting: AttentionReason?, plannerIsAnswering: Bool, awaitedMachine: String?, picker: OrchestratorHeader.ItemPicker?
    ) -> OrchestratorHeader.Summary {
        let progress = run.progress
        let (status, symbol, label) = headerStatus(of: run, hold: hold, waiting: waiting, plannerIsAnswering: plannerIsAnswering, awaitedMachine: awaitedMachine)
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
            isPausing: run.isPausing,
            canRequestChanges: run.canRevisePlan,
            settings: run.settings,
            canChangeCheckpoints: run.attempts.isEmpty,
            picker: picker
        )
    }

    private static func headerStatus(
        of run: OrchestratorRun, hold: RunHold?, waiting: AttentionReason?, plannerIsAnswering: Bool, awaitedMachine: String?
    ) -> (RunItemStatus?, String?, String) {
        switch run.phase {
        case .completed: return (.done, nil, String(localized: "Finished"))
        case .stopped: return (nil, "stop.circle", String(localized: "Stopped"))
        default: break
        }
        let needsUser = RunItemStatus.needsUser(waiting ?? .question)
        switch hold {
        case .userPaused? where waiting != nil: return (needsUser, nil, String(localized: "Needs you"))
        case .userPaused? where run.isPausing: return (.working, nil, String(localized: "Pausing"))
        case .userPaused?, .interrupted?: return (.interrupted, nil, String(localized: "Paused"))
        case .some: return (needsUser, nil, String(localized: "Needs you"))
        case nil: break
        }
        if waiting != nil || run.isEditingPlan { return (needsUser, nil, String(localized: "Needs you")) }
        if !run.hasStarted { return (nil, "circle.dashed", String(localized: "Not started")) }
        if let awaitedMachine { return (nil, "hourglass", String(localized: "Waiting for \(awaitedMachine)")) }
        if run.phase == .planning {
            let thinking = run.agentSessions.last { $0.role == .planner }.map(RunAttention.isWorking) ?? true
            return thinking || plannerIsAnswering ? (.working, nil, String(localized: "Planning")) : (nil, "text.bubble", String(localized: "Your turn"))
        }
        return (.working, nil, String(localized: "Working"))
    }

    static func namesItem(_ hold: RunHold) -> Bool {
        switch hold {
        case .blocker, .signOff, .stalled, .reviewCapReached, .checkFailed, .checkpointFailed, .plannerNeedsUser: true
        case .userPaused, .interrupted, .limit, .agentUnavailable, .branchChanged: false
        }
    }
}
