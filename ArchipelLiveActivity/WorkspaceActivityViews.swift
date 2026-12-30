import ArchipelCore
import SwiftUI

// Plain SwiftUI, no WidgetKit. Xcode cannot preview a widget extension on the Mac, so there are
// no previews here; the views take plain state and render anywhere SwiftUI does.

extension WorkspaceActivityState.Phase {
    /// Same colors as the sidebar's status glow and the menu bar glyph.
    var tint: Color {
        switch self {
        case .needsYou: .orange
        case .failed: .red
        case .working: .blue
        case .unread: .green
        }
    }

    var symbolName: String {
        switch self {
        case .needsYou: "exclamationmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .working: "ellipsis.circle.fill"
        case .unread: "checkmark.circle.fill"
        }
    }
}

extension WorkspaceActivityState {
    var headline: String {
        switch phase {
        case .needsYou: needsYou == 1 ? String(localized: "Waiting for you") : String(localized: "\(needsYou) waiting for you")
        case .failed: failed == 1 ? String(localized: "Stopped by an error") : String(localized: "\(failed) stopped by errors")
        case .working: working == 1 ? String(localized: "Agent working") : String(localized: "\(working) agents working")
        case .unread: unread == 1 ? String(localized: "Finished") : String(localized: "\(unread) finished")
        }
    }

    /// What else is going on besides the headline, or nil when that is all.
    var subline: String? {
        var parts: [String] = []
        if phase != .needsYou, needsYou > 0 { parts.append(String(localized: "\(needsYou) waiting")) }
        if phase != .failed, failed > 0 { parts.append(String(localized: "\(failed) stopped by an error")) }
        if phase != .working, working > 0 { parts.append(String(localized: "\(working) working")) }
        if phase != .unread, unread > 0 { parts.append(String(localized: "\(unread) finished")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// How many sessions are left out when `count` are listed.
    func unlistedCount(listing count: Int) -> Int {
        max(0, needsYou + failed + working + unread - count)
    }
}

extension WorkspaceActivityState.Entry {
    /// The subtitle without the agent's name.
    var location: String {
        subtitle.components(separatedBy: " · ").dropFirst().joined(separator: " · ")
    }
}

/// The app's islands, without a container, in the color of what is going on.
struct ActivityGlyph: View {
    let phase: WorkspaceActivityState.Phase
    /// Defaults to the color of the phase.
    var color: Color?

    var body: some View {
        // On macOS 27.3 the menu bar leaves a compact or minimal view blank unless it holds a
        // built-in symbol or text: a custom symbol, a picture or a shape alone never shows, though
        // each draws once something built-in is there. So the islands lie on a built-in symbol that
        // is all but invisible, which also gives them the size and baseline of the symbols beside
        // them. Fully clear does not count.
        Image(systemName: "circle.fill")
            .opacity(0.02)
            .overlay {
                Image("archipel.islands")
                    .foregroundStyle(color ?? phase.tint)
            }
            .accessibilityHidden(true)
    }
}

/// A filled circle in the phase's color with its mark knocked out dark, like the count badge.
struct ActivityStatusSymbol: View {
    let phase: WorkspaceActivityState.Phase

    var body: some View {
        Image(systemName: phase.symbolName)
            .symbolRenderingMode(.palette)
            .foregroundStyle(.black.opacity(0.85), phase.tint)
            .contentTransition(.symbolEffect(.replace))
    }
}

/// How many are waiting, as the system's numeral-in-a-circle, so a change of number is a symbol
/// replacing a symbol and animates like one.
struct ActivityCountBadge: View {
    let count: Int
    let tint: Color

    var body: some View {
        Group {
            if (0...50).contains(count) {
                Image(systemName: "\(count).circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.black.opacity(0.85), tint)
                    .contentTransition(.symbolEffect(.replace))
            } else {
                Text(count, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(tint)
                    .contentTransition(.numericText(value: Double(count)))
            }
        }
    }
}

struct ActivityCompactLeading: View {
    let state: WorkspaceActivityState

    var body: some View {
        ActivityGlyph(phase: state.phase)
            .font(.system(size: 16, weight: .semibold))
    }
}

struct ActivityCompactTrailing: View {
    let state: WorkspaceActivityState

    var body: some View {
        Group {
            switch state.phase {
            case .needsYou:
                ActivityCountBadge(count: state.needsYou, tint: state.phase.tint)
            case .working:
                // Plain, so it can't be mistaken for the filled badge that counts waiting sessions.
                Text(state.working, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(state.phase.tint)
                    .contentTransition(.numericText(value: Double(state.working)))
            case .failed, .unread:
                ActivityStatusSymbol(phase: state.phase)
            }
        }
        .font(.system(size: 13, weight: .semibold, design: .rounded))
        .accessibilityHidden(true)
    }
}

/// Room for one thing only: the number waiting when someone is, else the islands.
struct ActivityMinimal: View {
    let state: WorkspaceActivityState

    var body: some View {
        Group {
            if state.phase == .needsYou {
                ActivityCountBadge(count: state.needsYou, tint: state.phase.tint)
                    .font(.system(size: 14, weight: .semibold, design: .rounded))
            } else {
                ActivityGlyph(phase: state.phase)
                    .font(.system(size: 16, weight: .semibold))
            }
        }
        .accessibilityLabel("Archipel, \(state.accessibilityLabel)")
    }
}

/// Sizes for the banner and the expanded panel. macOS draws the banner at 80%, so these are iOS
/// sizes: the macOS caption style ends up at 8 points there, too small to read on a 1x display.
enum ActivityMetrics {
    static let title = Font.system(size: 17, weight: .semibold)
    static let text = Font.system(size: 15)
    static let emblem: CGFloat = 44
    static let spacing: CGFloat = 12
    /// The widest the system allows. Without it the banner's width changes with every title.
    static let bannerWidth: CGFloat = 408
}

/// White islands on a circle in the color of the phase.
struct ActivityEmblem: View {
    let phase: WorkspaceActivityState.Phase

    var body: some View {
        ActivityGlyph(phase: phase, color: .white)
            .font(.system(size: 25, weight: .semibold))
            .frame(width: ActivityMetrics.emblem, height: ActivityMetrics.emblem)
            .background(phase.tint.gradient, in: .circle)
    }
}

/// The emblem next to a title and its details.
struct ActivityLead<Details: View>: View {
    let phase: WorkspaceActivityState.Phase
    let title: String
    /// Sessions that are counted but not listed.
    var hiddenCount = 0
    @ViewBuilder let details: Details

    var body: some View {
        HStack(spacing: ActivityMetrics.spacing) {
            ActivityEmblem(phase: phase)
            VStack(alignment: .leading, spacing: 1) {
                if hiddenCount > 0 {
                    ActivityTrailingNote {
                        titleText
                    } note: {
                        Text("\(hiddenCount) more")
                            .contentTransition(.numericText(value: Double(hiddenCount)))
                    }
                } else {
                    titleText
                }
                details
            }
            .font(ActivityMetrics.text)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(.rect)
    }

    private var titleText: some View {
        Text(title)
            .font(ActivityMetrics.title)
            // Said outright: inside a link, text would otherwise take the accent color.
            .foregroundStyle(.primary)
            .lineLimit(1)
            .contentTransition(.numericText())
    }
}

/// A title with a trailing note. The note is dropped if the title would be truncated.
struct ActivityTrailingNote<Title: View, Note: View>: View {
    @ViewBuilder let title: Title
    @ViewBuilder let note: Note

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                title
                Spacer(minLength: 12)
                note
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            title
        }
    }
}

/// Proposes at most `height`, so text with a minimum scale factor shrinks to fit. A frame with a
/// maximum height would always take up all of it.
struct ActivityHeightLimit: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: proposal.width, height: height)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: height))
    }
}

/// One session: the first one with its message, the others as a single line.
struct ActivityEntryRow: View {
    let entry: WorkspaceActivityState.Entry
    var isLead = false
    var message: String?
    /// Allow and Deny are below, so the message must never be truncated.
    var isAnswerable = false
    var hiddenCount = 0

    var body: some View {
        if isLead {
            ActivityLead(phase: entry.phase, title: entry.title, hiddenCount: hiddenCount) {
                // The buttons already say it, and for a run the detail can be the message itself.
                if let message, !isAnswerable, message != entry.detail {
                    status.lineLimit(1)
                }
                if let message, isAnswerable {
                    // Three lines at full size, or four smaller ones for text with wide letters.
                    ActivityHeightLimit(height: 56) {
                        Text(message)
                            .foregroundStyle(.secondary)
                            .minimumScaleFactor(0.65)
                    }
                } else if let message {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    // Drops the agent's name if the line gets too long.
                    ViewThatFits(in: .horizontal) {
                        statusLine(entry.subtitle)
                        statusLine(entry.location)
                            // So the branch stays visible.
                            .truncationMode(.middle)
                    }
                }
            }
        } else {
            HStack(spacing: ActivityMetrics.spacing) {
                Circle()
                    .fill(entry.phase.tint)
                    .frame(width: 9, height: 9)
                    .frame(width: ActivityMetrics.emblem)
                ActivityTrailingNote {
                    Text(entry.title)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                } note: {
                    Text(entry.detail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(ActivityMetrics.text)
            .contentShape(.rect)
            // VoiceOver can't read the dot, and the detail may have been dropped.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(entry.title), \(entry.detail)")
        }
    }

    private func statusLine(_ place: String) -> some View {
        Text("\(status) \(Text("· \(place)").foregroundStyle(.secondary))")
            .lineLimit(1)
    }

    private var status: Text {
        Text(entry.detail).foregroundStyle(entry.phase.tint)
    }
}

/// The label of Allow and Deny. Capsules like the app's action buttons; only Allow is filled with
/// color, so the panel keeps one point of emphasis.
struct ActivityAnswerLabel: View {
    let allows: Bool

    var body: some View {
        Text(allows ? "Allow" : "Deny")
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(allows ? AnyShapeStyle(.black.opacity(0.85)) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .background(allows ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.primary.opacity(0.16)), in: .capsule)
            .contentShape(.capsule)
    }
}

/// The content of both the banner and the expanded panel. macOS cuts it off at 160 points, which
/// limits how much is listed.
/// `row` and `answer` wrap what they are given in whatever makes it clickable, which is the part
/// that needs WidgetKit and App Intents.
struct ActivityPanel<Row: View, Answer: View>: View {
    let state: WorkspaceActivityState
    @ViewBuilder let row: (WorkspaceActivityState.Entry, ActivityEntryRow) -> Row
    @ViewBuilder let answer: (WorkspaceActivityState.Answerable, Bool, ActivityAnswerLabel) -> Answer

    var body: some View {
        VStack(alignment: .leading, spacing: ActivityMetrics.spacing) {
            if let lead = state.entries.first {
                row(lead, ActivityEntryRow(
                    entry: lead, isLead: true, message: state.message,
                    isAnswerable: state.answerable != nil, hiddenCount: state.unlistedCount(listing: 1 + others.count)
                ))
                // Another session is another row. Without this its title would roll in letter by
                // letter, as if the old one had been renamed.
                .id(lead.id)
                .transition(.blurReplace)
                if let answerable = state.answerable {
                    HStack(spacing: 8) {
                        answer(answerable, false, ActivityAnswerLabel(allows: false))
                        answer(answerable, true, ActivityAnswerLabel(allows: true))
                    }
                    .transition(.blurReplace)
                }
                if !others.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(others) { entry in
                            row(entry, ActivityEntryRow(entry: entry))
                                .transition(.blurReplace)
                        }
                    }
                }
            } else {
                ActivityLead(phase: state.phase, title: state.headline) {
                    if let subline = state.subline {
                        Text(subline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    /// With buttons there is no room for other sessions, with a message there is room for one.
    private var others: ArraySlice<WorkspaceActivityState.Entry> {
        let room = state.answerable != nil ? 0 : state.message != nil ? 1 : 2
        return state.entries.dropFirst().prefix(room)
    }
}

/// The panel macOS drops below the menu bar: for an alert, and when a full menu bar has tucked the
/// activity away. No `ViewThatFits`: the system sizes the banner to its content but then offers
/// slightly less, and the largest choice never fits.
struct ActivityBanner<Row: View, Answer: View>: View {
    let state: WorkspaceActivityState
    @ViewBuilder let row: (WorkspaceActivityState.Entry, ActivityEntryRow) -> Row
    @ViewBuilder let answer: (WorkspaceActivityState.Answerable, Bool, ActivityAnswerLabel) -> Answer

    var body: some View {
        ActivityPanel(state: state, row: row, answer: answer)
            .padding(16)
            .frame(idealWidth: ActivityMetrics.bannerWidth, maxWidth: .infinity)
    }
}
