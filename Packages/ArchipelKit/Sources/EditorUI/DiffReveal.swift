import AppKit

/// Scrolls a diff to the line a review comment is on. The host calls this when it opens a diff from
/// the list of comments.
///
/// Like `EditorReveal`, the request is kept for a while because the diff may not exist yet: its tab
/// opens first and git runs then, on another machine perhaps. An open diff answers through the
/// notification instead.
@MainActor
public enum DiffReveal {
    private static var pending: (id: ReviewComment.ID, deadline: ContinuousClock.Instant)?
    static let requested = Notification.Name("DiffReveal.requested")

    public static func request(_ comment: ReviewComment) {
        pending = (comment.id, .now + .seconds(5))
        NotificationCenter.default.post(name: requested, object: nil)
    }

    /// The comment to show, if it is one of those in the asking diff. Handed out only once.
    static func claim(among comments: [ReviewComment]) -> ReviewComment? {
        guard let pending, let comment = comments.first(where: { $0.id == pending.id }) else { return nil }
        self.pending = nil
        return ContinuousClock.now < pending.deadline ? comment : nil
    }
}
