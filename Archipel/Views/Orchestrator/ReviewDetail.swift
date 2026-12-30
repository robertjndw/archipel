import ArchipelCore
import ChatUI
import EditorUI
import SwiftUI
import UISupport

/// A review round: what the reviewer found, each finding pointing at the fix task it became, with
/// the reviewer's own conversation one switch away.
struct ReviewDetail: View {
    @Environment(AppModel.self) private var model
    let run: OrchestratorRun
    let review: ReviewRound
    let status: RunItemStatus?
    let runtime: ChatRunRuntime
    let viewState: OrchestratorViewState
    let worktreeID: Worktree.ID
    let worktreeRoot: URL
    /// Whether the run is in the focused pane.
    var isFocused = true
    /// Selects a row of the outline, for a finding's fix task.
    let select: (RunItemID) -> Void

    private enum Mode: Hashable { case findings, transcript }

    var body: some View {
        VStack(spacing: 0) {
            RunDetailHeader(title: title, subtitle: subtitle) {
                RunSegmentedSwitch(
                    segments: [.init(title: String(localized: "Findings"), value: Mode.findings), .init(title: String(localized: "Transcript"), value: Mode.transcript)],
                    selection: Binding(
                        get: { viewState.reviewShowsTranscript ? Mode.transcript : .findings },
                        set: { viewState.reviewShowsTranscript = $0 == .transcript }
                    ),
                    label: String(localized: "Show")
                )
                .accessibilityIdentifier("orchestrator.detailMode")
            }
            Divider()
            if viewState.reviewShowsTranscript {
                RunChatSlot(
                    item: .review(milestoneID: review.milestoneID, round: review.round),
                    runtime: runtime,
                    sessionID: review.sessionID,
                    session: run.agentSession(review.sessionID),
                    worktreeID: worktreeID,
                    runID: run.id,
                    isRunActive: run.isActive,
                    startingMessage: String(localized: "Starting the reviewer"),
                    isFocused: isFocused
                )
            } else {
                findings
            }
        }
    }

    private var title: String {
        let scope = review.milestoneID == nil ? String(localized: "Final Review") : String(localized: "Review of \(run.milestoneTitle(review.milestoneID))")
        return review.round > 1 ? String(localized: "\(scope), Round \(review.round)") : scope
    }

    private var subtitle: String {
        switch review.verdict {
        case nil: status == .interrupted ? String(localized: "Interrupted") : String(localized: "Reviewing the changes")
        case .pass: review.findings.isEmpty ? String(localized: "Passed") : String(localized: "Passed with notes")
        case .changesRequested:
            review.findings.count == 1
                ? String(localized: "Changes requested · 1 finding")
                : String(localized: "Changes requested · \(review.findings.count) findings")
        }
    }

    @ViewBuilder
    private var findings: some View {
        if review.verdict == nil {
            if status == .interrupted {
                RunQuietMessage(String(localized: "The review stopped before the reviewer gave a verdict."), systemImage: "checkmark.seal")
            } else {
                RunQuietMessage(String(localized: "The reviewer is still looking over the changes."), systemImage: "checkmark.seal")
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !review.summary.isEmpty {
                        Text(AttributedString(inlineCode: review.summary))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if review.findings.isEmpty {
                        Label("Nothing to fix.", systemImage: "checkmark.seal.fill")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sortedFindings) { finding in
                        FindingRow(
                            finding: finding,
                            fixTitle: finding.fixTaskID.map(run.taskTitle),
                            openFile: open,
                            showFix: { select(.task($0)) }
                        )
                        if finding.id != sortedFindings.last?.id { Divider() }
                    }
                }
                .padding(24)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Worst first, as the reviewer's own order may not be.
    private var sortedFindings: [ReviewFinding] {
        review.findings.enumerated()
            .sorted { $0.element.severity != $1.element.severity ? $0.element.severity > $1.element.severity : $0.offset < $1.offset }
            .map(\.element)
    }

    private func open(_ path: String, line: Int?) {
        guard let url = RunWorkspaceActions.file(path, in: worktreeRoot) else { return }
        if let line { EditorReveal.request(url, line: line, column: nil) }
        model.openFile(url, in: worktreeID, preview: true)
    }
}

private struct FindingRow: View {
    let finding: ReviewFinding
    let fixTitle: String?
    let openFile: (String, Int?) -> Void
    let showFix: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(severity)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(severityStyle)
                    .accessibilityLabel("Severity: \(severity)")
                Text(finding.title.isEmpty ? AttributedString(finding.id) : AttributedString(inlineCode: finding.title))
                    .font(.body.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let file = finding.file, !file.isEmpty {
                Button {
                    openFile(file, finding.line)
                } label: {
                    Text(finding.line.map { "\(file):\($0)" } ?? file)
                        .font(.callout.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.link)
                .help("Open \(file)")
            }
            if !finding.detail.isEmpty {
                Text(AttributedString(inlineCode: finding.detail))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let verify = finding.verify, !verify.isEmpty {
                Label { Text(AttributedString(inlineCode: verify)) } icon: { Image(systemName: "checkmark.circle") }
                    .symbolRenderingMode(.hierarchical)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let fixID = finding.fixTaskID, let fixTitle {
                Button {
                    showFix(fixID)
                } label: {
                    Label("Became \(fixTitle)", systemImage: "arrow.turn.down.right")
                }
                .buttonStyle(.link)
                .help("Show the fix task")
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var severity: String {
        switch finding.severity {
        case .blocker: String(localized: "Blocker")
        case .major: String(localized: "Major")
        case .minor: String(localized: "Minor")
        case .nit: String(localized: "Nit")
        }
    }

    private var severityStyle: AnyShapeStyle {
        switch finding.severity {
        case .blocker: AnyShapeStyle(.red)
        case .major: AnyShapeStyle(.orange)
        case .minor, .nit: AnyShapeStyle(.secondary)
        }
    }
}

#if DEBUG
#Preview("Review") {
    let run = OrchestratorRun.preview(.signOff)
    let entry = OrchestratorStore.Entry.preview(run)
    ReviewDetail(
        run: run, review: run.reviews[0], status: .done, runtime: entry.runtime, viewState: entry.viewState,
        worktreeID: PreviewFixtures.mainWorktreeID, worktreeRoot: PreviewFixtures.mainWorktree.path, select: { _ in }
    )
    .environment(AppModel.preview())
    .frame(width: 680, height: 520)
    .background(Color(nsColor: .textBackgroundColor))
}
#endif
