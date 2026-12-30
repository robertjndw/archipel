import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// Where the agent shrank the conversation to free up context: a line across the column with a
/// word in the middle, since everything above it now reaches the agent only as a summary.
///
/// One row from start to end. The words change in place and shimmer while the agent is at it;
/// the row never grows or moves, because rows of the lazy transcript that change height do so in
/// steps. Once done, the summary the agent kept opens under the line.
struct CompactionDivider: View {
    let compaction: ChatCompaction
    let isExpanded: Bool
    let toggle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    /// Only a finished compaction has a summary worth reading.
    private var canExpand: Bool {
        compaction.status == .completed && !compaction.summary.text.isEmpty
    }

    private var label: String {
        switch compaction.status {
        case .inProgress: String(localized: "Compacting conversation")
        case .completed: String(localized: "Conversation compacted")
        case .failed: String(localized: "Couldn't compact the conversation")
        case .cancelled: String(localized: "Compaction canceled")
        case .unknown: String(localized: "Conversation compaction")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if isExpanded, canExpand {
                summary
            }
        }
    }

    private var header: some View {
        let help: String = compaction.status == .failed ? compaction.error ?? "" : ""
        let value: String = canExpand ? (isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")) : ""
        let hint: String = canExpand ? String(localized: "Shows what the agent kept") : ""
        return Button(action: toggle) {
            line
        }
        .buttonStyle(.plain)
        // Not `disabled`, which would dim the words: the line is part of the record either way.
        .allowsHitTesting(canExpand)
        .help(help)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityHint(hint)
        .accessibilityIdentifier("chat.compaction")
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
    }

    private var summary: some View {
        MarkdownText(compaction.summary.text)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.bottom, 10)
            .motionTransition(.disclosure, reduced: .fadeIn)
    }

    private var line: some View {
        HStack(spacing: 10) {
            Hairline()
            words
            Hairline()
        }
        .zoomedFont(.callout)
        .zoomedFrame(height: ChatMetrics.activityRowHeight)
        .contentShape(.rect)
        // On the whole line: words of another width move the hairlines on both sides, which
        // would otherwise jump while the words change.
        .animation(reduceMotion ? nil : Motion.change, value: compaction.status)
    }

    private var words: some View {
        let base: Color = compaction.status == .cancelled ? Color(nsColor: .tertiaryLabelColor) : .secondary
        let isWorking = compaction.status == .inProgress
        let showsChevron = isHovered || isExpanded
        return HStack(spacing: ChatMetrics.symbolSpacing) {
            Text(verbatim: label)
                .lineLimit(1)
                .contentTransition(reduceMotion ? .identity : .interpolate)
                // Every status keeps the modifier, so the shimmer stopping never rebuilds the
                // text in the middle of its change of words.
                .shimmer(isActive: isWorking, base: base)
            if canExpand {
                DisclosureChevron(isExpanded: isExpanded)
                    .opacity(showsChevron ? 1 : 0)
            }
        }
        .fixedSize()
    }
}

/// A line one pixel thick that takes the width it is given.
private struct Hairline: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .frame(height: 1 / max(displayScale, 1))
            .frame(maxWidth: .infinity)
            .accessibilityHidden(true)
    }
}

#if DEBUG
private let previewSummary = """
The user asked to reject empty passwords at login. `isFormValid` in **LoginViewModel** now \
also requires a password that is not just spaces, and `testEmptyPasswordIsInvalid` covers it. \
Both login tests pass.
"""

@MainActor
private func compactionPreviews() -> some View {
    VStack(alignment: .leading, spacing: 8) {
        CompactionDivider(compaction: ChatCompaction(compactionId: "a", status: .inProgress), isExpanded: false, toggle: {})
        CompactionDivider(
            compaction: ChatCompaction(compactionId: "b", status: .completed, summary: ChatMessage(id: "b", text: previewSummary)),
            isExpanded: false, toggle: {}
        )
        CompactionDivider(
            compaction: ChatCompaction(compactionId: "c", status: .completed, summary: ChatMessage(id: "c", text: previewSummary)),
            isExpanded: true, toggle: {}
        )
        CompactionDivider(compaction: ChatCompaction(compactionId: "d", status: .failed, error: "Context window too small"), isExpanded: false, toggle: {})
        CompactionDivider(compaction: ChatCompaction(compactionId: "e", status: .cancelled), isExpanded: false, toggle: {})
    }
    .padding(24)
    .frame(width: 560, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Compaction Divider") {
    compactionPreviews()
}

#Preview("Compaction Divider, Dark") {
    compactionPreviews()
        .preferredColorScheme(.dark)
}
#endif
