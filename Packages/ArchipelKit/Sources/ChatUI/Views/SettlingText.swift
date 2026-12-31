import SwiftUI

/// Holds back words that change too fast to read, such as the step a subagent is on.
///
/// Text is shown once it hasn't changed for `settleTime`. Some agents never pause that long, and their
/// line would keep showing a step from minutes ago, so the wait is capped at `longestWait`.
struct SettlingText: Equatable {
    static let settleTime: Duration = .milliseconds(350)
    static let longestWait: Duration = .seconds(1)

    private var waitingSince: ContinuousClock.Instant?

    /// How long to wait before showing the new text. Call it on every change.
    mutating func wait(at now: ContinuousClock.Instant = .now) -> Duration {
        let since = waitingSince ?? now
        waitingSince = since
        return max(.zero, min(Self.settleTime, Self.longestWait - since.duration(to: now)))
    }

    /// Call when the current text is shown.
    mutating func settle() { waitingSince = nil }
}
