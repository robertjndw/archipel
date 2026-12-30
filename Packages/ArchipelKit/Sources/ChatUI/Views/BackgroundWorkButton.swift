import ACPKit
import SwiftUI
import UISupport

/// In the composer's bar while the agent has shells or subagents running. Their rows in the
/// conversation say so too, but those scroll away, and a shell left running matters most once
/// the turn that started it is long over.
struct BackgroundWorkButton: View {
    /// The calls whose command or subagent is still running, oldest first.
    let work: [BackgroundWorkEntry]
    /// Scrolls the conversation to the row of a transcript item.
    var reveal: (String) -> Void = { _ in }
    /// Stops the subagent with this session id.
    var cancel: (String) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isOpen = false

    private var needingAnswer: Int {
        work.count { $0.status?.phase == .needsAnswer }
    }

    var body: some View {
        let needingAnswer = needingAnswer
        let label = BackgroundWorkLabel.text(count: work.count, needingAnswer: needingAnswer)
        Button {
            isOpen.toggle()
        } label: {
            // Shimmers like everything else that stands for work going on. Waiting on the user
            // is not that, and is said in words that stand still.
            Text(verbatim: label)
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(needingAnswer > 0 ? needingAnswer : work.count)))
                // The shimmer sets the color, waiting or not.
                .shimmer(isActive: BackgroundWorkLabel.isWorking(needingAnswer: needingAnswer), base: needingAnswer > 0 ? .primary : .secondary)
                .barItemLabel()
        }
        .buttonStyle(.plain)
        .barItem(isActive: isOpen)
        .zoomedFont(.callout)
        .help(Self.summary(of: work))
        .accessibilityLabel(Self.summary(of: work))
        .accessibilityIdentifier("chat.backgroundWork")
        .popover(isPresented: $isOpen, arrowEdge: .top) {
            BackgroundWorkList(
                work: work,
                reveal: { id in
                    isOpen = false
                    reveal(id)
                },
                cancel: cancel
            )
        }
        .animation(reduceMotion ? nil : Motion.change, value: label)
    }

    /// "1 command and 2 subagents running in the background", and how many of them wait on the
    /// user.
    static func summary(of work: [BackgroundWorkEntry]) -> String {
        let subagents = work.count { $0.status != nil }
        let commands = work.count - subagents
        let parts = [
            commands == 0 ? nil : commands == 1 ? String(localized: "1 command") : String(localized: "\(commands) commands"),
            subagents == 0 ? nil : subagents == 1 ? String(localized: "1 subagent") : String(localized: "\(subagents) subagents"),
        ].compactMap(\.self)
        let waiting = work.count { $0.status?.phase == .needsAnswer }
        let running = parts.joined(separator: String(localized: " and ")) + String(localized: " running in the background")
        return switch waiting {
        case 0: running
        case 1: running + String(localized: ", 1 needs your answer")
        default: running + String(localized: ", \(waiting) need your answer")
        }
    }
}

/// The background work, one entry each: what it is, and for a subagent the word on how it
/// stands. A click goes to its row in the conversation.
private struct BackgroundWorkList: View {
    let work: [BackgroundWorkEntry]
    let reveal: (String) -> Void
    let cancel: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Running in the Background")
                .zoomedFont(.headline)
            VStack(alignment: .leading, spacing: 2) {
                ForEach(work) { entry in
                    BackgroundWorkRow(entry: entry, reveal: reveal, cancel: cancel)
                        .motionTransition(.disclosure, reduced: .fadeIn)
                }
            }
            .motion(Motion.disclosure, value: work.map(\.id))
            // The hover fills reach past the rows by as much as a transcript row's do.
            .padding(.horizontal, -6)
        }
        .padding(14)
        .zoomedFrame(width: 320, alignment: .leading)
    }
}

private struct BackgroundWorkRow: View {
    let entry: BackgroundWorkEntry
    let reveal: (String) -> Void
    let cancel: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatWorkingDirectory) private var workingDirectory
    @State private var isHovered = false

    private var call: ToolCall { entry.call }

    private var title: String {
        call.displayTitle(relativeTo: workingDirectory)
    }

    /// What a subagent is busy with or waits for; a shell has nothing to add to its command.
    private var note: String? {
        guard let status = entry.status else { return nil }
        return SubagentStatus.note(phase: status.phase, steps: entry.steps, workingDirectory: workingDirectory)
    }

    private var stop: (() -> Void)? {
        guard let status = entry.status, status.canCancel, let id = status.sessionID else { return nil }
        return { cancel(id) }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: ChatMetrics.symbolSpacing) {
            Button {
                if let itemID = entry.itemID { reveal(itemID) }
            } label: {
                lines
            }
            .buttonStyle(.plain)
            .allowsHitTesting(entry.itemID != nil)
            .accessibilityLabel([title, entry.status.map { SubagentStatus.spokenState(of: $0.phase) }, note].compactMap(\.self).joined(separator: ", "))
            .accessibilityHint(entry.itemID == nil ? "" : "Shows it in the conversation")
            .accessibilityIdentifier("chat.backgroundWork.item")
            .accessibilityActions {
                if let stop {
                    Button("Stop Subagent", action: stop)
                }
            }
            if let stop {
                Button(action: stop) {
                    Image(systemName: "stop.circle")
                        .zoomedFont(size: 12, weight: .medium)
                        .zoomedFrame(width: 16, height: 16)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .foregroundStyle(isHovered ? .secondary : .tertiary)
                .help("Stop Subagent")
                .accessibilityLabel("Stop Subagent")
                .accessibilityIdentifier("chat.subagent.stop")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                .fill(.quinary)
                .opacity(isHovered && entry.itemID != nil ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
    }

    private var lines: some View {
        HStack(alignment: .firstTextBaseline, spacing: ChatMetrics.symbolSpacing) {
            Image(systemName: call.symbolName)
                .zoomedFont(size: 12)
                .zoomedFrame(width: ChatMetrics.symbolColumn)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                // The button that opened the list already shimmers for all of them.
                Text(verbatim: title)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if let note {
                    Text(verbatim: note)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .zoomedFont(.caption)
                        .foregroundStyle(entry.status?.phase == .needsAnswer ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .contentTransition(reduceMotion ? .identity : .interpolate)
                }
            }
            .motion(Motion.change, value: note)
            Spacer(minLength: 0)
        }
        .zoomedFont(.callout)
        .contentShape(.rect)
    }
}

#if DEBUG
@MainActor
private enum BackgroundWorkSamples {
    static func agent(_ id: String, _ title: String) -> ToolCall {
        var call = ToolCall(toolCallId: id, title: title, kind: .think, status: .inProgress)
        call.toolName = "Agent"
        return call
    }

    static let steps = [
        ToolCall(toolCallId: "s1", title: "Search for \"testLogin\"", kind: .search, status: .completed),
        ToolCall(toolCallId: "s2", title: "Read Tests/LoginTests/LoginViewModelTests.swift", kind: .read, status: .inProgress),
    ]

    static var work: [BackgroundWorkEntry] {
        var server = ToolCall(toolCallId: "server", title: "npm run dev", kind: .execute, status: .completed)
        server.backgroundTaskId = "b1"
        return [
            BackgroundWorkEntry(call: server, status: nil, steps: [], itemID: "tool:server"),
            BackgroundWorkEntry(
                call: agent("a1", "Investigate the flaky login test"),
                status: SubagentStatus(sessionID: "c1", phase: .running, canCancel: true), steps: steps, itemID: "tool:a1"
            ),
            BackgroundWorkEntry(
                call: agent("a2", "Check the password rules"),
                status: SubagentStatus(sessionID: "c2", phase: .needsAnswer, canCancel: true), steps: steps, itemID: "tool:a2"
            ),
            BackgroundWorkEntry(
                call: agent("a3", "Map the login flow"),
                status: SubagentStatus(phase: .running), steps: Array(steps.prefix(1)), itemID: "tool:a3"
            ),
        ]
    }
}

@MainActor
private func backgroundWorkPreview() -> some View {
    VStack(alignment: .leading, spacing: 20) {
        HStack(spacing: 12) {
            BackgroundWorkButton(work: BackgroundWorkSamples.work)
            BackgroundWorkButton(work: BackgroundWorkSamples.work.filter { $0.status?.phase != .needsAnswer })
        }
        BackgroundWorkList(work: BackgroundWorkSamples.work, reveal: { _ in }, cancel: { _ in })
            .background(.background, in: .rect(cornerRadius: ChatMetrics.surfaceRadius))
    }
    .padding(24)
    .frame(width: 420, alignment: .leading)
    .background(Color(nsColor: .windowBackgroundColor))
}

#Preview("Background Work List") {
    backgroundWorkPreview()
}

#Preview("Background Work List, Dark") {
    backgroundWorkPreview()
        .preferredColorScheme(.dark)
}
#endif
