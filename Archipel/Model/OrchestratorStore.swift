import ArchipelCore
import ChatUI
import Foundation
import Observation

/// What the run's tab shows, kept with the run so it outlives the view: a tab that is switched
/// away from and back comes back to the same task.
@MainActor @Observable
final class OrchestratorViewState {
    /// The row shown on the right. Nil follows the run.
    var selection: RunItemID?
    /// True until the user picks a row themselves; the selection then stays where they put it.
    var followsActiveItem = true
    var detail = Detail.transcript
    /// The task whose tab the user picked last. Only that task shows an empty transcript when its
    /// chat is gone; any other falls back to what it still has.
    var detailChosenFor: RunItemID?
    /// A review shows its findings; this flips it to the reviewer's chat.
    var reviewShowsTranscript = false
    var listWidth: CGFloat = 264
    /// The goal as typed so far, until it is sent.
    var goalDraft = ""
    /// The goal field takes the cursor whenever this changes.
    private(set) var goalFocusRequests = 0
    /// The sheet that asks what the planner should change is open.
    var asksForChanges = false
    /// The hold `present(_:)` saw last. Kept here and not in the view, so coming back to the tab
    /// does not count as the hold arriving again.
    @ObservationIgnored private var presentedHold: RunHold?

    enum Detail: Hashable {
        case transcript, handoff, task
    }

    func requestGoalFocus() {
        goalFocusRequests += 1
    }

    /// Shows the row's conversation, even one a relaunch took away: the empty chat then says so,
    /// where another tab would hide that the place to answer is gone.
    func showTranscript(of item: RunItemID) {
        detail = .transcript
        detailChosenFor = item
    }

    /// Brings a hold forward once, when it arrives or a relaunch restores it. A task's question is
    /// answered in its chat, so the task opens there.
    func present(_ hold: RunHold?) {
        guard hold != presentedHold else { return }
        presentedHold = hold
        if case .blocker(let id, _)? = hold { showTranscript(of: .task(id)) }
    }
}

/// The live runs, one per orchestrator tab. They live here and not in the views for the reason
/// file buffers and web pages do: a view only exists while its tab is selected, and a run goes on
/// working when it is not.
///
/// Observed, so a tab's title and status appear when its run is loaded.
@MainActor @Observable
final class OrchestratorStore {
    final class Entry {
        let engine: RunEngine
        let runtime: ChatRunRuntime
        let viewState = OrchestratorViewState()
        /// What the run last reported to the app's attention, to report only changes.
        var attention = RunAttentionState.idle
        /// Stops the task that watches the run for its attention to change.
        var watcher: Task<Void, Never>?

        init(engine: RunEngine, runtime: ChatRunRuntime) {
            self.engine = engine
            self.runtime = runtime
        }

        var unsentGoal: String? {
            let goal = viewState.goalDraft
            return engine.run.hasStarted || goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : goal
        }
    }

    private(set) var entries: [UUID: Entry] = [:]
    /// Runs whose file could not be opened, with the reason to show in their tab.
    private(set) var unavailable: [UUID: String] = [:]

    /// Goals typed for runs that are not loaded and have not started, for when they are.
    @ObservationIgnored var keptGoals: [UUID: String] = [:]

    /// Those, and what is typed in the open ones.
    var unsentGoals: [UUID: String] {
        keptGoals.merging(entries.compactMapValues(\.unsentGoal)) { $1 }
    }

    func entry(for run: UUID) -> Entry? {
        entries[run]
    }

    func engine(for run: UUID) -> RunEngine? {
        entries[run]?.engine
    }

    func add(_ entry: Entry, for run: UUID) {
        unavailable[run] = nil
        entries[run] = entry
        if let goal = keptGoals.removeValue(forKey: run), !entry.engine.run.hasStarted { entry.viewState.goalDraft = goal }
    }

    /// The caller ends the run's agents.
    func release(_ run: UUID) {
        guard let entry = entries.removeValue(forKey: run) else { return }
        keptGoals[run] = entry.unsentGoal
        entry.watcher?.cancel()
    }

    func markUnavailable(_ run: UUID, reason: String) {
        unavailable[run] = reason
    }

    /// Lets go of the runs whose tab left the workspace, by whatever way: closing the tab, removing
    /// its worktree, project or island. Their agents are stopped. The run's file stays, so
    /// reopening the tab brings the run back as it was, held until the user resumes it.
    func retain(only runs: Set<UUID>) -> [OrchestratorRun] {
        var gone: [OrchestratorRun] = []
        for id in entries.keys.filter({ !runs.contains($0) }) {
            guard let entry = entries.removeValue(forKey: id) else { continue }
            keptGoals[id] = entry.unsentGoal
            entry.watcher?.cancel()
            gone.append(entry.engine.run)
            Task { await entry.engine.terminate() }
        }
        for id in unavailable.keys where !runs.contains(id) { unavailable[id] = nil }
        return gone
    }

    /// At app quit, which cannot wait for agents to wind down. Each run was saved at its last
    /// step, and the next launch settles whatever was in flight.
    func terminateAll() {
        for entry in entries.values {
            entry.watcher?.cancel()
            entry.runtime.terminateAll()
        }
    }
}
