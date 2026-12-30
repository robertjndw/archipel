import ArchipelCore
import SwiftUI
import UISupport

/// The trailing indicator on a session row.
struct StatusGlyph: View {
    let activity: SessionActivity
    /// Whose activity it is, where one glyph can go from one session to another.
    let subject: UUID?
    /// The counts of what runs in the background are shown next to it, and VoiceOver reads them there.
    let isBesideBadges: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// What the glyph showed last, which tells a session that starts to wait from one that was
    /// already waiting when it came on screen.
    @State private var drawn: Shown
    /// What it showed before that. Kept so that a symbol's transition stays the same while it plays,
    /// after `drawn` has caught up.
    @State private var previous: Shown

    init(activity: SessionActivity, of subject: UUID? = nil, isBesideBadges: Bool = false) {
        self.activity = activity
        self.subject = subject
        self.isBesideBadges = isBesideBadges
        let shown = Shown(subject: subject, status: activity.status, isUnread: activity.unread)
        _drawn = State(initialValue: shown)
        _previous = State(initialValue: shown)
    }

    fileprivate struct Shown: Equatable {
        var subject: UUID?
        var status: SessionStatus
        var isUnread: Bool

        /// The same session, now in another state.
        func isChange(from old: Shown) -> Bool { subject == old.subject && status != old.status }

        /// Whether the same session changed its status or was read.
        func isArrival(from old: Shown) -> Bool { subject == old.subject && self != old }
    }

    private var shown: Shown { Shown(subject: subject, status: activity.status, isUnread: activity.unread) }

    /// False when the glyph only comes back after a hover or switches to another session, since the
    /// status did not change then.
    private var arrives: Bool {
        shown == drawn ? drawn.isArrival(from: previous) : shown.isArrival(from: drawn)
    }

    private var fade: AnyTransition { reduceMotion ? .crossfade : .opacity }

    /// Small, as the row's glow and its pop are about the same moment.
    private var arrival: AnyTransition {
        guard arrives, !reduceMotion else { return fade }
        return .asymmetric(insertion: .scale(scale: 0.5).combined(with: .opacity), removal: .opacity)
    }

    private var checkArrival: AnyTransition {
        guard arrives, !reduceMotion else { return fade }
        return .asymmetric(insertion: AnyTransition(.symbolEffect(.drawOn)), removal: .opacity)
    }

    static let failedSymbol = "exclamationmark.triangle.fill"

    /// Whether the glyph for `activity` is a spinner: the same test that counts a session as
    /// working in the status bar and the menu bar, so a spinner never disagrees with those counts.
    static func showsSpinner(_ activity: SessionActivity) -> Bool {
        activity.showsProgress
    }

    var body: some View {
        Group {
            if activity.isLastKnown {
                // Gray and still: it is news from a while ago, and there is nothing to act on.
                Image(systemName: lastKnownSymbol)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(activity.label)
                    .help(activity.label)
                    .transition(fade)
            } else if Self.showsSpinner(activity) {
                // Past `.starting` and `.working` this is a main turn that ended with background
                // subagents or tasks still running. The result isn't final until they stop, and a
                // checkmark would look done too early.
                let label = if activity.status == .starting || activity.status == .working {
                    String(localized: "Working")
                } else if activity.subagents.count > 0 {
                    String(localized: "Subagents running")
                } else {
                    BackgroundTaskBadge.description(activity.backgroundTasks)
                }
                OrbitIndicator()
                    .controlSize(.small)
                    .accessibilityLabel(isBesideBadges ? SessionStatus.working.label : label)
                    .help(label)
                    .transition(fade)
            } else {
                settled
            }
        }
        .frame(width: 18)
        // Both: another branch above is a new view, and the same one can go on with another session.
        .onAppear(perform: noteShown)
        .onChange(of: shown) { noteShown() }
    }

    private func noteShown() {
        guard drawn != shown else { return }
        previous = drawn
        drawn = shown
    }

    private var description: String { activity.statusDescription ?? "" }

    private var lastKnownSymbol: String {
        switch activity.status {
        case .needsAttention(let reason): reason.symbolName
        default: "circle.dotted"
        }
    }

    @ViewBuilder
    private var settled: some View {
        switch activity.status {
        case .needsAttention(let reason):
            AttentionGlyph(reason: reason, shown: shown, isNew: shown.isChange(from: drawn))
                .accessibilityLabel(activity.status.label)
                .help(activity.status.label)
                .transition(fade)
        case .finished where activity.failedTurn:
            Image(systemName: Self.failedSymbol)
                .foregroundStyle(.red)
                .accessibilityLabel(activity.label)
                .help(activity.lastMessage ?? activity.label)
                .transition(arrival)
        case .finished:
            // The dot is for a result you have not seen yet. Once seen, a quiet check stays until
            // the next prompt, so a done session does not look like one that never ran.
            if activity.unread {
                Circle()
                    .fill(StatusPulse.finished.color)
                    .frame(width: 8, height: 8)
                    .accessibilityLabel(description)
                    .help(description)
                    .transition(arrival)
            } else if activity.completedTurn {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityLabel(description)
                    .help(description)
                    .transition(checkArrival)
            }
        case .exited(let code):
            Image(systemName: code == 0 ? "stop.circle" : Self.failedSymbol)
                .foregroundStyle(code == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.red))
                .accessibilityLabel(description)
                .help(description)
                .transition(code == 0 ? fade : arrival)
        case .notStarted, .starting, .working:
            // Nothing for a session that has not started yet: that is the normal state of most
            // of them, and a glyph on every one of them says nothing. Selecting it starts it.
            // The other two always spin.
            EmptyView()
        }
    }
}

extension AttentionReason {
    var symbolName: String {
        switch self {
        case .permission: "hand.raised.fill"
        case .question: "questionmark.bubble.fill"
        }
    }
}

/// Bounces once when a session starts to wait or waits for something else, which is what draws the
/// eye to a row in a long sidebar without animating forever.
private struct AttentionGlyph: View {
    let reason: AttentionReason
    let shown: StatusGlyph.Shown
    /// The session was doing something else a moment ago.
    let isNew: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// An effect plays when its value changes on a view that is already there, and this one is
    /// usually inserted by the very change it is about.
    @State private var bounces = 0

    var body: some View {
        // One image for both reasons, so going from one to the other keeps the view and its count.
        Image(systemName: reason.symbolName)
            .foregroundStyle(.orange)
            .symbolEffect(.bounce, options: .nonRepeating, value: bounces)
            .onAppear { if isNew { bounce() } }
            .onChange(of: shown) { old, new in if new.isChange(from: old) { bounce() } }
    }

    private func bounce() {
        if !reduceMotion { bounces += 1 }
    }
}

#if DEBUG
private struct StatusGlyphGallery: View {
    private static func lastKnown(_ status: SessionStatus) -> SessionActivity {
        var activity = SessionActivity(status: status)
        activity.isOutOfTouch = true
        return activity
    }

    private static let variants: [(String, SessionActivity)] = [
        ("Not started", SessionActivity(status: .notStarted)),
        ("Starting", SessionActivity(status: .starting)),
        ("Working", SessionActivity(status: .working)),
        ("Last seen working", lastKnown(.working)),
        ("Last seen waiting", lastKnown(.needsAttention(.permission))),
        ("Needs approval", SessionActivity(status: .needsAttention(.permission))),
        ("Question", SessionActivity(status: .needsAttention(.question))),
        ("Finished, unread", SessionActivity(status: .finished, unread: true, completedTurn: true)),
        ("Finished, read", SessionActivity(status: .finished, completedTurn: true)),
        ("Stopped by an error", {
            var activity = SessionActivity(status: .working)
            activity.apply(.turnFailed(message: "API Error: Rate limit reached"), isBeingViewed: false)
            return activity
        }()),
        ("At first prompt", SessionActivity(status: .finished)),
        ("Ended", SessionActivity(status: .exited(code: 0))),
        ("Exited with error", SessionActivity(status: .exited(code: 1))),
    ]

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            ForEach(Self.variants, id: \.0) { label, activity in
                GridRow {
                    Text(label).foregroundStyle(.secondary)
                    StatusGlyph(activity: activity)
                    StatusGlyph(activity: activity)
                        .controlSize(.mini)
                        .scaleEffect(0.85)
                }
            }
        }
        .padding()
    }
}

#Preview("Light") {
    StatusGlyphGallery()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    StatusGlyphGallery()
        .preferredColorScheme(.dark)
}
#endif
