import Foundation

extension Workspace {
    /// The session of `agent` that holds the agent's conversation `agentSessionID`, in sidebar
    /// order. A match in `worktreeID` wins over one elsewhere, since that is the tab the user is
    /// closest to.
    ///
    /// Any interface counts: a terminal resuming the conversation works on the same files as a
    /// chat would, and two agents must never work on one conversation at once.
    public func session(agent: AgentKind, agentSessionID: String, preferring worktreeID: Worktree.ID? = nil) -> Session? {
        guard !agentSessionID.isEmpty else { return nil }
        func holds(_ session: Session) -> Bool {
            session.agent == agent && session.agentSessionID == agentSessionID
        }
        if let worktreeID, let match = worktree(id: worktreeID)?.sessions.first(where: holds) { return match }
        return allSessions.first(where: holds)
    }

    /// The worktree without the sessions whose conversation another tab has taken up since it went.
    /// That tab stays, as it is the one the user works in.
    func withoutHeldConversations(_ worktree: Worktree) -> Worktree {
        var result = worktree
        for session in worktree.sessions {
            guard let conversation = session.agentSessionID, self.session(agent: session.agent, agentSessionID: conversation) != nil else { continue }
            if let tab = result.panes.lazy.flatMap(\.tabs).first(where: { $0.content == .session(session.id) }) { result.removeTab(id: tab.id) }
            result.sessions.removeAll { $0.id == session.id }
        }
        return result
    }
}
