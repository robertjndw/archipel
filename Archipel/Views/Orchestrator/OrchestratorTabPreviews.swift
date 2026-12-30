#if DEBUG
import ArchipelCore
import SwiftUI

/// The whole tab in each state a run goes through. Selection follows the run, as it does for a
/// tab the user has not clicked around in yet.
private struct RunTabPreview: View {
    let model: AppModel
    let width: CGFloat

    /// `selection` picks a row the way a click would, which stops the selection from following.
    init(state: OrchestratorRun.PreviewState, model: AppModel? = nil, width: CGFloat = 980,
         selection: RunItemID? = nil, detail: OrchestratorViewState.Detail = .transcript, reviewTranscript: Bool = false) {
        let model = model ?? AppModel.orchestratorPreview(state)
        if let viewState = model.orchestrator.entry(for: OrchestratorPreviews.runID)?.viewState {
            if let selection {
                viewState.selection = selection
                viewState.followsActiveItem = false
            }
            viewState.detail = detail
            viewState.reviewShowsTranscript = reviewTranscript
        }
        self.model = model
        self.width = width
    }

    var body: some View {
        OrchestratorTabView(runID: OrchestratorPreviews.runID, tabID: UUID(), worktree: PreviewFixtures.mainWorktree, isFocused: true)
            .previewEnvironment(model)
            .frame(width: width, height: 640)
    }
}

#Preview("No Goal") { RunTabPreview(state: .noGoal) }
#Preview("No Goal, Dark") { RunTabPreview(state: .noGoal).preferredColorScheme(.dark) }
#Preview("Planning") { RunTabPreview(state: .planning) }
#Preview("Plan Proposed") { RunTabPreview(state: .planProposed) }
#Preview("Plan Edited, Dark") { RunTabPreview(state: .planEdited).preferredColorScheme(.dark) }
#Preview("Editing a Task") { RunTabPreview(state: .planEdited, selection: .task("T2")) }
#Preview("Editing a Task, Dark") { RunTabPreview(state: .planProposed, selection: .task("T1")).preferredColorScheme(.dark) }
#Preview("Running") { RunTabPreview(state: .running) }
#Preview("Running, Dark") { RunTabPreview(state: .running).preferredColorScheme(.dark) }
#Preview("Running, Narrow") { RunTabPreview(state: .running, width: 480) }
#Preview("Task with Live Chat") { RunTabPreview(state: .running, selection: .task("T2")) }
#Preview("Task with Live Chat, Dark") { RunTabPreview(state: .running, selection: .task("T2")).preferredColorScheme(.dark) }
#Preview("Task After Relaunch") { RunTabPreview(state: .running, model: .relaunchedRunPreview()) }
#Preview("Handoff") { RunTabPreview(state: .running, selection: .task("T1"), detail: .handoff) }
#Preview("Handoff, Dark") { RunTabPreview(state: .running, selection: .task("T1"), detail: .handoff).preferredColorScheme(.dark) }
#Preview("Task Info") { RunTabPreview(state: .running, selection: .task("T4"), detail: .task) }
#Preview("Blocked on a Question") { RunTabPreview(state: .blocked) }
#Preview("Check Failed") { RunTabPreview(state: .checkFailed) }
#Preview("Awaiting Sign-Off") { RunTabPreview(state: .signOff) }
#Preview("Review Findings") { RunTabPreview(state: .signOff, selection: .review(milestoneID: "M1", round: 1)) }
#Preview("Review Findings, Dark") { RunTabPreview(state: .signOff, selection: .review(milestoneID: "M1", round: 1)).preferredColorScheme(.dark) }
#Preview("Review Transcript") { RunTabPreview(state: .signOff, selection: .review(milestoneID: "M1", round: 1), reviewTranscript: true) }
#Preview("Plan Revised") { RunTabPreview(state: .revised, selection: .revision(1)) }
#Preview("Finished") { RunTabPreview(state: .finished) }
#Preview("Finished, Dark") { RunTabPreview(state: .finished).preferredColorScheme(.dark) }
#Preview("Stopped") { RunTabPreview(state: .stopped) }
#Preview("Unavailable") { RunTabPreview(state: .noGoal, model: .unavailableRunPreview()) }
/// The outline arriving. Making the tab wider than `OrchestratorTab.compactWidth` brings the outline
/// in by the same path the plan's arrival does: `showsOutline` turns true and the list slides in from
/// the leading edge while the detail gives it room. Use the live canvas and the button.
private struct OutlineArrivalPreview: View {
    @State private var isWide = false
    let model = AppModel.orchestratorPreview(.planProposed)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(isWide ? "Narrow" : "Widen") { isWide.toggle() }
            OrchestratorTabView(runID: OrchestratorPreviews.runID, tabID: UUID(), worktree: PreviewFixtures.mainWorktree, isFocused: true)
                .previewEnvironment(model)
                .frame(width: isWide ? 900 : 500, height: 560)
        }
        .padding(8)
    }
}

#Preview("Outline Arriving") { OutlineArrivalPreview() }
#endif
