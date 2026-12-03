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
}
