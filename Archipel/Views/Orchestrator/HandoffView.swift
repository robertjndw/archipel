import ArchipelCore
import SwiftUI
import UISupport

/// What a worker reported when it finished its task: one column read top to bottom, the way a
/// commit message is, with no boxes around its parts.
struct HandoffView: View {
    let handoff: Handoff
    /// Opens a file the worker touched.
    let openFile: (String) -> Void

    /// Kept here rather than in each row: the animation has to cover the rows below an opening
    /// check as well, or they jump while it reveals.
    @State private var expandedChecks: Set<Int> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if !handoff.summary.isEmpty {
                    Text(AttributedString(inlineCode: handoff.summary))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let blocker = handoff.blocker, !blocker.isEmpty {
                    part(String(localized: "Question")) {
                        Label { Text(AttributedString(inlineCode: blocker)) } icon: { Image(systemName: "questionmark.bubble") }
                            .symbolRenderingMode(.hierarchical)
                            .textSelection(.enabled)
                    }
                }
                if !handoff.deviations.isEmpty {
                    part(String(localized: "Deviations from the Plan")) {
                        ForEach(Array(handoff.deviations.enumerated()), id: \.offset) { _, text in
                            bullet(text, systemImage: "arrow.turn.down.right", style: .secondary)
                        }
                    }
                }
                if !handoff.concerns.isEmpty {
                    part(String(localized: "Concerns")) {
                        ForEach(Array(handoff.concerns.enumerated()), id: \.offset) { _, text in
                            bullet(text, systemImage: "exclamationmark.triangle.fill", style: .orange)
                        }
                    }
                }
                if !handoff.filesTouched.isEmpty {
                    part(String(localized: "Files Changed")) {
                        ForEach(handoff.filesTouched, id: \.self) { path in
                            FileLink(path: path) { openFile(path) }
                        }
                    }
                }
                if !handoff.checks.isEmpty {
                    part(String(localized: "Checks")) {
                        ForEach(Array(handoff.checks.enumerated()), id: \.offset) { index, check in
                            CheckResultRow(check: check, isExpanded: expansion(of: index))
                        }
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : Motion.disclosure, value: expandedChecks)
        }
        .accessibilityIdentifier("orchestrator.handoff")
    }

    private func expansion(of index: Int) -> Binding<Bool> {
        Binding {
            expandedChecks.contains(index)
        } set: { isExpanded in
            if isExpanded { expandedChecks.insert(index) } else { expandedChecks.remove(index) }
        }
    }

    private func part(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            RunSectionTitle(title)
            content()
        }
    }

    private func bullet(_ text: String, systemImage: String, style: some ShapeStyle) -> some View {
        Label {
            Text(AttributedString(inlineCode: text))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(style)
        }
    }
}

/// A changed file's path as a quiet link: primary text, underlined and with the link pointer only
/// while hovered, so the screen keeps a single accent color.
private struct FileLink: View {
    let path: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Label {
                Text(path)
                    .underline(isHovering)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerStyle(.link)
        .help("Show the changes in \(path)")
        .accessibilityIdentifier("orchestrator.handoff.file")
    }
}

/// A check with what the worker saw: pass, fail or not run, and how it was checked tucked away
/// until asked for.
struct CheckResultRow: View {
    let check: CheckResult
    @Binding var isExpanded: Bool

    var body: some View {
        if hasDetail {
            // Not a DisclosureGroup: its content only fades, so the checks below slide across the
            // command while it opens and closes.
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        labelContent
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(check.check)
                .accessibilityValue(isExpanded ? String(localized: "\(outcome), expanded") : String(localized: "\(outcome), collapsed"))
                if isExpanded {
                    VStack(alignment: .leading, spacing: 6) {
                        if let command = check.command, !command.isEmpty {
                            Text(command)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                        }
                        if let detail = check.detail, !detail.isEmpty {
                            Text(AttributedString(inlineCode: detail))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.leading, 24)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .motionTransition(.disclosure, reduced: .fadeIn)
                }
            }
        } else {
            labelContent
                .accessibilityElement(children: .combine)
                .accessibilityValue(outcome)
        }
    }

    private var hasDetail: Bool {
        !(check.command ?? "").isEmpty || !(check.detail ?? "").isEmpty
    }

    private var labelContent: some View {
        Label {
            Text(AttributedString(inlineCode: check.check))
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: symbol)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(style)
        }
    }

    private var symbol: String {
        switch check.outcome {
        case .pass: "checkmark.circle.fill"
        case .fail: "xmark.circle.fill"
        case .notRun: "minus.circle"
        }
    }

    private var style: AnyShapeStyle {
        switch check.outcome {
        case .pass: AnyShapeStyle(.green)
        case .fail: AnyShapeStyle(.red)
        case .notRun: AnyShapeStyle(.secondary)
        }
    }

    private var outcome: String {
        switch check.outcome {
        case .pass: String(localized: "Passed")
        case .fail: String(localized: "Failed")
        case .notRun: String(localized: "Not run")
        }
    }
}

#if DEBUG
#Preview("Handoff") {
    HandoffView(handoff: OrchestratorPreviews.sampleHandoff, openFile: { _ in })
        .frame(width: 600, height: 560)
        .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Handoff, Dark") {
    HandoffView(handoff: OrchestratorPreviews.sampleHandoff, openFile: { _ in })
        .frame(width: 600, height: 560)
        .background(Color(nsColor: .textBackgroundColor))
        .preferredColorScheme(.dark)
}
#endif
