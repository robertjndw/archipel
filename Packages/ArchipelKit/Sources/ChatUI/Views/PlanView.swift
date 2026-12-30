import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// The agent's plan as a pill above the composer: how far along it is and the step it is on.
/// Opens into the whole checklist, or the whole document for a plan written as Markdown.
///
/// An agent can keep several plans. Closed, the pill shows the one the agent is at work on;
/// open, a pager steps through the others.
struct PlanView: View {
    /// In the order the agent first sent them.
    let plans: [ChatPlan]
    /// The plan the agent is at work on, from `ChatTranscript.activePlanID`.
    let activeID: String?

    /// Whether the pill is open and the plan it is paged to, from the session's view state.
    let state: PlanPresentation

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isExpanded: Bool { state.isExpanded }
    private var pagedID: String? { state.pagedID }

    private var shownIndex: Int {
        let wanted = isExpanded ? pagedID ?? activeID : activeID
        return plans.firstIndex { $0.id == wanted } ?? plans.firstIndex { $0.id == activeID } ?? max(plans.count - 1, 0)
    }

    var body: some View {
        if plans.indices.contains(shownIndex) {
            pill(plans[shownIndex])
        }
    }

    private func pill(_ plan: ChatPlan) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : Motion.disclosure) {
                        state.isExpanded.toggle()
                        if !state.isExpanded { state.pagedID = nil }
                    }
                } label: {
                    PlanHeader(plan: plan, isExpanded: isExpanded)
                        // Another plan taking the pill fades in over the last one's line.
                        .id(plan.id)
                        .transition(.opacity)
                        .zoomedFrame(height: Self.pillHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(PlanHeader.accessibilityLabel(for: plan))
                .accessibilityValue(isExpanded ? String(localized: "Expanded") : PlanHeader.accessibilityValue(for: plan))
                .accessibilityIdentifier("chat.plan")

                if isExpanded, plans.count > 1 {
                    Spacer(minLength: 8)
                    StepPager(index: shownIndex, count: plans.count, noun: String(localized: "Plan")) { index in
                        withAnimation(reduceMotion ? nil : Motion.selection) { state.pagedID = plans[index].id }
                    }
                    .accessibilityIdentifier("chat.plan.pager")
                    .transition(.opacity)
                }
            }

            if isExpanded {
                PlanBody(plan: plan)
                    // A plan of its own each, so paging fades one out and the next in rather than
                    // morphing one checklist into another.
                    .id(plan.id)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                    // The steps are laid out in full at once. The pill is docked at its bottom, so
                    // the header rises as they open, and they are clipped at an edge that rises
                    // with it rather than drawn under it.
                    .transition(reduceMotion ? .fadeIn : .risingDisclosure)
            }
        }
        .padding(.horizontal, 12)
        // Closed, the pill is as wide as its one line. Open, it has a width of its own, so long
        // steps wrap inside it instead of stretching it.
        .frame(maxWidth: isExpanded ? 440 : nil, alignment: .leading)
        .fixedSize(horizontal: !isExpanded, vertical: false)
        // The steps are laid out at full width from the first frame while the glass still grows to
        // it. Without the clip their text sticks out past the side of the glass.
        .clipShape(.rect(cornerRadius: CornerRadius.panel))
        // The panel radius rather than a capsule: closed, it is more than half the pill's height,
        // so the pill is round at the ends anyway; open, a capsule would keep rounding the whole
        // side as the checklist grows.
        .dockGlass(.plan, in: .rect(cornerRadius: CornerRadius.panel))
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : Motion.selection, value: plan.id)
        // The toggle above animates with `withAnimation` too, but in some views here a real mouse
        // click skips that transaction, and then the pill would snap open.
        .animation(reduceMotion ? nil : Motion.disclosure, value: isExpanded)
        // The agent ticks steps off with no animation of its own. Without this the ring, the
        // count and the pill's width all jump; Markdown plans are left out, since they change
        // as they are written.
        .animation(reduceMotion ? nil : Motion.disclosure, value: Self.entries(of: plan))
        .onChange(of: plans.map(\.id)) { old, new in
            // The plan paged to was taken away: stay where it was, on the plan that moved up
            // into its place, or the one before it at the end.
            guard let paged = pagedID, !new.contains(paged), let index = old.firstIndex(of: paged), !new.isEmpty else { return }
            state.pagedID = new[min(index, new.count - 1)]
        }
    }

    static let pillHeight: CGFloat = 30

    private static func entries(of plan: ChatPlan) -> [PlanEntry]? {
        if case let .entries(entries) = plan.content { entries } else { nil }
    }
}

/// Whether the plan pill is open, and which plan it is paged to. Outlives the pill, which gives
/// way to every permission or question card and would otherwise come back closed.
@MainActor @Observable
final class PlanPresentation {
    var isExpanded: Bool
    /// The plan paged to while the pill is open. Nil follows the plan the agent is at work on.
    var pagedID: String?

    /// Previews pass `isExpanded` to start with the plan open, and `pagedID` to open on another
    /// plan than the active one.
    init(isExpanded: Bool = false, pagedID: String? = nil) {
        self.isExpanded = isExpanded
        self.pagedID = pagedID
    }

    /// Back to a closed pill, for plans that start over.
    func reset() {
        isExpanded = false
        pagedID = nil
    }
}

/// The pill's one line: progress and the step under way for a checklist, the title for a
/// document.
private struct PlanHeader: View {
    let plan: ChatPlan
    let isExpanded: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            switch plan.content {
            case let .entries(entries):
                let progress = PlanProgress(entries: entries)
                PlanMark(fraction: progress.fraction)
                    .zoomedFrame(width: 14, height: 14)
                Text("\(progress.completed) of \(entries.count)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: Double(progress.completed)))
                title(isExpanded ? String(localized: "Plan") : progress.current?.content ?? String(localized: "Plan complete"))
            case let .markdown(markdown, _):
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .zoomedFrame(width: 14, height: 14)
                    .accessibilityHidden(true)
                // Open, the document's own heading is right below.
                title(isExpanded ? String(localized: "Plan") : PlanProgress.title(ofMarkdown: markdown) ?? String(localized: "Plan"))
            }
            DisclosureChevron(isExpanded: isExpanded)
        }
        .zoomedFont(.callout)
    }

    /// The closed and the open title are views of their own, so the outgoing one is gone before
    /// the incoming one becomes readable. Cross-faded at the same pace, the two words overlap.
    private func title(_ text: String) -> some View {
        Text(verbatim: text)
            .lineLimit(1)
            .id(isExpanded)
            .transition(.asymmetric(
                insertion: .opacity.animation(.easeOut(duration: 0.12).delay(0.06)),
                removal: .opacity.animation(.easeOut(duration: 0.06))
            ))
    }

    static func accessibilityLabel(for plan: ChatPlan) -> String {
        switch plan.content {
        case let .entries(entries):
            String(localized: "Plan, \(PlanProgress(entries: entries).completed) of \(entries.count) steps done")
        case let .markdown(markdown, _):
            String(localized: "Plan, \(PlanProgress.title(ofMarkdown: markdown) ?? String(localized: "document"))")
        }
    }

    static func accessibilityValue(for plan: ChatPlan) -> String {
        guard case let .entries(entries) = plan.content else { return String(localized: "Collapsed") }
        return PlanProgress(entries: entries).current?.content ?? String(localized: "Complete")
    }
}

/// The ring of a checklist. Once every step is done it closes and a checkmark takes its place. Gray,
/// since the tint in a plan marks the current step.
private struct PlanMark: View {
    let fraction: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Set from the start for a plan that is already complete, so only one that finishes on screen
    /// draws its checkmark.
    @State private var showsCheck: Bool

    /// About as long as the ring takes to close.
    private static let closingTime: Duration = .milliseconds(180)

    init(fraction: Double) {
        self.fraction = fraction
        _showsCheck = State(initialValue: fraction >= 1)
    }

    var body: some View {
        let isComplete = fraction >= 1
        ZStack {
            // Hidden rather than removed: a ring on its way out would stop short of closing.
            ProgressRing(fraction: fraction)
                .motion(Motion.disclosure, value: fraction)
                .opacity(showsCheck ? 0 : 1)
            if showsCheck {
                Image(systemName: "checkmark.circle.fill")
                    .zoomedFont(size: 12)
                    .foregroundStyle(.secondary)
                    .transition(reduceMotion ? .crossfade : AnyTransition(.symbolEffect(.drawOn)).combined(with: .opacity))
                    .accessibilityHidden(true)
            }
        }
        // With Reduce Motion both only fade, so the animation stays.
        .animation(Motion.crossfade, value: showsCheck)
        .task(id: isComplete) {
            guard isComplete != showsCheck else { return }
            if isComplete {
                try? await Task.sleep(for: Self.closingTime)
                guard !Task.isCancelled else { return }
            }
            showsCheck = isComplete
        }
    }
}

/// What the pill says about a plan, worked out from its content alone.
struct PlanProgress {
    var completed: Int
    var count: Int
    /// The step being worked on, or the next one up, or nothing once all are done.
    var current: PlanEntry?

    init(entries: [PlanEntry]) {
        completed = entries.count { $0.status == .completed }
        count = entries.count
        current = entries.first { $0.status == .inProgress } ?? entries.first { $0.status == .pending }
    }

    var fraction: Double { Double(completed) / Double(max(count, 1)) }

    /// The first heading of a Markdown plan, or its first line when it has none, without the
    /// Markdown around it. Nil for a plan with nothing in it yet.
    static func title(ofMarkdown markdown: String) -> String? {
        let lines = markdown.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let heading = lines.first { $0.hasPrefix("#") }
        guard var line = heading ?? lines.first else { return nil }
        line = String(line.drop { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        // Emphasis on a whole first line is a heading by other means.
        for marker in ["**", "__", "*", "_"] where line.hasPrefix(marker) && line.hasSuffix(marker) && line.count > marker.count * 2 {
            line = String(line.dropFirst(marker.count).dropLast(marker.count))
            break
        }
        return line.isEmpty ? nil : line
    }
}

/// The open plan: its checklist, or its document.
private struct PlanBody: View {
    let plan: ChatPlan

    var body: some View {
        CappedHeight(maximum: 220) {
            ScrollView {
                switch plan.content {
                case let .entries(entries):
                    PlanSteps(entries: entries)
                case let .markdown(markdown, _):
                    MarkdownText(markdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct PlanSteps: View {
    let entries: [PlanEntry]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A step is known by what it says, and by how often the same words came before it in the
    /// plan, so a step inserted in the middle does not take over the rows below it.
    private var keyed: [(key: String, entry: PlanEntry)] {
        var seen: [String: Int] = [:]
        return entries.map { entry in
            let occurrence = seen[entry.content, default: 0]
            seen[entry.content] = occurrence + 1
            return ("\(occurrence):\(entry.content)", entry)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(keyed, id: \.key) { _, entry in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: symbol(for: entry.status))
                        .foregroundStyle(entry.status == .inProgress ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .zoomedFrame(width: 14)
                    Text(verbatim: entry.content)
                        .fontWeight(entry.status == .inProgress ? .medium : .regular)
                        .foregroundStyle(entry.status == .completed ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(entry.content), \(spokenStatus(entry.status))")
            }
        }
        .zoomedFont(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func symbol(for status: PlanEntryStatus) -> String {
        switch status {
        case .completed: "checkmark.circle.fill"
        case .inProgress: "circle.dotted.circle"
        case .pending: "circle"
        }
    }

    private func spokenStatus(_ status: PlanEntryStatus) -> String {
        switch status {
        case .completed: String(localized: "done")
        case .inProgress: String(localized: "in progress")
        case .pending: String(localized: "to do")
        }
    }
}

/// "2 of 3" between a back and a forward chevron, for stepping through a few things that share
/// one place, such as the agent's plans. Stops at both ends rather than wrapping, so the count
/// always reads in order.
struct StepPager: View {
    /// Counted from zero.
    let index: Int
    let count: Int
    /// What is being paged through, for VoiceOver: "Plan 2 of 3".
    var noun: String = String(localized: "Item")
    let select: @MainActor (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            chevron("chevron.left", label: String(localized: "Previous \(noun)"), to: index - 1)
            Text("\(index + 1) of \(count)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(index)))
                .animation(reduceMotion ? nil : Motion.change, value: index)
                .accessibilityHidden(true)
            chevron("chevron.right", label: String(localized: "Next \(noun)"), to: index + 1)
        }
        .zoomedFont(.callout)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(noun) \(index + 1) of \(count)")
    }

    private func chevron(_ symbol: String, label: String, to target: Int) -> some View {
        let isEnabled = (0..<count).contains(target)
        return Button {
            select(target)
        } label: {
            Image(systemName: symbol)
                .zoomedFont(size: 10, weight: .semibold)
                .zoomedFrame(width: 20, height: 20)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary))
        .disabled(!isEnabled)
        .barItem()
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A small ring that fills clockwise from the top.
struct ProgressRing: View {
    let fraction: Double
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle()
                .stroke(.quaternary, lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: min(max(fraction, 0), 1))
                .stroke(.secondary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .padding(lineWidth / 2)
        .accessibilityHidden(true)
    }
}

#if DEBUG
private let previewMarkdownPlan = ChatPlan(id: "doc", content: .markdown("""
# Reject empty passwords at login

1. Tighten `isFormValid` in **LoginViewModel** so a password of spaces is rejected.
2. Add `testEmptyPasswordIsInvalid` to `LoginViewModelTests`.
3. Run the login tests.

No public API changes.
""", path: "/Users/me/.claude/plans/login.md"))

private let previewPlans = [
    ChatPlan(id: "steps", content: .entries(ChatPreviewSamples.plan)),
    previewMarkdownPlan,
    ChatPlan(id: "later", content: .entries([
        PlanEntry(content: "Update the changelog", status: .pending),
        PlanEntry(content: "Tag the release", status: .pending),
    ])),
]

@MainActor
private func planPreviews() -> some View {
    VStack(alignment: .leading, spacing: 12) {
        PlanView(plans: [previewMarkdownPlan], activeID: "doc", state: PlanPresentation())
        PlanView(plans: [previewMarkdownPlan], activeID: "doc", state: PlanPresentation(isExpanded: true))
        PlanView(plans: previewPlans, activeID: "steps", state: PlanPresentation())
        PlanView(plans: previewPlans, activeID: "steps", state: PlanPresentation(isExpanded: true, pagedID: "doc"))
    }
    .padding(20)
    .frame(width: 520, alignment: .leading)
    .background(Color(nsColor: .textBackgroundColor))
}

#Preview("Plans") {
    planPreviews()
}

#Preview("Plans, Dark") {
    planPreviews()
        .preferredColorScheme(.dark)
}
#endif
