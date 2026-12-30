import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// A task of a running plan: its conversation, its handoff, or the task as planned.
struct TaskDetail: View {
    @Environment(AppModel.self) private var model
    let run: OrchestratorRun
    let task: PlanTask
    let status: RunItemStatus?
    let runtime: ChatRunRuntime
    let viewState: OrchestratorViewState
    let worktreeID: Worktree.ID
    let worktreeRoot: URL
    /// Whether the run is in the focused pane.
    var isFocused = true

    var body: some View {
        let attempts = run.attempts(for: task.id)
        let handoff = run.latestHandoff(for: task.id)
        let hasChat = attempts.last.map { OrchestratorTab.hasConversation($0.sessionID, in: run, runtime: runtime) } ?? false
        let mode = OrchestratorTab.taskDetailMode(viewState, in: run, taskID: task.id, hasChat: hasChat)
        let item = RunItemID.task(task.id)
        VStack(spacing: 0) {
            RunDetailHeader(title: run.taskTitle(task.id), subtitle: statusLine(attempts: attempts)) {
                RunSegmentedSwitch(
                    segments: [
                        .init(title: String(localized: "Transcript"), value: .transcript, isEnabled: !attempts.isEmpty,
                              help: attempts.isEmpty ? String(localized: "The task hasn't started") : String(localized: "The worker's conversation")),
                        .init(title: String(localized: "Handoff"), value: .handoff, isEnabled: handoff != nil,
                              help: handoff == nil ? String(localized: "The worker hasn't handed off yet") : String(localized: "What the worker reported")),
                        .init(title: String(localized: "Task"), value: .task, help: String(localized: "The task as planned")),
                    ],
                    selection: Binding(get: { mode }, set: { detail in
                        viewState.detail = detail
                        viewState.detailChosenFor = item
                    }),
                    label: String(localized: "Show")
                )
                .accessibilityIdentifier("orchestrator.detailMode")
            }
            Divider()
            switch mode {
            case .transcript:
                let sessionID = attempts.last?.sessionID
                RunChatSlot(
                    item: .task(task.id),
                    runtime: runtime,
                    sessionID: sessionID,
                    session: sessionID.flatMap(run.agentSession),
                    worktreeID: worktreeID,
                    runID: run.id,
                    isRunActive: run.isActive,
                    startingMessage: String(localized: "Starting the task's agent"),
                    isFocused: isFocused
                )
            case .handoff:
                if let handoff {
                    HandoffView(handoff: handoff) { path in
                        RunWorkspaceActions.openTouchedFile(path, model: model, worktreeID: worktreeID, root: worktreeRoot)
                    }
                }
            case .task:
                TaskInfoView(run: run, task: task)
            }
        }
    }

    /// One line on where the task stands: its state, which try this is, and what it waits on or
    /// how it ended.
    private func statusLine(attempts: [TaskAttempt]) -> String {
        var parts: [String] = []
        if let status { parts.append(status.word.prefix(1).uppercased() + status.word.dropFirst()) }
        if case .fix(let round, _) = task.origin { parts.append(round > 0 ? String(localized: "Fix from review round \(round)") : String(localized: "Fix")) }
        if task.kind == .readOnly { parts.append(String(localized: "Read-only")) }
        if attempts.count > 1 { parts.append(String(localized: "Attempt \(attempts.count)")) }
        if let last = attempts.last {
            if let failure = last.failure, status != .done {
                parts.append(Self.describe(failure))
            } else if let ended = last.endedAt {
                parts.append(Duration.seconds(ended.timeIntervalSince(last.startedAt)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)))
            }
        } else if status == .queued, !task.dependsOn.isEmpty {
            parts.append(String(localized: "After \(task.dependsOn.map(run.taskTitle).formatted(.list(type: .and)))"))
        }
        return parts.joined(separator: " · ")
    }

    static func describe(_ failure: AttemptFailure) -> String {
        switch failure {
        case .processExited: String(localized: "The agent quit")
        case .turnFailed(let message): message.isEmpty ? String(localized: "The turn failed") : message
        case .malformedOutput: String(localized: "The handoff couldn't be read")
        case .maxTokens: String(localized: "The agent ran out of output")
        case .refusal: String(localized: "The agent declined")
        case .cancelled: String(localized: "Stopped")
        case .timedOut: String(localized: "Ran past its time limit")
        case .signInRequired: String(localized: "The agent needs you to sign in")
        case .checkpointRejected: String(localized: "Git refused the commit")
        }
    }
}

/// The task as the plan has it, read-only once the run is under way.
struct TaskInfoView: View {
    let run: OrchestratorRun
    let task: PlanTask

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    RunSectionTitle(String(localized: "Instructions"))
                    Text(task.instructions.isEmpty ? AttributedString(localized: "No instructions.") : AttributedString(inlineCode: task.instructions))
                        .foregroundStyle(task.instructions.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !task.acceptanceChecks.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        RunSectionTitle(String(localized: "Acceptance Checks"))
                        ForEach(Array(task.acceptanceChecks.enumerated()), id: \.offset) { _, check in
                            Label {
                                Text(AttributedString(inlineCode: check))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            } icon: {
                                Image(systemName: "checkmark.circle")
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
                if !task.dependsOn.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        RunSectionTitle(String(localized: "Starts After"))
                        Text(task.dependsOn.map(run.taskTitle).formatted(.list(type: .and)))
                    }
                }
                RunNotesList(title: String(localized: "What Happened"), notes: run.notes.filter { $0.taskID == task.id })
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// What the run noted along the way: retries, a model that wasn't available, what the user decided.
struct RunNotesList: View {
    let title: String
    let notes: [RunNote]

    var body: some View {
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                RunSectionTitle(title)
                ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(AttributedString(inlineCode: note.message))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Text(note.date.formatted(date: .omitted, time: .shortened))
                            .font(.callout)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The line over a detail: what it is, where it stands, and the control that picks what to show.
struct RunDetailHeader<Trailing: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

#if DEBUG
#Preview("Task, Notes") {
    let run = OrchestratorRun.preview(.finished)
    TaskInfoView(run: run, task: run.plan.task(id: "T2")!)
        .frame(width: 680, height: 420)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Task, Handoff") {
    let run = OrchestratorRun.preview(.checkFailed)
    let entry = OrchestratorStore.Entry.preview(run)
    entry.viewState.detail = .handoff
    return TaskDetail(
        run: run, task: run.plan.task(id: "T2")!, status: .needsUser(.question), runtime: entry.runtime, viewState: entry.viewState,
        worktreeID: PreviewFixtures.mainWorktreeID, worktreeRoot: PreviewFixtures.mainWorktree.path
    )
    .environment(AppModel.preview())
    .frame(width: 680, height: 520)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Task, Relaunched") {
    let run = OrchestratorRun.preview(.running)
    let entry = OrchestratorStore.Entry.preview(run)
    return TaskDetail(
        run: run, task: run.plan.task(id: "T1")!, status: .done, runtime: entry.runtime, viewState: entry.viewState,
        worktreeID: PreviewFixtures.mainWorktreeID, worktreeRoot: PreviewFixtures.mainWorktree.path
    )
    .environment(AppModel.preview())
    .frame(width: 680, height: 420)
    .background(Color(nsColor: .textBackgroundColor))
    .preferredColorScheme(.dark)
}
#endif
