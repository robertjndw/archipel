import Foundation

/// The last fetch the app made in a repository by itself, and when the next one is due.
///
/// A failed one is tried again soon: after waking, the first often runs before the network is back,
/// and the behind counts would stay old for a whole interval. A remote that can't be reached at all,
/// or wants a password, backs off to the interval.
public struct FetchAttempt: Equatable, Sendable {
    /// One network call per repository. Five minutes keeps the behind counts reasonably fresh without
    /// fetching all the time.
    public static let interval = Duration.seconds(300)
    static let firstRetry = Duration.seconds(30)

    public private(set) var endedAt: ContinuousClock.Instant?
    /// Fetches in a row that failed.
    public private(set) var failures = 0

    public init() {}

    public mutating func ended(successfully: Bool, at time: ContinuousClock.Instant = .now) {
        endedAt = time
        failures = successfully ? 0 : failures + 1
    }

    /// How long after the last one the next is due.
    var wait: Duration {
        guard failures > 0 else { return Self.interval }
        return min(Self.interval, Self.firstRetry * (1 << min(failures - 1, 8)))
    }

    public func isDue(at time: ContinuousClock.Instant = .now) -> Bool {
        endedAt.map { $0.duration(to: time) >= wait } ?? true
    }
}
