import ACPKit
import SwiftUI
import UISupport

/// Where the agent asked the user something, and how it went: one quiet line among the tool calls.
/// The card in the dock is where the question is answered; this only keeps the record. With
/// several answers it opens onto them one by one.
struct QuestionRecordRow: View {
    let record: ChatQuestionRecord
    let isExpanded: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var canExpand: Bool { QuestionWording.showsAnswers(of: record) }
    private var outcome: String? { QuestionWording.outcome(of: record) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                line
            }
            .buttonStyle(.plain)
            // Not `disabled`, which would dim the line: it is part of the record either way.
            .allowsHitTesting(canExpand)
            .help(record.message)
            .accessibilityLabel(outcome.map { String(localized: "Question: \(record.message), \($0)") } ?? String(localized: "Question: \(record.message)"))
            .accessibilityValue(canExpand ? (isExpanded ? "Expanded" : "Collapsed") : "")
            .accessibilityIdentifier("chat.questionRecord")

            if isExpanded, canExpand, case let .answered(answers) = record.outcome {
                answerList(answers)
            }
        }
    }

    private var line: some View {
        HStack(spacing: ChatMetrics.symbolSpacing) {
            Image(systemName: "questionmark.bubble")
                .zoomedFont(size: 12)
                .zoomedFrame(width: ChatMetrics.symbolColumn)
            SearchableText(text: Self.firstLine(of: record.message))
                .lineLimit(1)
                .truncationMode(.tail)
            if let outcome {
                SearchableText(text: outcome)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.tertiary)
                    .contentTransition(reduceMotion ? .identity : .interpolate)
            }
            if canExpand {
                DisclosureChevron(isExpanded: isExpanded)
                    .opacity(isHovered || isExpanded ? 1 : 0)
            }
            Spacer(minLength: 0)
        }
        .zoomedFont(.callout)
        .foregroundStyle(.secondary)
        .zoomedFrame(height: ChatMetrics.activityRowHeight)
        .contentShape(.rect)
        .background {
            RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                .fill(.quinary)
                .padding(.horizontal, -6)
                .opacity(isHovered && canExpand ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        .animation(reduceMotion ? nil : Motion.hover, value: outcome)
    }

    private func answerList(_ answers: [ChatQuestionAnswer]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
            ForEach(Array(answers.enumerated()), id: \.offset) { _, answer in
                GridRow {
                    Text(verbatim: answer.label)
                        .foregroundStyle(.tertiary)
                    SearchableText(text: answer.value)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .zoomedFont(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chatDetailIndent()
        .padding(.top, 2)
        .padding(.bottom, 10)
        .motionTransition(.disclosure, reduced: .fadeIn)
    }

    /// A question of several lines is named by its first; the rest is in the help.
    nonisolated static func firstLine(of text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmed
    }
}

#if DEBUG
@MainActor
private func questionRecordPreviews() -> some View {
    let message = "Should empty passwords show an error right away, or only when the form is sent?"
    return VStack(alignment: .leading, spacing: 0) {
        QuestionRecordRow(record: ChatQuestionRecord(id: "a", message: message), isExpanded: false, toggle: {})
        QuestionRecordRow(
            record: ChatQuestionRecord(id: "b", message: message, outcome: .answered([ChatQuestionAnswer(label: "Validation", value: "On submit")])),
            isExpanded: false, toggle: {}
        )
        QuestionRecordRow(
            record: ChatQuestionRecord(id: "c", message: "Claude has a few questions about the database", outcome: .answered([
                ChatQuestionAnswer(label: "Database", value: "PostgreSQL"),
                ChatQuestionAnswer(label: "Migrations", value: "Versioned, Seed data"),
                ChatQuestionAnswer(label: "Other", value: "Keep the old SQLite file around for a release"),
            ])),
            isExpanded: true, toggle: {}
        )
        QuestionRecordRow(record: ChatQuestionRecord(id: "d", message: message, outcome: .declined), isExpanded: false, toggle: {})
        QuestionRecordRow(record: ChatQuestionRecord(id: "e", message: message, outcome: .cancelled), isExpanded: false, toggle: {})
        QuestionRecordRow(
            record: ChatQuestionRecord(id: "f", message: "Authenticate with MCP server linear", outcome: .openedLink),
            isExpanded: false, toggle: {}
        )
    }
    .padding(24)
    .frame(width: 560, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Question Records") {
    questionRecordPreviews()
}

#Preview("Question Records, Dark") {
    questionRecordPreviews()
        .preferredColorScheme(.dark)
}
#endif
