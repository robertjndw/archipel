import Foundation

/// Decides whether a change of a session's or run's status makes its worktree glow and sends a
/// notification. The app does both.
public struct StatusRouter: Equatable, Sendable {
    /// One session's or run's change, and what else is going on.
    public struct Change {
        public var id: UUID
        public var before: SessionActivity
        public var after: SessionActivity
        /// Nil for something no worktree shows any more.
        public var worktree: Worktree?
        /// Of everything in the workspace. The worktree's others count as they are now.
        public var activities: [UUID: SessionActivity]
        /// It is on screen in the active app.
        public var isViewed: Bool
        public var isAppActive: Bool
        /// A background task was stopped, and no further turn will follow.
        public var isOver: Bool

        public init(
            id: UUID, from before: SessionActivity, to after: SessionActivity, in worktree: Worktree?,
            activities: [UUID: SessionActivity], isViewed: Bool, isAppActive: Bool, isOver: Bool = false
        ) {
            self.id = id
            self.before = before
            self.after = after
            self.worktree = worktree
            self.activities = activities
            self.isViewed = isViewed
            self.isAppActive = isAppActive
            self.isOver = isOver
        }
    }

    public struct Effects: Equatable, Sendable {
        /// The glow to play now. One that happens in the background is kept, see `takeAwaitedGlows`.
        public var glow: StatusPulse?
        /// Whether the change is worth a notification. The user's settings come on top.
        public var notifies = false
        /// The buttons of an earlier notification must not answer what comes next.
        public var outdatesNotification = false

        public init(glow: StatusPulse? = nil, notifies: Bool = false, outdatesNotification: Bool = false) {
            self.glow = glow
            self.notifies = notifies
            self.outdatesNotification = outdatesNotification
        }
    }

    /// Glows of changes that happened while the app was in the background. They would play behind another
    /// app where nobody sees them. All of them and not just the most urgent, which may be dealt with
    /// before the user is back.
    private var awaited: [Worktree.ID: Set<StatusPulse>] = [:]
    /// Those whose result has had no glow, because another one in the worktree was still busy.
    private var unglowed: Set<UUID> = []

    public init() {}

    public mutating func route(_ change: Change) -> Effects {
        let before = change.before, after = change.after
        let isNews = after.status != before.status || after.asksSomethingNew(since: before)
        // A chat that goes on from its journal can ask what nobody can answer before its machine is back.
        guard !after.isLastKnown else { return Effects(outdatesNotification: isNews) }

        let siblings = (change.worktree?.attentionIDs ?? []).filter { $0 != change.id }
        let releasesSibling = siblings.contains { unglowed.contains($0) && change.activities[$0]?.completedTurn == true }
        let glow = StatusPulse.kind(
            from: before, to: after, siblings: siblings.lazy.compactMap { change.activities[$0] },
            releasesSibling: releasesSibling, isOver: change.isOver
        )
        // A notification names its session, so unlike the worktree's glow it doesn't wait for the others.
        let own = StatusPulse.kind(from: before, to: after, siblings: [], isOver: change.isOver)
        if glow == .finished {
            unglowed.remove(change.id)
            unglowed.subtract(siblings)
        } else if glow == nil, own == .finished {
            unglowed.insert(change.id)
        }

        if let worktree = change.worktree?.id {
            // Working again before anyone saw the glow. The next result plays its own.
            if after.isUnfinished, !before.isUnfinished { awaited[worktree]?.remove(.finished) }
            if let glow, !change.isAppActive { awaited[worktree, default: []].insert(glow) }
        }

        return Effects(
            glow: change.isAppActive ? glow : nil,
            // Something on screen stays unread, but a banner about what the user is looking at is noise.
            notifies: after.unread && !change.isViewed && (after.status == .finished ? own != nil : isNews),
            outdatesNotification: isNews
        )
    }

    /// The user has seen what `id` had to say, so no later glow has to speak for it.
    public mutating func seen(_ id: UUID) {
        unglowed.remove(id)
    }

    /// The glows that waited for the app to come back, one for each of `worktrees` that still has a
    /// reason to glow: a request may have been answered from its notification since.
    public mutating func takeAwaitedGlows(
        in worktrees: some Sequence<Worktree>, activities: [UUID: SessionActivity]
    ) -> [(worktree: Worktree.ID, glow: StatusPulse)] {
        defer { awaited.removeAll() }
        return worktrees.compactMap { worktree in
            guard let glows = awaited[worktree.id] else { return nil }
            let current = Set(worktree.attentionIDs.compactMap { activities[$0]?.attention.flatMap(StatusPulse.init(announcing:)) })
            return glows.intersection(current).max().map { (worktree.id, $0) }
        }
    }

    public mutating func forget(except worktrees: Set<Worktree.ID>) {
        awaited = awaited.filter { worktrees.contains($0.key) }
    }
}

extension StatusPulse {
    /// The glow a session in this state has played, nil for one that only works.
    fileprivate init?(announcing attention: SessionActivity.Attention) {
        switch attention {
        case .needsUser: self = .needsInput
        case .failed: self = .failed
        case .unread: self = .finished
        case .working: return nil
        }
    }
}
