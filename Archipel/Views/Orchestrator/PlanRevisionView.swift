import ArchipelCore
import SwiftUI
import UISupport

/// A change the planner made to the plan mid-run: why, and which tasks came, went and changed.
struct PlanRevisionView: View {
    let run: OrchestratorRun
    let note: PlanRevisionNote
    let select: (RunItemID) -> Void

    var body: some View {
        VStack(spacing: 0) {
            RunDetailHeader(title: String(localized: "Plan Revised"), subtitle: subtitle) { EmptyView() }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if case .changesRequested(let message) = note.trigger {
                        VStack(alignment: .leading, spacing: 8) {
                            RunSectionTitle(String(localized: "Your Request"))
                            Text(message)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !note.rationale.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            RunSectionTitle(String(localized: "Why"))
                            Text(AttributedString(inlineCode: note.rationale))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    tasks(String(localized: "Added"), note.addedTaskIDs, systemImage: "plus.circle", links: true)
                    tasks(String(localized: "Changed"), note.changedTaskIDs, systemImage: "pencil.circle", links: true)
                    tasks(String(localized: "Dropped"), note.droppedTaskIDs, systemImage: "minus.circle", links: false)
                    if note.addedTaskIDs.isEmpty, note.changedTaskIDs.isEmpty, note.droppedTaskIDs.isEmpty {
                        Text("The planner kept the remaining tasks as they were.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var subtitle: String {
        let trigger = switch note.trigger {
        case .milestoneFinished(let id): String(localized: "After \(run.milestoneTitle(id))")
        case .taskFailed(let id): String(localized: "After \(run.taskTitle(id)) failed")
        case .taskBlocked(let id): String(localized: "After \(run.taskTitle(id)) couldn't go on")
        case .userRequested, .changesRequested: String(localized: "You asked for it")
        }
        return trigger + " · " + note.date.formatted(date: .omitted, time: .shortened)
    }

    @ViewBuilder
    private func tasks(_ title: String, _ ids: [String], systemImage: String, links: Bool) -> some View {
        if !ids.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                RunSectionTitle(title)
                ForEach(ids, id: \.self) { id in
                    if links, run.contains(.task(id)) {
                        Button {
                            select(.task(id))
                        } label: {
                            Label(run.taskTitle(id), systemImage: systemImage)
                        }
                        .buttonStyle(.link)
                    } else {
                        Label(run.taskTitle(id), systemImage: systemImage)
                            .foregroundStyle(.secondary)
                            .strikethrough(!links)
                    }
                }
            }
        }
    }
}

#if DEBUG
#Preview("Plan Revised") {
    let run = OrchestratorRun.preview(.revised)
    PlanRevisionView(run: run, note: run.revisions[0], select: { _ in })
        .frame(width: 640, height: 480)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Plan Revised, Dark") {
    let run = OrchestratorRun.preview(.revised)
    PlanRevisionView(run: run, note: run.revisions[0], select: { _ in })
        .frame(width: 640, height: 480)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
