import AgentKit
import ArchipelCore
import ChatUI
import SwiftUI

/// How an orchestrator tab names itself wherever tabs are listed: the tab row, the tab switcher,
/// menus and Settings. One place, so a run is recognizable as the same thing everywhere.
enum OrchestratorTab {
    static let symbolName = "point.3.filled.connected.trianglepath.dotted"
    static let kindName = String(localized: "Orchestrator")
    /// A run's title until it has a goal.
    static let defaultTitle = String(localized: "New Run")

    /// Below this width the outline gives its room to the detail, and the header picks the item.
    nonisolated static let compactWidth: CGFloat = 520
    static let minimumListWidth: CGFloat = 200
    static let maximumListWidth: CGFloat = 420

    /// The chat on the right, for the commands that act on "the chat in front of you": Find, Zoom
    /// and the keyboard focus. Nil when the right side shows something other than a chat.
    @MainActor
    static func displayedChat(of entry: OrchestratorStore.Entry) -> ChatSession? {
        let run = entry.engine.run
        guard let id = displayedSessionID(in: run, viewState: entry.viewState, runtime: entry.runtime) else { return nil }
        return entry.runtime.chat(for: id)
    }

    /// The session whose chat the detail shows, by the same rules the detail itself follows.
    @MainActor
    static func displayedSessionID(in run: OrchestratorRun, viewState: OrchestratorViewState, runtime: ChatRunRuntime) -> UUID? {
        guard run.hasStarted else { return nil }
        switch resolvedSelection(viewState.selection, in: run) {
        case .planner:
            return run.plannerSessionID
        case .task(let id):
            guard !run.isEditingPlan, let session = run.attempts(for: id).last?.sessionID else { return nil }
            let mode = taskDetailMode(viewState, in: run, taskID: id, hasChat: hasConversation(session, in: run, runtime: runtime))
            return mode == .transcript ? session : nil
        case .review(let milestoneID, let round):
            guard viewState.reviewShowsTranscript else { return nil }
            return run.review(milestoneID: milestoneID, round: round)?.sessionID
        case .revision, .summary:
            return nil
        }
    }

    /// The row the detail shows: what is selected while it still exists, else what the run is
    /// busy with. A re-plan can drop the selected task, and the detail must not go blank for it.
    static func resolvedSelection(_ selection: RunItemID?, in run: OrchestratorRun) -> RunItemID {
        if let selection, run.contains(selection) { return selection }
        return RunOutline.activeItem(of: run)
    }

    /// A task's tab, settled against what the task has. No attempt yet shows the task itself, and
    /// no handoff yet shows the transcript. A transcript whose chat is gone, as after a relaunch,
    /// gives way to the handoff or the task, unless the user picked it for this very task.
    static func taskDetailMode(_ viewState: OrchestratorViewState, in run: OrchestratorRun, taskID: String, hasChat: Bool) -> OrchestratorViewState.Detail {
        let hasAttempt = !run.attempts(for: taskID).isEmpty
        let hasHandoff = run.latestHandoff(for: taskID) != nil
        let chosen = viewState.detailChosenFor == .task(taskID)
        switch viewState.detail {
        case .handoff where !hasHandoff:
            return hasAttempt && hasChat ? .transcript : .task
        case .transcript where !hasAttempt:
            return .task
        case .transcript where !hasChat && !chosen:
            return hasHandoff ? .handoff : .task
        default:
            return viewState.detail
        }
    }

    /// Whether a session's chat is there to show, or is on its way: one still starting has no chat
    /// yet but will. One that ended without a chat, as every session does across a relaunch, will not.
    @MainActor
    static func hasConversation(_ session: UUID, in run: OrchestratorRun, runtime: ChatRunRuntime) -> Bool {
        runtime.chat(for: session) != nil || run.agentSession(session).map { $0.endedAt == nil } ?? false
    }

    /// Agents end their replies with a block of JSON for the app. In the chat each is one quiet line.
    static let foldedBlocks: [String: String] = [
        StructuredReplyKind.plan.rawValue: String(localized: "Plan proposed"),
        StructuredReplyKind.handoff.rawValue: String(localized: "Handoff"),
        StructuredReplyKind.findings.rawValue: String(localized: "Review findings"),
    ]

    static func presentation(for role: RunRole) -> ChatPresentation {
        let placeholder = switch role {
        case .planner: String(localized: "Reply to the planner")
        case .worker: String(localized: "Message this task's agent")
        case .reviewer: String(localized: "Message the reviewer")
        }
        return ChatPresentation(welcomeTitle: nil, composerPlaceholder: placeholder, foldedBlocks: foldedBlocks)
    }
}

extension OrchestratorRun {
    /// The user has said what the run is for. Before that the tab only asks for the goal.
    var hasStarted: Bool {
        !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !agentSessions.isEmpty
    }

    var hasPlan: Bool { !plan.milestones.isEmpty }

    /// The draft is the user's to change only while it waits for their approval.
    var isEditingPlan: Bool { phase == .awaitingPlanApproval }

    /// The planner chat the planner row shows: the current re-plan while one runs, else the
    /// planning conversation, which is the last planner session from before the first task. A
    /// conversation reopened after a relaunch is a new session of the same conversation.
    var plannerSessionID: UUID? {
        let planners = agentSessions.filter { $0.role == .planner }
        if case .replanning = phase { return planners.last?.id }
        let firstTask = attempts.map(\.startedAt).min() ?? .distantFuture
        return planners.last { $0.startedAt <= firstTask }?.id ?? planners.first?.id
    }

    func review(milestoneID: String?, round: Int) -> ReviewRound? {
        reviews.first { $0.milestoneID == milestoneID && $0.round == round }
    }

    func taskTitle(_ id: String) -> String {
        guard let task = plan.task(id: id) else { return id }
        return task.title.isEmpty ? task.id : task.title
    }

    func milestoneTitle(_ id: String?) -> String {
        guard let id else { return String(localized: "The run") }
        guard let milestone = plan.milestones.first(where: { $0.id == id }) else { return id }
        return milestone.title.isEmpty ? milestone.id : milestone.title
    }

    func contains(_ item: RunItemID) -> Bool {
        switch item {
        case .planner: true
        case .task(let id): plan.task(id: id).map { $0.status != .dropped } ?? false
        case .review(let milestoneID, let round): review(milestoneID: milestoneID, round: round) != nil
        case .revision(let number): revisions.contains { $0.revision == number }
        case .summary: phase == .completed || phase == .stopped
        }
    }

    /// The agent a session runs, for its logo.
    func agentSymbolName(ofSession id: UUID) -> String {
        agentSession(id)?.agent.adapter.symbolName ?? "sparkles"
    }
}

extension RunItemStatus {
    /// How a row's state is said: its accessibility value and the detail's status line.
    var word: String {
        switch self {
        case .queued: String(localized: "queued")
        case .working: String(localized: "working")
        case .needsUser: String(localized: "needs you")
        case .done: String(localized: "done")
        case .failed: String(localized: "failed")
        case .blocked: String(localized: "blocked")
        case .interrupted: String(localized: "interrupted")
        }
    }
}

extension RunItemID {
    /// What kind of row this is, for VoiceOver.
    var kindName: String {
        switch self {
        case .planner: String(localized: "Planner")
        case .task: String(localized: "Task")
        case .review: String(localized: "Review")
        case .revision: String(localized: "Plan change")
        case .summary: String(localized: "Summary")
        }
    }

    var taskID: String? {
        if case .task(let id) = self { id } else { nil }
    }
}

extension RunAutonomy {
    /// The four ways a run can be supervised, as the autonomy menu offers them. The first exists
    /// only before the plan is approved: it is about the approval itself.
    nonisolated enum Choice: CaseIterable {
        case startWithoutApproval, handsOff, milestoneSignOff, askEverything

        var title: String {
            switch self {
            case .startWithoutApproval: String(localized: "Start Without Approval")
            case .handsOff: String(localized: "Approve Plan, Then Hands-Off")
            case .milestoneSignOff: String(localized: "Also Pause at Each Milestone")
            case .askEverything: String(localized: "Ask for Every Permission")
            }
        }

        /// The header's short name for it.
        var shortTitle: String {
            switch self {
            case .startWithoutApproval: String(localized: "No Approval")
            case .handsOff: String(localized: "Hands-Off")
            case .milestoneSignOff: String(localized: "Milestone Sign-Off")
            case .askEverything: String(localized: "Ask Every Time")
            }
        }

        var symbolName: String {
            switch self {
            case .startWithoutApproval: "forward"
            case .handsOff: "hand.raised.slash"
            case .milestoneSignOff: "flag"
            case .askEverything: "hand.raised"
            }
        }

        var subtitle: String {
            switch self {
            case .startWithoutApproval: String(localized: "The plan runs as soon as the planner has one.")
            case .handsOff: String(localized: "You approve the plan; the run then works on its own.")
            case .milestoneSignOff: String(localized: "The run waits for you after each milestone's review.")
            case .askEverything: String(localized: "Every file change and command waits for your answer.")
            }
        }

        func apply(to settings: inout RunSettings) {
            switch self {
            case .startWithoutApproval:
                settings.requiresPlanApproval = false
                settings.autonomy = .handsOff
            case .handsOff:
                settings.requiresPlanApproval = true
                settings.autonomy = .handsOff
            case .milestoneSignOff:
                settings.requiresPlanApproval = true
                settings.autonomy = .milestoneSignOff
            case .askEverything:
                settings.requiresPlanApproval = true
                settings.autonomy = .askEverything
            }
        }

        init(_ settings: RunSettings) {
            switch settings.autonomy {
            case .handsOff: self = settings.requiresPlanApproval ? .handsOff : .startWithoutApproval
            case .milestoneSignOff: self = .milestoneSignOff
            case .askEverything: self = .askEverything
            }
        }
    }
}

extension RunEffort {
    var title: String {
        switch self {
        case .economy: String(localized: "Economy")
        case .balanced: String(localized: "Balanced")
        case .thorough: String(localized: "Thorough")
        }
    }
}

extension RunRole {
    var title: String {
        switch self {
        case .planner: String(localized: "Planner")
        case .worker: String(localized: "Worker")
        case .reviewer: String(localized: "Reviewer")
        }
    }
}
