import ControlKit
import Foundation
import Testing

private let mainID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
private let otherID = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
private let sessionID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")!

private let main = ControlResult.WorktreeInfo(id: mainID, project: "Archipel", path: "/code/archipel", branch: "main", isMain: true, sessions: 2, changes: 3)
private let other = ControlResult.WorktreeInfo(id: otherID, project: "Archipel", path: "/wt/fix-login", branch: "fix/login", isMain: false, sessions: 0, changes: nil)

@Suite struct CommandOutputTests {
    @Test func worktreeListGolden() {
        let text = CommandOutput.text(for: ControlResult(worktrees: [main, other]))
        #expect(text == """
        \u{20}  BRANCH     SESSIONS  CHANGES  PATH
        *  main       2         3        /code/archipel
        \u{20}  fix/login  0         -        /wt/fix-login
        """)
    }

    @Test func worktreeListShowsProjectOnlyWhenThereAreSeveral() {
        var elsewhere = other
        elsewhere.project = "Other"
        let text = CommandOutput.text(for: ControlResult(worktrees: [main, elsewhere]))
        #expect(text.contains("PROJECT"))
        #expect(!CommandOutput.text(for: ControlResult(worktrees: [main, other])).contains("PROJECT"))
    }

    @Test func emptyLists() {
        #expect(CommandOutput.text(for: ControlResult(worktrees: [])) == "No worktrees.")
        #expect(CommandOutput.text(for: ControlResult(sessions: [])) == "No sessions.")
    }

    @Test func sessionListGolden() {
        let sessions = [
            ControlResult.SessionInfo(id: sessionID, title: "Fix login", agent: "claude", worktree: otherID, worktreePath: "/wt/fix-login", state: .needsInput),
            ControlResult.SessionInfo(id: mainID, title: "Shell", agent: "shell", worktree: mainID, worktreePath: "/code/archipel", state: .idle),
        ]
        #expect(CommandOutput.text(for: ControlResult(sessions: sessions)) == """
        STATE        AGENT   TITLE      PATH
        needs-input  claude  Fix login  /wt/fix-login
        idle         shell   Shell      /code/archipel
        """)
    }

    @Test func createdWorktreeGolden() {
        #expect(CommandOutput.text(for: ControlResult(worktree: other)) == """
        Created worktree
          path    /wt/fix-login
          branch  fix/login
          id      22222222-2222-2222-2222-222222222222
        """)
    }

    @Test func createdWorktreeWithAgent() {
        let session = ControlResult.SessionInfo(id: sessionID, title: "Fix login", agent: "claude", worktree: otherID, worktreePath: "/wt/fix-login", state: .starting)
        let text = CommandOutput.text(for: ControlResult(worktree: other, session: session))
        #expect(text.hasSuffix("""
        Started claude session "Fix login" (starting)
          path  /wt/fix-login
          id    33333333-3333-3333-3333-333333333333
        """))
    }

    @Test func whatIsOnAnotherMachineSaysSo() {
        var remote = other
        remote.path = "/home/me/repo"
        remote.machine = "Mac\u{1B} Studio"
        #expect(CommandOutput.text(for: ControlResult(worktrees: [main, remote])).contains("/code/archipel\n   fix/login  0         -        /home/me/repo (on Mac? Studio)"))
        #expect(CommandOutput.text(for: ControlResult(worktree: remote)).contains("path    /home/me/repo (on Mac? Studio)\n"))
        let session = ControlResult.SessionInfo(id: sessionID, title: "", agent: "claude", worktree: otherID, worktreePath: "/home/me/repo", machine: "studio", state: .idle)
        #expect(CommandOutput.text(for: ControlResult(sessions: [session])).hasSuffix("/home/me/repo (on studio)"))
        #expect(CommandOutput.text(for: ControlResult(session: session)).contains("/home/me/repo (on studio)\n"))
        #expect(CommandOutput.text(for: ControlResult(removed: .init(path: "/home/me/repo", machine: "studio", branch: nil, branchDeleted: false))) == "Removed worktree /home/me/repo (on studio)")
        #expect(CommandOutput.json(session).contains(#""machine" : "studio""#))
        // Scripts from before see what they always saw.
        #expect(!CommandOutput.json(main).contains("machine"))
    }

    @Test func removedAndOpened() {
        #expect(CommandOutput.text(for: ControlResult(removed: .init(path: "/wt/x", branch: "x", branchDeleted: true)))
            == "Removed worktree /wt/x\nDeleted branch x")
        #expect(CommandOutput.text(for: ControlResult(removed: .init(path: "/wt/x", branch: "x", branchDeleted: false)))
            == "Removed worktree /wt/x\nKept branch x")
        #expect(CommandOutput.text(for: ControlResult(removed: .init(path: "/wt/x", branch: nil, branchDeleted: false)))
            == "Removed worktree /wt/x")
        #expect(CommandOutput.text(for: ControlResult(opened: "/a/b.swift")) == "Opened /a/b.swift")
    }

    @Test func statusGolden() {
        let status = ControlResult.Status(
            appVersion: "1.4.0", project: "Archipel", worktree: main, workingSessions: 2, waitingSessions: 1,
            agents: [.init(id: "claude", name: "Claude Code", isDefault: true, presets: ["fast", "deep"]), .init(id: "codex", name: "Codex", isDefault: false, presets: [])]
        )
        #expect(CommandOutput.text(for: ControlResult(status: status)) == """
        Archipel:  1.4.0
        Project:   Archipel
        Worktree:  main *
        Path:      /code/archipel
        Sessions:  2 working, 1 waiting
        Agents:
          claude (default)  presets: fast, deep
          codex
        """)
    }

    @Test func controlCharactersNeverReachTheTerminal() {
        var hostile = other
        hostile.branch = "evil\u{1B}[2Jbranch"
        hostile.path = "/wt/a\nb\u{7}"
        let text = CommandOutput.text(for: ControlResult(worktrees: [hostile]))
        #expect(!text.unicodeScalars.contains { $0.value == 0x1B || $0.value == 7 })
        #expect(text.contains("evil?[2Jbranch"))
        #expect(text.contains("/wt/a b?"))
        #expect(CommandOutput.errorText("bad\u{1B}[0m", candidates: ["x\u{8}y"]) == "archipel: bad?[0m\n  x?y")
        #expect(CommandOutput.clean("a\u{202E}b") == "a?b")
        #expect(CommandOutput.clean("naïve 日本語 🙂") == "naïve 日本語 🙂")
    }

    @Test func jsonIsSortedPrettyAndUnescaped() {
        let json = CommandOutput.json(ControlResult(opened: "/a/b", warnings: ["w"]))
        #expect(json == """
        {
          "opened" : "/a/b",
          "warnings" : [
            "w"
          ]
        }
        """)
    }

    @Test func errorJSON() {
        #expect(CommandOutput.errorJSON("ambiguous", candidates: ["a/b", "c"]) == """
        {
          "error" : {
            "candidates" : [
              "a/b",
              "c"
            ],
            "message" : "ambiguous"
          }
        }
        """)
    }

    @Test func errorTextListsCandidatesIndented() {
        #expect(CommandOutput.errorText("two match", candidates: ["/a", "/b"]) == "archipel: two match\n  /a\n  /b")
    }
}
