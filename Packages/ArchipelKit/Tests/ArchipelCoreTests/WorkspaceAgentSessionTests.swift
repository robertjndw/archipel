import Foundation
import Testing
@testable import ArchipelCore

struct WorkspaceAgentSessionTests {
    private func session(_ title: String, agent: AgentKind = .claude, conversation: String?) -> Session {
        Session(title: title, agent: agent, agentSessionID: conversation, interface: .acp)
    }

    private func fixture() -> (ws: Workspace, main: Worktree, other: Worktree) {
        var ws = Workspace()
        let p = Project(name: "p", folderURL: URL(fileURLWithPath: "/tmp/p"))
        ws.addProject(p, to: ws.islands[0].id)
        let main = makeWorktree("p", isMain: true), other = makeWorktree("p-feat", branch: "feat")
        ws.addWorktree(main, to: p.id)
        ws.addWorktree(other, to: p.id)
        return (ws, main, other)
    }

    @Test func findsTheSessionHoldingTheConversation() {
        var (ws, main, _) = fixture()
        let blank = session("Claude Code", conversation: nil)
        let holder = session("Claude Code 2", conversation: "abc")
        ws.addSession(blank, to: main.id)
        ws.addSession(holder, to: main.id)

        #expect(ws.session(agent: .claude, agentSessionID: "abc")?.id == holder.id)
        #expect(ws.session(agent: .claude, agentSessionID: "missing") == nil)
        #expect(ws.session(agent: .claude, agentSessionID: "") == nil)
    }

    @Test func anotherAgentsConversationIsNotAMatch() {
        var (ws, main, _) = fixture()
        ws.addSession(session("Codex", agent: .codex, conversation: "abc"), to: main.id)
        #expect(ws.session(agent: .claude, agentSessionID: "abc") == nil)
        #expect(ws.session(agent: .codex, agentSessionID: "abc") != nil)
    }

    @Test func aTerminalResumingTheConversationCounts() {
        var (ws, main, _) = fixture()
        let terminal = Session(title: "Claude Code", agent: .claude, agentSessionID: "abc", interface: .terminal)
        ws.addSession(terminal, to: main.id)
        #expect(ws.session(agent: .claude, agentSessionID: "abc")?.id == terminal.id)
    }

    @Test func theAskingWorktreeWinsOverAnEarlierOne() {
        var (ws, main, other) = fixture()
        let first = session("Claude Code", conversation: "abc")
        let near = session("Claude Code", conversation: "abc")
        ws.addSession(first, to: main.id)
        ws.addSession(near, to: other.id)

        #expect(ws.session(agent: .claude, agentSessionID: "abc")?.id == first.id)
        #expect(ws.session(agent: .claude, agentSessionID: "abc", preferring: other.id)?.id == near.id)
        // A worktree without a match falls back to the sidebar's order.
        #expect(ws.session(agent: .claude, agentSessionID: "abc", preferring: UUID())?.id == first.id)
    }
}
