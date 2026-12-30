import Foundation

extension SessionActivity {
    /// What a session has to say wherever sessions are summed up, ranked or filtered: counts,
    /// badges, the "Needs Me" list, the jump to the next session, the menu bar. Each session is
    /// exactly one of these or none, so no two of those places can disagree about it.
    /// Declared most pressing first.
    public enum Attention: Comparable, Sendable {
        /// Blocked on an answer.
        case needsUser
        /// The last turn failed, or the process crashed, and the user hasn't looked yet.
        case failed
        /// Starting up, in the middle of a turn, or waiting on what it left running in the background.
        case working
        /// Something the user has not looked at: a finished turn, a clean exit, a bell. Only once the
        /// session is no longer working, the way a result's glow waits for the worktree to settle.
        case unread
    }

    /// Nil as well for a session that was last seen at work or waiting on a machine that is away.
    public var attention: Attention? {
        if isLastKnown { return nil }
        if needsUser { return .needsUser }
        if hasFailed, unread { return .failed }
        if showsProgress { return .working }
        if unread { return .unread }
        return nil
    }

    /// The process ended in an error, or the last turn did if it still runs.
    public var hasFailed: Bool {
        if case .exited(let code) = status { return code != 0 }
        return failedTurn
    }

    /// What the jump to the next session lands on and the "Needs Me" filter lists. Only the jump
    /// ranks them.
    public var needsMe: Bool {
        attention == .needsUser || attention == .failed || attention == .unread
    }
}

/// How many sessions are in each state of `SessionActivity.Attention`. A session is counted once.
public struct AttentionSummary: Equatable, Sendable {
    public var needsAttention: Int
    public var failed: Int
    public var unread: Int
    /// Not attention as such, but what tells the user that something is still going on in a place
    /// they are not looking at.
    public var working: Int

    public init(needsAttention: Int = 0, failed: Int = 0, unread: Int = 0, working: Int = 0) {
        self.needsAttention = needsAttention
        self.failed = failed
        self.unread = unread
        self.working = working
    }

    public static let zero = AttentionSummary()

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(
            needsAttention: lhs.needsAttention + rhs.needsAttention,
            failed: lhs.failed + rhs.failed,
            unread: lhs.unread + rhs.unread,
            working: lhs.working + rhs.working
        )
    }

    /// The single strongest signal, for places with room for one indicator. Ranked like
    /// `SessionActivity.Attention`, so a group shows what its most pressing session shows.
    public var dominant: Signal? {
        if needsAttention > 0 { return .needsAttention(needsAttention) }
        if failed > 0 { return .failed }
        if working > 0 { return .working }
        if unread > 0 { return .unread }
        return nil
    }

    public enum Signal: Equatable, Sendable {
        case needsAttention(Int)
        case failed
        case unread
        case working
    }

    /// The kind of session `nextSessionNeedingAttention` lands on, nil when there is none to go to.
    public var next: SessionActivity.Attention? {
        if needsAttention > 0 { return .needsUser }
        if failed > 0 { return .failed }
        return unread > 0 ? .unread : nil
    }

    /// The number on the Dock icon: only what is blocked until the user answers.
    public var dockBadge: Int { needsAttention }

    /// For VoiceOver; empty when there is nothing to report.
    public var accessibilityDescription: String {
        var parts: [String] = []
        if needsAttention > 0 { parts.append(String(localized: "\(needsAttention) waiting for you")) }
        if failed > 0 { parts.append(String(localized: "\(failed) stopped by an error")) }
        if unread > 0 { parts.append(String(localized: "\(unread) finished")) }
        if working > 0 { parts.append(working == 1 ? String(localized: "1 agent working") : String(localized: "\(working) agents working")) }
        return parts.joined(separator: ", ")
    }
}

public func attentionSummary(of sessions: [Session], activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    attentionSummary(of: sessions.map(\.id), activities: activities)
}

/// Sums up anything that has a status under its id: sessions, and orchestrator runs, which report
/// through the same activities so that every count and badge includes them without knowing.
public func attentionSummary(of ids: [UUID], activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    ids.reduce(.zero) { total, id in
        switch activities[id]?.attention {
        case .needsUser: total + AttentionSummary(needsAttention: 1)
        case .failed: total + AttentionSummary(failed: 1)
        case .working: total + AttentionSummary(working: 1)
        case .unread: total + AttentionSummary(unread: 1)
        case nil: total
        }
    }
}

public func attentionSummary(of worktree: Worktree, activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    attentionSummary(of: worktree.attentionIDs, activities: activities)
}

public func attentionSummary(of project: Project, activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    project.worktrees.reduce(.zero) { $0 + attentionSummary(of: $1, activities: activities) }
}

public func attentionSummary(of island: Island, activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    island.projects.reduce(.zero) { $0 + attentionSummary(of: $1, activities: activities) }
}

public func attentionSummary(of workspace: Workspace, activities: [Session.ID: SessionActivity]) -> AttentionSummary {
    workspace.islands.reduce(.zero) { $0 + attentionSummary(of: $1, activities: activities) }
}

/// The session that stands for a group of them where there is room for one, such as a worktree's
/// row: the most pressing one, the first of those in the order given. Without any it is one that was
/// at work when its machine was lost, so that the row still says so.
public func mostPressingSession(of sessions: [Session], activities: [Session.ID: SessionActivity]) -> Session.ID? {
    mostPressing(of: sessions.map(\.id), activities: activities)
}

/// The same choice among ids of any kind, so a worktree's row can stand for a run as it does for
/// a session. Pass `Worktree.attentionIDs`.
public func mostPressing(of ids: [UUID], activities: [Session.ID: SessionActivity]) -> UUID? {
    var best: (id: UUID, attention: SessionActivity.Attention)?
    for id in ids {
        guard let attention = activities[id]?.attention else { continue }
        if best.map({ attention < $0.attention }) ?? true { best = (id, attention) }
    }
    return best?.id ?? ids.first { activities[$0]?.isLastKnown == true }
}

/// Whose state a worktree's row shows. An only session has no row of its own, so the worktree's keeps
/// showing how its last turn ended after it was read.
public func rowSubject(of ids: [UUID], activities: [Session.ID: SessionActivity]) -> UUID? {
    if let id = mostPressing(of: ids, activities: activities) { return id }
    guard ids.count == 1, activities[ids[0]]?.statusDescription != nil else { return nil }
    return ids[0]
}

/// Walks sessions and runs in sidebar order starting after `current`, wrapping around (and ending
/// on `current` itself). Sessions waiting on the user come first, then failed ones, then unread
/// ones. The id may name a run: resolve it with `Workspace.session(id:)` first and `tab(showingRun:)` second.
public func nextSessionNeedingAttention(
    after current: Session.ID?,
    in workspace: Workspace,
    activities: [Session.ID: SessionActivity],
    leavingOtherWindowsOf window: WindowPlace.ID? = nil
) -> Session.ID? {
    let ids = workspace.allWorktrees.filter { worktree in
        guard let window, let holder = workspace.window(holding: worktree.id) else { return true }
        return holder.id == window
    }.flatMap(\.attentionIDs)
    let start = current.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
    let ordered = ids[start...] + ids[..<start]

    if let hit = ordered.first(where: { activities[$0]?.attention == .needsUser }) { return hit }
    if let hit = ordered.first(where: { activities[$0]?.attention == .failed }) { return hit }
    return ordered.first { activities[$0]?.attention == .unread }
}

/// The worktrees holding a session that the jump to the next session could land on, in any island.
public func worktreesNeedingAttention(in workspace: Workspace, activities: [Session.ID: SessionActivity]) -> Set<Worktree.ID> {
    Set(workspace.allWorktrees.filter { worktree in
        worktree.attentionIDs.contains { activities[$0]?.needsMe == true }
    }.map(\.id))
}

/// The worktree the "Needs Me" list keeps listed while it is selected, after the window's selection
/// went from `old` to `new`. One that needs the user, or that the user went to, stays although
/// opening it dealt with its request. One that was open all along, or that the window only landed
/// on because the worktree it showed is gone, was never asked for.
public func needsMePin(
    after pin: Worktree.ID?, movingFrom old: Worktree.ID?, to new: Worktree.ID?,
    in workspace: Workspace, activities: [Session.ID: SessionActivity]
) -> Worktree.ID? {
    if let new, worktreesNeedingAttention(in: workspace, activities: activities).contains(new) { return new }
    if new == old { return pin }
    if let old, workspace.worktree(id: old) == nil { return nil }
    return new
}
