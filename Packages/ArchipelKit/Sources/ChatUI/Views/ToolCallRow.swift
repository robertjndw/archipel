import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// A run of tool calls, one line each, with nothing between them.
struct ToolCallGroup: View {
    let calls: [ToolCall]
    /// What the subagents among the calls did, by call.
    var steps: [String: [ToolCall]] = [:]
    /// How the subagents among the calls stand, and the ones they refer to.
    var subagents = SubagentLookup()
    let expanded: Set<String>
    /// What Find marks in this run while a search is on.
    var mark: RowFindMark?
    let toggle: (String) -> Void
    let openFile: (URL, Int?) -> Void
    var cancelSubagent: (String) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(calls) { call in
                let id = ChatItem.toolCall(call).id
                ToolCallRow(
                    call: call, steps: steps[call.toolCallId] ?? [],
                    subagent: subagents.statuses[call.toolCallId], references: subagents.references(of: call),
                    isExpanded: expanded.contains(id), toggle: { toggle(id) }, openFile: openFile, cancelSubagent: cancelSubagent
                )
                .equatable()
                    .environment(\.textHighlight, mark?.highlight(forCall: id))
                    .background(alignment: .top) {
                        if id == mark?.currentCall {
                            FindCallMark()
                                .transition(.opacity)
                        }
                    }
                    // A call that joins a run changes neither the rows of the transcript nor their
                    // ids, so nothing around it animates. Only a fade: a row of the lazy stack that
                    // grew with an animation would do so in steps.
                    .transition(.fadeIn)
            }
        }
        .animation(reduceMotion ? nil : Motion.hover, value: mark?.currentCall)
    }
}

/// Marks the whole line of the tool call Find is on. The word is marked too, but a title cut
/// short in the middle may not show it, so the line always says which call it is. It reaches
/// past the line on both sides like the hover fill does, so the text keeps the column's edge.
private struct FindCallMark: View {
    var body: some View {
        RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
            .fill(TextHighlight.currentColor.opacity(0.22))
            .zoomedFrame(height: ChatMetrics.activityRowHeight)
            .padding(.horizontal, -6)
            .accessibilityHidden(true)
    }
}

/// One tool call: what it is, what it is about and how it went. Opens to show the details. A
/// call that starts a subagent is a `SubagentRow` instead.
///
/// Equatable on what it shows, so a sibling that streams an update leaves it alone. Hovering is
/// the header's own state, so it never re-evaluates the details below.
struct ToolCallRow: View, Equatable {
    let call: ToolCall
    /// What the subagent this call started has done so far. Empty for any other call.
    var steps: [ToolCall] = []
    /// How the subagent this call started stands. Nil for any other call.
    var subagent: SubagentStatus?
    /// The subagents the call's content refers to, by session id.
    var references: [String: SubagentReference] = [:]
    let isExpanded: Bool
    let toggle: () -> Void
    let openFile: (URL, Int?) -> Void
    var cancelSubagent: (String) -> Void = { _ in }

    @Environment(\.chatWorkingDirectory) private var workingDirectory

    nonisolated static func == (lhs: ToolCallRow, rhs: ToolCallRow) -> Bool {
        lhs.call == rhs.call && lhs.steps == rhs.steps && lhs.isExpanded == rhs.isExpanded
            && lhs.subagent == rhs.subagent && lhs.references == rhs.references
    }

    /// A call with steps under it started a subagent, whatever it is called.
    private var subagentStatus: SubagentStatus? {
        subagent ?? (call.startsSubagent || !steps.isEmpty ? SubagentStatus(call: call) : nil)
    }

    var body: some View {
        if let status = subagentStatus {
            SubagentRow(call: call, status: status, steps: steps, isExpanded: isExpanded, toggle: toggle, cancel: cancelSubagent)
        } else {
            plainRow
        }
    }

    private var plainRow: some View {
        let hasDetails = call.hasDetails
        return VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                ToolCallHeader(call: call, hasDetails: hasDetails, isExpanded: isExpanded)
            }
            .buttonStyle(.plain)
            // Not `disabled`, which would dim the row: a call with nothing to show is as much a
            // part of the record as one with output.
            .allowsHitTesting(hasDetails)
            // The tool's name as the agent knows it, for anyone who wants to know which one ran.
            .help(call.toolName ?? "")
            .accessibilityLabel(call.accessibilityLabel(relativeTo: workingDirectory))
            .accessibilityValue(hasDetails ? (isExpanded ? "Expanded" : "Collapsed") : "")
            .accessibilityIdentifier("chat.toolCall")

            if isExpanded {
                ToolCallDetail(call: call, references: references, openFile: openFile)
                    .chatDetailIndent()
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .motionTransition(.disclosure, reduced: .fadeIn)
            }
        }
    }
}

private struct ToolCallHeader: View {
    let call: ToolCall
    let hasDetails: Bool
    let isExpanded: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatWorkingDirectory) private var workingDirectory
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: ChatMetrics.symbolSpacing) {
            Image(systemName: call.symbolName)
                .zoomedFont(size: 12)
                .zoomedFrame(width: ChatMetrics.symbolColumn)
            SearchableText(text: call.displayTitle(relativeTo: workingDirectory))
                .lineLimit(1)
                .truncationMode(.middle)
                .shimmer(isActive: call.isStillWorking)
            if let name = call.diffFileNameMissingFromTitle {
                SearchableText(text: name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.tertiary)
            }
            if !call.diffs.isEmpty {
                DiffStatsBadge(diffs: call.diffs)
                    .equatable()
                    .layoutPriority(1)
            }
            if hasDetails {
                DisclosureChevron(isExpanded: isExpanded)
                    .opacity(isHovered || isExpanded ? 1 : 0)
            }
            Spacer(minLength: 8)
            ToolCallStatusGlyph(status: call.status, runsInBackground: call.isRunningInBackground)
        }
        .zoomedFont(.callout)
        .foregroundStyle(.secondary)
        .zoomedFrame(height: ChatMetrics.activityRowHeight)
        .contentShape(.rect)
        .background {
            // Reaches past the text on both sides, so the highlight has room around the row
            // while the row's content stays on the column's edges.
            RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                .fill(.quinary)
                .padding(.horizontal, -6)
                .opacity(isHovered && hasDetails ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
    }
}

/// The small chevron of rows that open in place.
struct DisclosureChevron: View {
    let isExpanded: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .zoomedFont(size: 9, weight: .semibold)
            .foregroundStyle(.tertiary)
            .rotationEffect(.degrees(isExpanded ? 90 : 0))
            .accessibilityHidden(true)
    }
}

/// How a call went, once it is over. While it runs the row's title shimmers instead, the way
/// the status line under the transcript does, so there is no spinner here.
struct ToolCallStatusGlyph: View {
    let status: ToolCallStatus
    /// The call is over, but the command or subagent it started is not: no outcome to show yet.
    var runsInBackground = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isWorking: Bool { !status.isFinished || runsInBackground }

    var body: some View {
        ZStack {
            if let symbol {
                Image(systemName: symbol)
                    .zoomedFont(size: 11, weight: .medium)
                    .foregroundStyle(status == .failed && !isWorking ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
                    .transition(reduceMotion ? .crossfade : .scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .zoomedFrame(width: 16, height: 16)
        .contentShape(.rect)
        .animation(reduceMotion ? nil : Motion.status, value: symbol)
        .help(help)
        .accessibilityHidden(true)
    }

    private var symbol: String? {
        // Under Reduce Motion the shimmer stands still, and something has to say the call runs.
        if isWorking { return reduceMotion ? "ellipsis" : nil }
        return switch status {
        case .pending, .inProgress: nil
        case .completed: "checkmark"
        case .failed: "xmark"
        case .cancelled: "slash.circle"
        }
    }

    private var help: String {
        if runsInBackground { return String(localized: "Running in the background") }
        return switch status {
        case .pending: String(localized: "Waiting")
        case .inProgress: String(localized: "Running")
        case .completed: String(localized: "Completed")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Canceled")
        }
    }
}
