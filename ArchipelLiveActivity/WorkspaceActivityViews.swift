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

    /// Sessions the counts include but the list has no room for.
    var hiddenEntryCount: Int {
        entries.isEmpty ? 0 : max(0, needsYou + failed + working + unread - entries.count)
    }
}

/// The app's islands, without a container, in the color of what is going on.
struct ActivityGlyph: View {
    let phase: WorkspaceActivityState.Phase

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
                    .foregroundStyle(phase.tint)
            }
            .accessibilityHidden(true)
    }
}

/// Time since work began. The system counts it up by itself, so it stays live between updates.
struct ActivityTimer: View {
    let since: Date
    var now = Date.now

    var body: some View {
        // A timer text asks for all the width it could ever need and then jumps as digits change.
        // A hidden template of the final width holds its place instead.
        Text(verbatim: Self.template(for: now.timeIntervalSince(since)))
            .hidden()
            .overlay(alignment: .trailing) {
                Text(timerInterval: since...Date.distantFuture, countsDown: false)
                    .multilineTextAlignment(.trailing)
                    .minimumScaleFactor(0.8)
            }
            .monospacedDigit()
            .lineLimit(1)
    }

    /// As wide as the timer gets before the next update is likely: a view drawn at nine minutes
    /// is still on screen at ten.
    private static func template(for elapsed: TimeInterval) -> String {
        switch elapsed {
        case ..<300: "0:00"
        case ..<3300: "00:00"
        default: "0:00:00"
        }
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
                if let since = state.workingSince {
                    ActivityTimer(since: since)
                        .foregroundStyle(state.phase.tint)
                } else {
                    ActivityStatusSymbol(phase: state.phase)
                }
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

struct ActivityHeader: View {
    let state: WorkspaceActivityState

    var body: some View {
        HStack(spacing: 10) {
            ActivityGlyph(phase: state.phase)
                .font(.title2)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.headline)
                    .font(.headline)
                    .contentTransition(.numericText())
                if let subline = state.subline {
                    Text(subline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            if let since = state.workingSince {
                ActivityTimer(since: since)
                    .font(.system(.callout, design: .rounded).weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Working for")
            }
        }
    }
}

struct ActivityEntryRow: View {
    let entry: WorkspaceActivityState.Entry

    var body: some View {
        HStack(spacing: 10) {
            ActivityStatusSymbol(phase: entry.phase)
                .font(.title3)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.callout.weight(.medium))
                    // Said outright: inside a link, text would otherwise take the accent color.
                    .foregroundStyle(.primary)
                Text(entry.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            // The symbol already says working or finished. Only what is being asked adds something.
            if entry.phase == .needsYou {
                Text(entry.detail)
                    .font(.caption)
                    .foregroundStyle(entry.phase.tint)
                    .lineLimit(1)
                    .layoutPriority(-1)
            }
        }
        .contentShape(.rect)
    }
}

/// The label of Allow and Deny. Capsules like the app's action buttons; only Allow is filled with
/// color, so the panel keeps one point of emphasis.
struct ActivityAnswerLabel: View {
    let allows: Bool

    var body: some View {
        Text(allows ? "Allow" : "Deny")
            .font(.callout.weight(.semibold))
            .foregroundStyle(allows ? AnyShapeStyle(.black.opacity(0.85)) : AnyShapeStyle(.primary))
            .frame(maxWidth: .infinity)
            .frame(height: 30)
            .background(allows ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.white.opacity(0.16)), in: .capsule)
            .contentShape(.capsule)
    }
}

/// Everything below the header: the most pressing sessions and, for the one on top, its answer.
/// `row` and `answer` wrap what they are given in whatever makes it clickable, which is the part
/// that needs WidgetKit and App Intents.
struct ActivityEntryList<Row: View, Answer: View>: View {
    let state: WorkspaceActivityState
    @ViewBuilder let row: (WorkspaceActivityState.Entry, ActivityEntryRow) -> Row
    @ViewBuilder let answer: (WorkspaceActivityState.Answerable, Bool, ActivityAnswerLabel) -> Answer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(state.entries) { entry in
                row(entry, ActivityEntryRow(entry: entry))
                    .transition(.blurReplace)
                if let answerable = state.answerable, answerable.sessionID == entry.id {
                    HStack(spacing: 8) {
                        answer(answerable, false, ActivityAnswerLabel(allows: false))
                        answer(answerable, true, ActivityAnswerLabel(allows: true))
                    }
                    .padding(.leading, 32)
                    .padding(.bottom, 2)
                    .transition(.blurReplace)
                }
            }
            if state.hiddenEntryCount > 0 {
                Text("\(state.hiddenEntryCount) more in Archipel")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 32)
                    .contentTransition(.numericText())
            }
        }
    }
}

/// What the system shows as a banner under the menu bar. One line: it is 48 points high.
struct ActivityBanner: View {
    let state: WorkspaceActivityState

    var body: some View {
        HStack(spacing: 10) {
            ActivityGlyph(phase: state.phase)
                .font(.title3)
            Text(state.entries.first?.title ?? state.headline)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(state.entries.first?.detail ?? state.subline ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
    }
}
