import ArchipelCore
import ChatUI
import SwiftUI

/// The right side of the tab: whatever the selected row is about, with the run's bars under it.
struct RunDetail: View {
    let engine: RunEngine
    let runtime: ChatRunRuntime
    let viewState: OrchestratorViewState
    let run: OrchestratorRun
    let outline: RunOutline
    let selection: RunItemID
    let worktreeID: Worktree.ID
    let worktreeRoot: URL
    let isFocused: Bool
    let select: (RunItemID) -> Void

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                RunBars(
                    engine: engine,
                    hold: run.hold,
                    phase: run.phase,
                    draftEdited: run.draftEdited,
                    newerProposalAvailable: run.newerProposalAvailable,
                    persistenceError: engine.persistenceError,
                    names: RunBars.names(in: run),
                    selection: selection,
                    select: select
                )
                .equatable()
            }
    }

    @ViewBuilder
    private var content: some View {
        if !run.hasStarted {
            RunGoalView(engine: engine, settings: run.settings, isFocused: isFocused)
        } else {
            switch selection {
            case .planner:
                planner
            case .task(let id):
                if let task = run.plan.task(id: id) {
                    if run.isEditingPlan {
                        TaskEditor(engine: engine, task: task)
                            // A new editor per task, so one task's half-typed text never lands in another.
                            .id(id)
                    } else {
                        TaskDetail(
                            run: run,
                            task: task,
                            status: outline.allRows.first { $0.id == selection }?.status,
                            runtime: runtime,
                            viewState: viewState,
                            worktreeID: worktreeID,
                            worktreeRoot: worktreeRoot
                        )
                    }
                }
            case .review(let milestoneID, let round):
                if let review = run.review(milestoneID: milestoneID, round: round) {
                    ReviewDetail(
                        run: run,
                        review: review,
                        status: outline.allRows.first { $0.id == selection }?.status,
                        runtime: runtime,
                        viewState: viewState,
                        worktreeID: worktreeID,
                        worktreeRoot: worktreeRoot,
                        select: select
                    )
                }
            case .revision(let number):
                if let note = run.revisions.first(where: { $0.revision == number }) {
                    PlanRevisionView(run: run, note: note, select: select)
                }
            case .summary:
                RunSummaryView(run: run)
            }
        }
    }

    private var planner: some View {
        let id = run.plannerSessionID
        let isReplanning = if case .replanning = run.phase { true } else { false }
        return RunChatSlot(
            runtime: runtime,
            sessionID: id,
            session: id.flatMap(run.agentSession),
            worktreeID: worktreeID,
            runID: run.id,
            isRunActive: run.isActive,
            startingMessage: isReplanning ? "Starting the planner to revise the plan" : "Starting the planner"
        )
    }
}
