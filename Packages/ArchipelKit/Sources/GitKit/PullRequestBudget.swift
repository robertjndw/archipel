import Foundation

/// Keeps the lookups nobody asked for from using up GitHub's hourly allowance, which the user's own
/// `gh` and that of every agent draw on as well.
///
/// Each worktree asks for itself, so fifty pushed branches without a pull request would be 3,000 an hour.
/// About twenty with running checks, asked about every 30 seconds, stay under the limit.
struct PullRequestBudget {
    static let window = Duration.seconds(600)
    /// 2,400 an hour, of the usual 5,000.
    static let limit = 400

    private var lookups: [ContinuousClock.Instant] = []

    mutating func record(at now: ContinuousClock.Instant = .now) {
        lookups.removeAll { $0.duration(to: now) >= Self.window }
        lookups.append(now)
    }

    func isSpent(at now: ContinuousClock.Instant = .now) -> Bool {
        lookups.count { $0.duration(to: now) < Self.window } >= Self.limit
    }
}
