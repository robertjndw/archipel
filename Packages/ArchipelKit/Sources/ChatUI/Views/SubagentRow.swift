import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// A subagent: one line with its title, a word on how it stands and its outcome, opening onto
/// what it was asked, what it did and what it answered.
///
/// One row for both ways an agent tells of subagents: a session of its own the protocol exposes,
/// or Claude's grouping of the steps under the call that started it. A subagent no call is shown
/// for gets a stand-in call where its parent announced it, and looks the same.
///
/// The closed row never changes height. While the subagent runs, the open row lists a fixed
/// window of its newest steps for the same reason: a row of the lazy transcript that grows does
/// so in visible steps.
struct SubagentRow: View, Equatable {
    let call: ToolCall
    let status: SubagentStatus
    let steps: [ToolCall]
    let isExpanded: Bool
    let toggle: () -> Void
    /// Stops the subagent with this session id.
    var cancel: (String) -> Void = { _ in }

    @Environment(\.chatWorkingDirectory) private var workingDirectory

    nonisolated static func == (lhs: SubagentRow, rhs: SubagentRow) -> Bool {
        lhs.call == rhs.call && lhs.status == rhs.status && lhs.steps == rhs.steps && lhs.isExpanded == rhs.isExpanded
    }

    private var hasDetails: Bool {
        status.description != nil || !steps.isEmpty || call.hasTextContent
    }

    private var stop: (() -> Void)? {
        guard status.canCancel, let id = status.sessionID else { return nil }
        return { cancel(id) }
    }

    var body: some View {
        let title = call.displayTitle(relativeTo: workingDirectory)
        let note = SubagentStatus.note(phase: status.phase, steps: steps, workingDirectory: workingDirectory)
        VStack(alignment: .leading, spacing: 0) {
            SubagentHeader(
                title: title, note: note, phase: status.phase,
                hasDetails: hasDetails, isExpanded: isExpanded, toggle: toggle, stop: stop
            )
            if isExpanded {
                SubagentDetail(description: status.description, steps: steps, isWorking: status.phase.isWorking, reply: call.subagentReply)
                    .chatDetailIndent()
                    .padding(.top, 4)
                    .padding(.bottom, 10)
                    .motionTransition(.disclosure, reduced: .fadeIn)
            }
        }
    }
}

/// The line of a subagent. Hovering one the agent lets the user stop puts a stop button where
/// its outcome goes.
private struct SubagentHeader: View {
    let title: String
    let note: String?
    let phase: SubagentPhase
    let hasDetails: Bool
    let isExpanded: Bool
    let toggle: () -> Void
    let stop: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var spokenLabel: String {
        [title, SubagentStatus.spokenState(of: phase), phase == .running ? note : nil]
            .compactMap(\.self)
            .joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: ChatMetrics.symbolSpacing) {
            Button(action: toggle) {
                SubagentLine(title: title, note: note, phase: phase, showsChevron: hasDetails, isExpanded: isExpanded, chevronVisible: isHovered || isExpanded)
            }
            .buttonStyle(.plain)
            // Not `disabled`, which would dim the row: a subagent that did nothing yet is still
            // part of the record.
            .allowsHitTesting(hasDetails)
            .accessibilityLabel(spokenLabel)
            .accessibilityValue(hasDetails ? (isExpanded ? "Expanded" : "Collapsed") : "")
            .accessibilityIdentifier("chat.subagent")
            .accessibilityActions {
                if let stop {
                    Button("Stop Subagent", action: stop)
                }
            }
            ZStack {
                if let stop, isHovered {
                    Button(action: stop) {
                        Image(systemName: "stop.circle")
                            .zoomedFont(size: 12, weight: .medium)
                            .zoomedFrame(width: 16, height: 16)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Stop Subagent")
                    .accessibilityLabel("Stop Subagent")
                    .accessibilityIdentifier("chat.subagent.stop")
                    .transition(.opacity)
                } else {
                    SubagentGlyph(phase: phase)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : Motion.hover, value: isHovered && stop != nil)
        }
        .zoomedFont(.callout)
        .foregroundStyle(.secondary)
        .zoomedFrame(height: ChatMetrics.activityRowHeight)
        .contentShape(.rect)
        .background {
            // Reaches past the text on both sides, like a tool call's.
            RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                .fill(.quinary)
                .padding(.horizontal, -6)
                .opacity(isHovered && hasDetails ? 1 : 0)
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
    }
}

/// The symbol, title and note of a subagent's line, without what makes it a control: shared by
/// the row and by a call that only refers to the subagent.
struct SubagentLine: View {
    let title: String
    let note: String?
    let phase: SubagentPhase
    var showsChevron = false
    var isExpanded = false
    var chevronVisible = false

    /// How long a note has to hold before it is shown: quick steps would flicker through the line.
    private static let settleTime: Duration = .milliseconds(350)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The last note of a running subagent that held. Nil until there is one, and while the
    /// subagent does not run.
    @State private var settledNote: String? = nil

    /// Only steps wait: an outcome or a question shows at once.
    private var shownNote: String? {
        guard phase == .running, note != nil else { return note }
        return settledNote ?? note
    }

    var body: some View {
        let shownNote = shownNote
        HStack(spacing: ChatMetrics.symbolSpacing) {
            Image(systemName: "arrow.triangle.branch")
                .zoomedFont(size: 12)
                .zoomedFrame(width: ChatMetrics.symbolColumn)
            SearchableText(text: title)
                .lineLimit(1)
                .truncationMode(.middle)
                // Every phase keeps the modifier, so the shimmer stopping never rebuilds the
                // title in the middle of a change.
                .shimmer(isActive: phase == .running)
            if let shownNote {
                Text(verbatim: shownNote)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    // The one thing on the line that asks something of the reader.
                    .foregroundStyle(phase == .needsAnswer ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .contentTransition(reduceMotion ? .identity : .interpolate)
                    .help(shownNote)
            }
            if showsChevron {
                DisclosureChevron(isExpanded: isExpanded)
                    .opacity(chevronVisible ? 1 : 0)
            }
            Spacer(minLength: 8)
        }
        .motion(Motion.change, value: shownNote)
        .contentShape(.rect)
        .task(id: RunningNote(isRunning: phase == .running, text: note)) {
            guard phase == .running else {
                settledNote = nil
                return
            }
            if settledNote != nil {
                try? await Task.sleep(for: Self.settleTime)
                guard !Task.isCancelled else { return }
            }
            settledNote = note
        }
    }

    private struct RunningNote: Equatable {
        var isRunning: Bool
        var text: String?
    }
}

/// How a subagent stands, at the end of its line. While it runs the title shimmers instead, so
/// there is no spinner here.
struct SubagentGlyph: View {
    let phase: SubagentPhase

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let symbol {
                Image(systemName: symbol)
                    .zoomedFont(size: 11, weight: .medium)
                    .foregroundStyle(style)
                    .transition(reduceMotion ? .crossfade : .scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .zoomedFrame(width: 16, height: 16)
        .contentShape(.rect)
        .animation(reduceMotion ? nil : Motion.status, value: symbol)
        .help(SubagentStatus.help(for: phase))
        .accessibilityHidden(true)
    }

    private var symbol: String? {
        switch phase {
        // Under Reduce Motion the shimmer stands still, and something has to say it runs.
        case .running: reduceMotion ? "ellipsis" : nil
        case .needsAnswer: "exclamationmark.circle"
        case .finished: "checkmark"
        case let .stopped(stop):
            switch stop {
            case .outputLimit, .stepLimit: "pause.circle"
            case .declined: "hand.raised"
            case .cancelled: "slash.circle"
            case .failed: "xmark"
            }
        // Claims nothing, done or not.
        case .unknown: nil
        }
    }

    private var style: AnyShapeStyle {
        switch phase {
        case .needsAnswer: AnyShapeStyle(.tint)
        case .stopped(.failed): AnyShapeStyle(.red)
        default: AnyShapeStyle(.tertiary)
        }
    }
}

/// What an open subagent row shows: what it was asked to do, its steps and its answer.
private struct SubagentDetail: View {
    let description: String?
    let steps: [ToolCall]
    let isWorking: Bool
    let reply: String?

    @Environment(\.contentZoom) private var zoom

    /// About eight steps; a long run scrolls inside its row rather than taking the page.
    private static let maximumHeight: CGFloat = 220

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let description {
                Text(verbatim: description)
                    .zoomedFont(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !steps.isEmpty {
                if isWorking {
                    SubagentStepWindowView(steps: steps)
                } else {
                    CappedHeight(maximum: Self.maximumHeight * zoom) {
                        ScrollView {
                            SubagentSteps(steps: steps)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    // Takes the window's place, and the reply comes with it, as the subagent
                    // finishes. Only fades: the row must not grow with an animation, see above.
                    .transition(.fadeIn)
                }
            }
            if let reply {
                MarkdownText(reply)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .transition(.fadeIn)
            }
        }
    }
}

/// The newest steps of a running subagent under a line counting the rest. New steps push the
/// list up from below, so the eye follows them without the row changing height.
private struct SubagentStepWindowView: View {
    let steps: [ToolCall]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let (hidden, shown) = SubagentStepWindow.window(count: steps.count)
        VStack(alignment: .leading, spacing: 0) {
            if hidden > 0 {
                HStack(spacing: ChatMetrics.symbolSpacing) {
                    Image(systemName: "ellipsis")
                        .zoomedFont(size: 12)
                        .zoomedFrame(width: ChatMetrics.symbolColumn)
                    Text(verbatim: SubagentStepWindow.earlierLine(hidden))
                        .contentTransition(reduceMotion ? .identity : .numericText(value: Double(hidden)))
                }
                .zoomedFont(.callout)
                .foregroundStyle(.tertiary)
                .zoomedFrame(height: ChatMetrics.activityRowHeight)
                .accessibilityElement(children: .combine)
            }
            SubagentSteps(steps: Array(steps[shown]))
        }
        .clipped()
        .animation(reduceMotion ? nil : Motion.disclosure, value: steps.last?.toolCallId)
        .animation(reduceMotion ? nil : Motion.disclosure, value: hidden)
    }
}

/// What a subagent did, one line a step.
private struct SubagentSteps: View {
    let steps: [ToolCall]

    @Environment(\.chatWorkingDirectory) private var workingDirectory

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { step in
                HStack(spacing: ChatMetrics.symbolSpacing) {
                    Image(systemName: step.symbolName)
                        .zoomedFont(size: 12)
                        .zoomedFrame(width: ChatMetrics.symbolColumn)
                    Text(verbatim: step.displayTitle(relativeTo: workingDirectory))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .shimmer(isActive: !step.status.isFinished)
                    Spacer(minLength: 8)
                    ToolCallStatusGlyph(status: step.status)
                }
                .zoomedFrame(height: ChatMetrics.activityRowHeight)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(step.accessibilityLabel(relativeTo: workingDirectory))
                // A running subagent's window drops its oldest step as a new one comes, and the
                // step below slides up into its place. A plain fade would leave the old one
                // under that step's text.
                .transition(.asymmetric(insertion: .opacity, removal: .disclosure))
            }
        }
        .zoomedFont(.callout)
        .foregroundStyle(.secondary)
    }
}

#if DEBUG
private enum SubagentRowSamples {
    static func step(_ id: String, _ title: String, _ kind: ToolKind, _ status: ToolCallStatus = .completed) -> ToolCall {
        ToolCall(toolCallId: id, title: title, kind: kind, status: status)
    }

    static let steps: [ToolCall] = [
        step("s1", "Search for \"isFormValid\"", .search),
        step("s2", "Read Sources/Login/LoginViewModel.swift", .read),
        step("s3", "Read Sources/Login/PasswordField.swift", .read),
        step("s4", "Search for \"testLogin\"", .search),
        step("s5", "Read Tests/LoginTests/LoginViewModelTests.swift", .read),
        step("s6", "swift test --filter LoginTests", .execute),
        step("s7", "Read Sources/Networking/SessionStore.swift", .read),
    ]

    static func call(_ title: String, status: ToolCallStatus = .inProgress, reply: String? = nil) -> ToolCall {
        var call = ToolCall(
            toolCallId: "agent-\(title.hashValue)", title: title, kind: .think, status: status,
            content: reply.map { [.content(.text($0))] } ?? []
        )
        call.toolName = "Agent"
        return call
    }

    static let reply = """
    The flaky test is **`testLoginRetries`**: it waits a fixed 0.5 s for the retry, which CI \
    sometimes misses. Waiting on the retry's completion instead makes it pass 200 runs in a row.
    """
}

@MainActor
private func subagentRowPreviews() -> some View {
    let running = SubagentStatus(sessionID: "c1", phase: .running, canCancel: true)
    return VStack(alignment: .leading, spacing: 0) {
        SubagentRow(call: SubagentRowSamples.call("Investigate the flaky login test"), status: running, steps: Array(SubagentRowSamples.steps.prefix(3)), isExpanded: false, toggle: {})
        SubagentRow(
            call: SubagentRowSamples.call("Review the session store for thread safety and every place that writes to it"),
            status: running, steps: SubagentRowSamples.steps, isExpanded: false, toggle: {}
        )
        SubagentRow(call: SubagentRowSamples.call("Check the password rules"), status: SubagentStatus(sessionID: "c2", phase: .needsAnswer, canCancel: true), steps: Array(SubagentRowSamples.steps.prefix(2)), isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Map the login flow", status: .completed), status: SubagentStatus(phase: .finished), steps: SubagentRowSamples.steps, isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Summarize the networking layer", status: .completed), status: SubagentStatus(phase: .stopped(.stepLimit)), steps: SubagentRowSamples.steps, isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Write the migration", status: .completed), status: SubagentStatus(phase: .stopped(.declined)), steps: [], isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Profile the cold start", status: .cancelled), status: SubagentStatus(phase: .stopped(.cancelled)), steps: Array(SubagentRowSamples.steps.prefix(4)), isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Run the UI tests", status: .failed), status: SubagentStatus(phase: .stopped(.failed("The simulator could not boot."))), steps: Array(SubagentRowSamples.steps.prefix(1)), isExpanded: false, toggle: {})
        SubagentRow(call: SubagentRowSamples.call("Tidy the README"), status: SubagentStatus(sessionID: "c3", phase: .unknown), steps: Array(SubagentRowSamples.steps.prefix(2)), isExpanded: false, toggle: {})
    }
    .padding(24)
    .frame(width: 560, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

@MainActor
private func subagentRowExpandedPreviews() -> some View {
    VStack(alignment: .leading, spacing: 0) {
        SubagentRow(
            call: SubagentRowSamples.call("Investigate the flaky login test"),
            status: SubagentStatus(sessionID: "c1", description: "Find out why testLoginRetries fails on CI about one run in ten.", phase: .running, canCancel: true),
            steps: SubagentRowSamples.steps + [SubagentRowSamples.step("s8", "Read Sources/Login/LoginView.swift", .read, .inProgress)],
            isExpanded: true, toggle: {}
        )
        SubagentRow(
            call: SubagentRowSamples.call("Investigate the flaky login test", status: .completed, reply: SubagentRowSamples.reply),
            status: SubagentStatus(phase: .finished),
            steps: SubagentRowSamples.steps,
            isExpanded: true, toggle: {}
        )
    }
    .padding(24)
    .frame(width: 560, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Subagent Rows") {
    subagentRowPreviews()
}

#Preview("Subagent Rows, Dark") {
    subagentRowPreviews()
        .preferredColorScheme(.dark)
}

#Preview("Subagent Rows, Expanded") {
    subagentRowExpandedPreviews()
}

#Preview("Subagent Rows, Expanded, Dark") {
    subagentRowExpandedPreviews()
        .preferredColorScheme(.dark)
}

@MainActor
private func subagentFoldPreviews() -> some View {
    let phases: [SubagentPhase] = [.running, .running, .needsAnswer, .finished, .running]
    return VStack(alignment: .leading, spacing: 0) {
        ActivityFoldRow(fold: ActivityFold(subagents: phases.indices.map { .toolCall(ToolCall(toolCallId: "p\($0)", title: "", kind: .think, status: .inProgress)) }, phases: phases, openedByReader: false), toggle: {})
        ActivityFoldRow(fold: ActivityFold(subagents: (0..<4).map { .toolCall(ToolCall(toolCallId: "q\($0)", title: "", kind: .think, status: .completed)) }, phases: [.finished, .finished, .stopped(.failed(nil)), .finished], openedByReader: false), toggle: {})
    }
    .padding(24)
    .frame(width: 560, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Subagent Fold") {
    subagentFoldPreviews()
}

#Preview("Subagent Fold, Dark") {
    subagentFoldPreviews()
        .preferredColorScheme(.dark)
}
#endif
