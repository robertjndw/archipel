import ArchipelCore
import SwiftUI
import UISupport

/// Where a finished or stopped run ends up: what it did, what its workers worried about, and the
/// way to the changes. It arrives once, calmly, and then stays put.
struct RunSummaryView: View {
    let run: OrchestratorRun

    /// Optional, so the previews can go without one.
    @Environment(WindowModel.self) private var window: WindowModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShown: Bool

    /// Runs whose summary has made its entrance. The view is made anew each time the row is
    /// selected, so its own state would replay the entrance every time.
    @MainActor private static var arrived: Set<UUID> = []

    init(run: OrchestratorRun) {
        self.run = run
        _isShown = State(initialValue: Self.arrived.contains(run.id))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 12) {
                    Image(systemName: isFinished ? "checkmark.seal" : "stop.circle")
                        .font(.largeTitle)
                        .imageScale(.large)
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(isFinished ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)
                    Text(heading)
                        .font(.title2.weight(.semibold))
                    if !run.goal.isEmpty {
                        Text(run.goal)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(6)
                            .textSelection(.enabled)
                    }
                }

                counts

                if !concerns.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        RunSectionTitle(String(localized: "Concerns"))
                        ForEach(concerns, id: \.text) { concern in
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(AttributedString(inlineCode: concern.text))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(concern.tasks.formatted(.list(type: .and)))
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                let dropped = run.droppedTasksThatRan
                if !dropped.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        RunSectionTitle(String(localized: "Dropped After They Started"))
                        ForEach(dropped) { task in
                            Label(run.taskTitle(task.id), systemImage: "minus.circle")
                        }
                        Text("Some of their changes may still be in the worktree.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                RunNotesList(title: String(localized: "What Happened"), notes: run.notes)

                VStack(spacing: 10) {
                    Button("Show Changes", systemImage: "plus.forwardslash.minus") { RunWorkspaceActions.showChanges(in: window) }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("orchestrator.action.changes")
                    Text(footnote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(32)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
            .opacity(isShown ? 1 : 0)
            .offset(y: isShown || reduceMotion ? 0 : 12)
        }
        .defaultScrollAnchor(.center)
        .accessibilityIdentifier("orchestrator.summary")
        .onAppear {
            guard !isShown else { return }
            Self.arrived.insert(run.id)
            if reduceMotion {
                isShown = true
            } else {
                withAnimation(Motion.page.delay(0.05)) { isShown = true }
            }
        }
    }

    private var isFinished: Bool { run.phase == .completed }

    private var heading: String {
        guard isFinished else { return String(localized: "Run Stopped") }
        let failed = run.plan.allTasks.contains { $0.status == .failed }
        return failed ? String(localized: "Run Finished with Failures") : String(localized: "Run Finished")
    }

    private var counts: some View {
        let tasks = run.plan.allTasks.filter { $0.status != .dropped }
        let fixes = tasks.filter { if case .fix = $0.origin { true } else { false } }.count
        let done = tasks.filter { $0.status == .done }.count
        let duration = run.finishedAt.map { Duration.seconds($0.timeIntervalSince(run.startedAt)) }
        return HStack(spacing: 28) {
            stat(String(localized: "\(done) of \(tasks.count)"), String(localized: "Tasks Done"))
            stat("\(fixes)", fixes == 1 ? String(localized: "Fix Task") : String(localized: "Fix Tasks"))
            stat("\(run.reviews.count)", run.reviews.count == 1 ? String(localized: "Review Round") : String(localized: "Review Rounds"))
            if let duration {
                stat(duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated, maximumUnitCount: 2)), String(localized: "Duration"))
            }
            if let cost = run.counters.reportedCost, cost > 0 {
                stat(cost.formatted(.currency(code: run.counters.costCurrency ?? "USD")), String(localized: "Cost"))
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
            Text(label)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// Every worker's concerns, latest handoff per task, in plan order.
    private var concerns: [Concern] {
        Self.grouped(run.plan.allTasks.flatMap { task in
            (run.latestHandoff(for: task.id)?.concerns ?? []).map { (task: run.taskTitle(task.id), text: $0) }
        })
    }

    struct Concern: Equatable {
        let text: String
        var tasks: [String]
    }

    /// One entry per distinct concern text, in first-seen order, with every task that raised it.
    static func grouped(_ raised: [(task: String, text: String)]) -> [Concern] {
        var result: [Concern] = []
        var indexByText: [String: Int] = [:]
        for (task, text) in raised {
            if let index = indexByText[text] {
                if !result[index].tasks.contains(task) { result[index].tasks.append(task) }
            } else {
                indexByText[text] = result.count
                result.append(Concern(text: text, tasks: [task]))
            }
        }
        return result
    }

    private var footnote: String {
        switch run.settings.checkpointMode {
        case .snapshots where run.counters.commits != nil:
            String(localized: "The first tasks were committed on this branch, and the rest is uncommitted. Nothing was pushed.")
        case .snapshots: String(localized: "Nothing was committed or pushed. Review the changes and commit when you're ready.")
        case .commits: String(localized: "Each finished task was committed on this branch. Nothing was pushed.")
        }
    }
}

#if DEBUG
#Preview("Finished") {
    RunSummaryView(run: .preview(.finished))
        .frame(width: 640, height: 600)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Finished, Dark") {
    RunSummaryView(run: .preview(.finished))
        .frame(width: 640, height: 600)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}

#Preview("Stopped") {
    RunSummaryView(run: .preview(.stopped))
        .frame(width: 640, height: 600)
        .background(Color(nsColor: .textBackgroundColor))
}
#endif
