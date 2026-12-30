import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// The right side of the tab: whatever the selected row is about, with the run's bars under it.
struct RunDetail: View {
    let engine: RunEngine
    let runtime: ChatRunRuntime
    let viewState: OrchestratorViewState
    let run: OrchestratorRun
    /// The run's hold unless the agent is at work on the user's answer to it.
    let hold: RunHold?
    let outline: RunOutline
    let planProblems: [String]
    let selection: RunItemID
    let worktreeID: Worktree.ID
    let worktreeRoot: URL
    let isFocused: Bool
    /// Rows other than this one with a permission request that no hold already names.
    let waitingForPermission: [RunItemID]
    let select: (RunItemID) -> Void

    /// Optional, so the previews can go without one.
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let viewState = viewState
        let select = select
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if run.isActive, run.hasStarted, let machine = worktreeRoot.machineID { RunMachineState(machineID: machine) }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                RunBars(
                    engine: engine,
                    hold: hold,
                    phase: run.phase,
                    isPausing: run.isPausing,
                    recordsCommits: run.settings.checkpointMode == .commits,
                    canFixCheckpoint: run.canFixCheckpoint,
                    canRevisePlan: run.canRevisePlan,
                    planProblems: planProblems,
                    draftEdited: run.draftEdited,
                    newerProposalAvailable: run.newerProposalAvailable,
                    persistenceError: engine.persistenceError,
                    plannerIsOpen: run.agentSessions.contains { $0.role == .planner && $0.endedAt == nil },
                    names: RunBars.names(in: run),
                    waitingForPermission: waitingForPermission,
                    firstWaitingTitle: waitingForPermission.first.flatMap { item in outline.allRows.first { $0.id == item }?.title },
                    selection: selection,
                    shownTranscript: shownTranscript,
                    select: select,
                    requestChanges: { viewState.asksForChanges = true },
                    switchBack: { branch in switchBack(to: branch) },
                    showTranscript: { item in
                        select(item)
                        viewState.showTranscript(of: item)
                    },
                    follow: { item in
                        viewState.selection = item
                        viewState.followsActiveItem = true
                    }
                )
                .equatable()
            }
            // A question is answered in the chat, so a hold that asks one opens it, once: what the
            // user picks after that stands, also across switching tabs.
            .onChange(of: run.hold, initial: true) { _, hold in viewState.present(hold) }
    }

    private func switchBack(to branch: String) {
        let (model, engine, worktreeID) = (model, engine, worktreeID)
        let window = window ?? model.activeWindow
        Task {
            switch await model.attemptBranchSwitch(of: worktreeID, to: .local(branch), askingIn: window) {
            case .switched: engine.resume()
            case .refused(let message): model.reportBranchSwitchRefusal(message)
            // The bar stays, and Resume or Switch Back goes on once the question is answered.
            case .awaitingRelease, .cancelled: break
            }
        }
    }

    /// The row whose conversation the detail shows, for a bar that would otherwise lead there.
    private var shownTranscript: RunItemID? {
        guard run.hasStarted else { return nil }
        switch selection {
        case .planner:
            return .planner
        case .task(let id):
            guard !run.isEditingPlan, let session = run.attempts(for: id).last?.sessionID else { return nil }
            let hasChat = OrchestratorTab.hasConversation(session, in: run, runtime: runtime)
            return OrchestratorTab.taskDetailMode(viewState, in: run, taskID: id, hasChat: hasChat) == .transcript ? selection : nil
        case .review, .revision, .summary:
            return nil
        }
    }

    private var content: some View {
        ZStack {
            startedContent
            // Fades and sinks over the planner's chat. The transition has its own animation, so the
            // chat is not animated.
            ZStack {
                if !run.hasStarted {
                    RunGoalView(engine: engine, viewState: viewState, settings: run.settings, isFocused: isFocused, sharesWorktree: model.sharesWorktree(run: run.id))
                        .transition(reduceMotion ? .handOver : .asymmetric(
                            insertion: .identity,
                            removal: .opacity.combined(with: .offset(y: 12)).animation(Motion.change)
                        ))
                }
            }
            .allowsHitTesting(!run.hasStarted)
        }
    }

    @ViewBuilder
    private var startedContent: some View {
        if run.hasStarted {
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
                            worktreeRoot: worktreeRoot,
                            isFocused: isFocused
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
                        isFocused: isFocused,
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

    @ViewBuilder
    private var planner: some View {
        let id = run.plannerSessionID
        let isReplanning = if case .replanning = run.phase { true } else { false }
        if let id, !OrchestratorTab.hasConversation(id, in: run, runtime: runtime) {
            PlannerRecap(run: run)
        } else {
            RunChatSlot(
                item: .planner,
                runtime: runtime,
                sessionID: id,
                session: id.flatMap(run.agentSession),
                worktreeID: worktreeID,
                runID: run.id,
                isRunActive: run.isActive,
                startingMessage: isReplanning ? String(localized: "Starting the planner to revise the plan") : String(localized: "Starting the planner"),
                isFocused: isFocused
            )
        }
    }
}

/// Says that the run's machine is away, the way it is said over a chat there. A view of its own, so
/// that a connection that keeps trying redraws nothing else.
private struct RunMachineState: View {
    /// Optional, so the previews can go without one.
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(AppModel.self) private var model
    let machineID: UUID

    var body: some View {
        let machine = model.remoteMachines.machine(machineID)
        RemoteSessionOverlay(
            obstacle: model.obstacle(on: machineID), machineName: machine?.name ?? String(localized: "The machine"),
            background: nil, connect: { if let machine { window?.connect(to: machine) } }, useHere: {}
        )
        // Below `RunDetailHeader`, whose picker still works while the machine is away.
        .padding(.top, 52)
    }
}

/// The planner's row once its conversation is gone, as after a relaunch: what the conversation
/// came to, which is the goal and the plan's own summary and context.
struct PlannerRecap: View {
    let run: OrchestratorRun

    var body: some View {
        VStack(spacing: 0) {
            RunDetailHeader(title: String(localized: "Planner"), subtitle: subtitle) { EmptyView() }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    part(String(localized: "Goal"), AttributedString(run.goal))
                    part(String(localized: "Plan"), AttributedString(inlineCode: run.plan.summary))
                    part(String(localized: "Context"), AttributedString(inlineCode: run.plan.context))
                    Label(note, systemImage: "text.bubble")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// A planner session that never reported ready had no conversation for a relaunch to lose.
    private var note: String {
        let session = run.plannerSessionID.flatMap(run.agentSession)
        return session?.isReady == false
            ? String(localized: "The planner's session ended before it started.")
            : String(localized: "The planner's conversation isn't kept after a relaunch.")
    }

    private var subtitle: String {
        let milestones = run.plan.milestones.count
        let tasks = run.plan.allTasks.filter { $0.status != .dropped }.count
        guard tasks > 0 else { return String(localized: "No plan yet") }
        return [
            milestones == 1 ? String(localized: "1 milestone") : String(localized: "\(milestones) milestones"),
            tasks == 1 ? String(localized: "1 task") : String(localized: "\(tasks) tasks"),
        ].joined(separator: ", ")
    }

    @ViewBuilder
    private func part(_ title: String, _ text: AttributedString) -> some View {
        if text.characters.contains(where: { !$0.isWhitespace }) {
            VStack(alignment: .leading, spacing: 8) {
                RunSectionTitle(title)
                Text(text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#if DEBUG
#Preview("Planner After Relaunch") {
    PlannerRecap(run: .preview(.running))
        .frame(width: 640, height: 420)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
