import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// The agent asking before it does something, docked above the composer. Not a sheet: the
/// transcript stays readable and the composer stays usable while the question is open.
struct PermissionCard: View {
    let request: ChatPermissionRequest
    let agentName: String
    /// How many requests are waiting, this one included.
    let queued: Int
    /// The subagent that asks, when it is not the chat's own agent.
    var subagentTitle: String?
    let respond: @MainActor (PermissionChoice) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatWorkingDirectory) private var workingDirectory
    @Environment(\.contentZoom) private var zoom
    @Environment(\.chatDiffCache) private var diffCache
    @State private var showsPreview = true

    private var call: ToolCall { request.toolCall }

    var body: some View {
        let choices = PermissionChoices(options: request.options)

        VStack(alignment: .leading, spacing: 10) {
            header
            if let planText {
                CappedHeight(maximum: 280, yields: true) {
                    ScrollView {
                        MarkdownText(planText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if hasPreview, showsPreview {
                diffs
                    // The card is docked at its bottom, so the header rises as the preview opens.
                    .transition(reduceMotion ? .fadeIn : .risingDisclosure)
            }
            PermissionButtons(choices: choices, respond: respond)
        }
        .padding(14)
        .dockGlass(.ask, in: .rect(cornerRadius: ChatMetrics.surfaceRadius))
        // Besides the `withAnimation` in the toggle: in some views here a real mouse click skips
        // that transaction, and the preview would snap.
        .animation(reduceMotion ? nil : Motion.disclosure, value: showsPreview)
        // A diff is worked out after the card is up, and takes more room than its placeholder.
        .motion(Motion.disclosure, value: readyDiffCount)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(agentName) \(call.kind.permissionPhrase)")
        .accessibilityIdentifier("chat.permission")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: ChatMetrics.symbolSpacing) {
                Image(systemName: call.kind.symbolName)
                    .foregroundStyle(.secondary)
                    .zoomedFrame(width: ChatMetrics.symbolColumn)
                Text(verbatim: "\(agentName) \(call.kind.permissionPhrase)")
                    .zoomedFont(.headline)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if queued > 1 {
                    Text("1 of \(queued)")
                        .zoomedFont(.callout, monospacedDigit: true)
                        .foregroundStyle(.secondary)
                        .help("\(queued - 1) more waiting")
                }
            }
            if let subagentTitle {
                SubagentAttribution(title: subagentTitle)
                    .chatDetailIndent()
            }
            Group {
                if let command = call.command {
                    commandText(command)
                } else if let summary = call.permissionSummary(relativeTo: workingDirectory) {
                    summaryLine(summary)
                }
            }
            .chatDetailIndent()
        }
    }

    /// The command is what is being approved, so it is shown whole: wrapped rather than cut,
    /// and scrolling only when it is a script of its own or the pane is too short for it.
    private func commandText(_ command: String) -> some View {
        // Except for one longer than anybody reads, which says where something is missing.
        let command = command.withoutMiddle(over: 50_000)
        let isScript = LineDiff.splitLines(command).count > 8 || command.count > 600
        return CappedHeight(maximum: isScript ? 140 : .infinity, yields: true) {
            ScrollView {
                Text(verbatim: command)
                    .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func summaryLine(_ summary: String) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : Motion.disclosure) { showsPreview.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: summary)
                    .zoomedFont(size: ChatMetrics.codeFontSize, design: .monospaced)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if !call.diffs.isEmpty {
                    DiffStatsBadge(diffs: call.diffs)
                        .equatable()
                        .layoutPriority(1)
                }
                if hasPreview {
                    DisclosureChevron(isExpanded: showsPreview)
                }
            }
            .foregroundStyle(.secondary)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        // Not `disabled`, which would dim the one line that says what is being asked for.
        .allowsHitTesting(hasPreview)
        .help(summary)
        .accessibilityLabel(summary)
        .accessibilityValue(hasPreview ? (showsPreview ? "Preview shown" : "Preview hidden") : "")
    }

    /// How many of the diffs that can be in view are worked out. The first few fill the preview's
    /// capped height, and asking for a whole patch would push them out of the cache again.
    private var readyDiffCount: Int {
        let cache = diffCache ?? .fallback
        return call.diffs.prefix(8).count { cache.entry(for: $0.texts).analysis != nil }
    }

    private var hasPreview: Bool {
        !call.diffs.isEmpty
    }

    /// The plan the agent wants approved, which it sends as the content of a mode switch.
    private var planText: String? {
        guard call.kind == .switchMode else { return nil }
        let text = call.textContent.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    /// One scroller for all of them, so a patch over many files leaves the buttons in the pane.
    private var diffs: some View {
        let namedDiffs = call.diffsStartingAnotherFile
        return CappedHeight(maximum: 280 * zoom, yields: true) {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(call.diffs) { diff in
                        if namedDiffs.contains(diff.id) {
                            Text(verbatim: displayPath(diff.path, relativeTo: workingDirectory ?? ""))
                                .zoomedFont(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .chatDetailIndent()
                                .help(diff.path)
                        }
                        InlineDiffView(oldText: diff.oldText, newText: diff.newText, maximumHeight: .infinity, showsBackground: false)
                            .equatable()
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            // Says that there is more to read before the answer.
            .scrollIndicatorsFlash(onAppear: true)
        }
    }
}

extension ChatPermissionRequest {
    /// What VoiceOver hears as the card opens: its cursor stays in the composer, where Return
    /// answers the request.
    func announcement(agentName: String, subagentTitle: String?, workingDirectory: String?) -> String {
        let subagent = subagentTitle.map { String(localized: "From subagent \($0)") }
        return ["\(agentName) \(toolCall.kind.permissionPhrase)", subagent, toolCall.permissionSummary(relativeTo: workingDirectory)]
            .compactMap(\.self).joined(separator: ", ")
    }
}

/// Under a card's headline when a subagent asks rather than the chat's own agent: which one,
/// since the agent's name in the headline speaks for all of them.
struct SubagentAttribution: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch")
                .accessibilityHidden(true)
            Text(verbatim: title)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .zoomedFont(.callout)
        .foregroundStyle(.tertiary)
        .help(title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("From subagent \(title)")
        .accessibilityIdentifier("chat.subagent.attribution")
    }
}

/// The answers, built from the options' kinds and names. The agent's own wording when there is
/// room for it, in one row or two; in a narrow pane short titles, with the wordy options in a
/// menu. Never a title cut off in the middle.
///
/// No keyboard shortcuts: those are the window's, and would answer from wherever the cursor is.
/// The composer hands Return and Esc on, and knows when they are not meant for the card.
private struct PermissionButtons: View {
    let choices: PermissionChoices
    let respond: @MainActor (PermissionChoice) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                rejecting(compact: false)
                allowing(compact: false)
            }
            VStack(alignment: .trailing, spacing: 8) {
                HStack(spacing: 8) { allowing(compact: false) }
                HStack(spacing: 8) { rejecting(compact: false) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                rejecting(compact: true)
                allowing(compact: true)
            }
        }
        .controlSize(.large)
    }

    @ViewBuilder private func rejecting(compact: Bool) -> some View {
        let overflow = compact ? choices.compactOverflow : choices.overflow
        if !overflow.isEmpty {
            Menu {
                ForEach(overflow) { choice in
                    Button(choice.name) { respond(choice) }
                        .accessibilityIdentifier(choice.accessibilityIdentifier)
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuIndicator(.hidden)
            .buttonStyle(.bordered)
            .buttonBorderShape(.circle)
            .fixedSize()
            .help("More Options")
            .accessibilityLabel("More Options")
            .accessibilityIdentifier("chat.permission.more")
        }
        if let reject = choices.reject {
            button(reject, compact: compact)
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder private func allowing(compact: Bool) -> some View {
        ForEach(compact ? choices.compactSecondary : choices.secondary) { choice in
            button(choice, compact: compact)
                .buttonStyle(.bordered)
        }
        if let primary = choices.primary {
            button(primary, compact: compact)
                .buttonStyle(.glassProminent)
        }
    }

    private func button(_ choice: PermissionChoice, compact: Bool) -> some View {
        let title = compact ? (choice.compactTitle ?? choice.name) : choice.name
        return Button(title) { respond(choice) }
            .buttonBorderShape(.capsule)
            .fixedSize()
            .help(title == choice.name ? "" : choice.name)
            .accessibilityLabel(choice.name)
            .accessibilityIdentifier(choice.accessibilityIdentifier)
    }
}

#if DEBUG
@MainActor
private func attributedPermissionPreview() -> some View {
    var request = ChatPreviewSamples.editPermissionRequest
    request.subagentID = "preview-child"
    return VStack(spacing: 16) {
        PermissionCard(request: request, agentName: "Claude Code", queued: 1, subagentTitle: "Investigate the flaky login test", respond: { _ in })
        PermissionCard(request: request, agentName: "Claude Code", queued: 2, respond: { _ in })
    }
    // The card gives way to a small window, which on its own a preview's would be.
    .fixedSize(horizontal: false, vertical: true)
    .padding(24)
    .frame(width: 600)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Permission, From a Subagent") {
    attributedPermissionPreview()
}

#Preview("Permission, From a Subagent, Dark") {
    attributedPermissionPreview()
        .preferredColorScheme(.dark)
}
#endif
