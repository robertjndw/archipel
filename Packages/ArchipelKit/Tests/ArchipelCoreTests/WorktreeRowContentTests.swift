import Foundation
import Testing
@testable import ArchipelCore

struct WorktreeRowContentTests {
    let feature = makeWorktree("feature-folder", branch: "feature/login")

    @Test func folderIsTheDetailWithoutAnythingElse() {
        let row = WorktreeRowContent(worktree: feature, activity: nil, git: nil)
        #expect(row.title == "feature/login")
        #expect(row.metadata == [.folder("feature-folder")])
        #expect(row.trailing == .none)
    }

    @Test func folderIsDroppedWhenItRepeatsTheBranchOrOtherMetadataExists() {
        let same = makeWorktree("fix", branch: "fix")
        #expect(WorktreeRowContent(worktree: same, activity: nil, git: nil).detail == nil)
        let named = makeWorktree("feature-login", branch: "feature/login")
        #expect(WorktreeRowContent(worktree: named, activity: nil, git: nil).detail == nil)
        let row = WorktreeRowContent(worktree: feature, activity: nil, git: WorktreeGitState(ahead: 1))
        #expect(row.metadata == [.aheadBehind(ahead: 1, behind: 0)])
    }

    @Test func mainCheckoutAndBranchlessFolderHaveNoFolderDetail() {
        let main = makeWorktree("app", isMain: true, branch: "main")
        #expect(WorktreeRowContent(worktree: main, activity: nil, git: nil).detail == nil)
        let plain = makeWorktree("notes")
        let row = WorktreeRowContent(worktree: plain, activity: nil, git: nil)
        #expect(row.title == "notes")
        #expect(row.detail == nil)
    }

    @Test func messageWhileNeedingTheUser() {
        let activity = SessionActivity(status: .needsAttention(.permission), unread: false, lastMessage: "Allow\n  rm -rf build?")
        let row = WorktreeRowContent(worktree: feature, activity: activity, git: WorktreeGitState(changedFiles: 2))
        #expect(row.detail == .message("Allow rm -rf build?", needsUser: true))
        #expect(row.metadata.isEmpty)
        #expect(row.trailing == .status(activity))
    }

    @Test func messageAfterAnUnreadFinishedTurnOnly() {
        var activity = SessionActivity(status: .finished, unread: true, lastMessage: "Done, tests pass.")
        #expect(WorktreeRowContent(worktree: feature, activity: activity, git: nil).detail == .message("Done, tests pass.", needsUser: false))
        activity.markViewed()
        let read = WorktreeRowContent(worktree: feature, activity: activity, git: nil)
        #expect(read.metadata == [.folder("feature-folder")])
    }

    @Test func aCondensedLineStandsInForTheMessage() {
        let activity = SessionActivity(status: .finished, unread: true, lastMessage: "A long **markdown** result")
        let condensed = WorktreeRowContent(worktree: feature, activity: activity, git: nil, attentionLine: .line("Fixed it"))
        #expect(condensed.detail == .message("Fixed it", needsUser: false))
        // Keeps the metadata while the line is written, so the second line changes only once.
        let pending = WorktreeRowContent(worktree: feature, activity: activity, git: nil, attentionLine: .pending)
        #expect(pending.metadata == [.folder("feature-folder")])
        let hidden = WorktreeRowContent(worktree: feature, activity: activity, git: nil, options: .init(showsMessages: false), attentionLine: .line("Fixed it"))
        #expect(hidden.metadata == [.folder("feature-folder")])
    }

    @Test func theMessageHasNoBackticksAroundCode() {
        let done = SessionActivity(status: .finished, unread: true, lastMessage: "Moved `a.swift` to `Core`, 1 ` left")
        #expect(WorktreeRowContent(worktree: feature, activity: done, git: nil).detail == .message("Moved a.swift to Core, 1 ` left", needsUser: false))
        // In a command they may be the shell's.
        var asking = SessionActivity(status: .working)
        asking.apply(.attentionRequested(.permission, message: "Run echo `whoami`"), isBeingViewed: false)
        #expect(WorktreeRowContent(worktree: feature, activity: asking, git: nil).detail == .message("Run echo `whoami`", needsUser: true))
    }

    @Test func messagesCanBeTurnedOff() {
        let activity = SessionActivity(status: .needsAttention(.question), lastMessage: "Which one?")
        let row = WorktreeRowContent(worktree: feature, activity: activity, git: nil, options: .init(showsMessages: false))
        #expect(row.metadata == [.folder("feature-folder")])
        #expect(row.trailing == .status(activity))
    }

    @Test func workingAndExitedSessionsKeepTheMetadata() {
        let working = SessionActivity(status: .working, unread: true, lastMessage: "old")
        #expect(WorktreeRowContent(worktree: feature, activity: working, git: nil).metadata == [.folder("feature-folder")])
        let exited = SessionActivity(status: .exited(code: 1), unread: true, lastMessage: "old")
        #expect(WorktreeRowContent(worktree: feature, activity: exited, git: nil).metadata == [.folder("feature-folder")])
    }

    @Test func blankMessageFallsBack() {
        let activity = SessionActivity(status: .needsAttention(.question), lastMessage: " \n\t ")
        let row = WorktreeRowContent(worktree: feature, activity: activity, git: nil)
        #expect(row.metadata == [.folder("feature-folder")])
    }

    @Test func unreadIsEmphasized() {
        let activity = SessionActivity(status: .finished, unread: true)
        #expect(WorktreeRowContent(worktree: feature, activity: activity, git: nil).isUnread)
        #expect(!WorktreeRowContent(worktree: feature, activity: nil, git: nil).isUnread)
    }

    @Test func zeroValuesAreHidden() {
        let main = makeWorktree("app", isMain: true, branch: "main")
        let row = WorktreeRowContent(worktree: main, activity: nil, git: WorktreeGitState())
        #expect(row.detail == nil)
        #expect(row.metadataAccessibilityLabel.isEmpty)
    }

    @Test func metadataOrderAndAccessibility() {
        let worktree = makeWorktree("w", branch: "b", sessions: [makeSession("a")])
        let git = WorktreeGitState(changedFiles: 3, ahead: 1, behind: 2, insertions: 10, deletions: 1,
                                   pullRequest: PullRequestBadge(number: 12, state: .draft))
        let row = WorktreeRowContent(worktree: worktree, activity: nil, git: git)
        #expect(row.metadata == [
            .pullRequest(PullRequestBadge(number: 12, state: .draft)),
            .diff(insertions: 10, deletions: 1),
            .changedFiles(3),
            .aheadBehind(ahead: 1, behind: 2),
        ])
        #expect(row.metadataAccessibilityLabel
            == "Pull request 12, draft, 10 lines added, 1 line removed, 3 changed files, 1 commit ahead, 2 commits behind")
    }

    @Test func narrowVariantsDropTheLeastImportantFirstAndKeepOrder() {
        let worktree = makeWorktree("w", branch: "b", sessions: [makeSession("a")])
        let git = WorktreeGitState(changedFiles: 3, ahead: 1, insertions: 10, deletions: 1,
                                   pullRequest: PullRequestBadge(number: 12, state: .open))
        guard case .metadata(let variants) = WorktreeRowContent(worktree: worktree, activity: nil, git: git).detail else {
            Issue.record("expected metadata")
            return
        }
        let pr = WorktreeRowContent.MetadataItem.pullRequest(PullRequestBadge(number: 12, state: .open))
        let diff = WorktreeRowContent.MetadataItem.diff(insertions: 10, deletions: 1)
        let ahead = WorktreeRowContent.MetadataItem.aheadBehind(ahead: 1, behind: 0)
        #expect(variants == [
            [pr, diff, .changedFiles(3), ahead],
            [pr, diff, ahead],
            [pr, diff],
            [pr],
        ])
    }

    @Test func optionsHideGitAndPullRequests() {
        let git = WorktreeGitState(changedFiles: 3, insertions: 4, pullRequest: PullRequestBadge(number: 7, state: .merged))
        let noGit = WorktreeRowContent(worktree: feature, activity: nil, git: git, options: .init(showsGitStatus: false))
        #expect(noGit.metadata == [.pullRequest(PullRequestBadge(number: 7, state: .merged))])
        let noPR = WorktreeRowContent(worktree: feature, activity: nil, git: git, options: .init(showsPullRequests: false))
        #expect(noPR.metadata == [.diff(insertions: 4, deletions: 0), .changedFiles(3)])
    }

    @Test func agentIconOnlyForASingleSession() {
        let two = makeWorktree("w", branch: "b", sessions: [makeSession("a"), makeSession("b")])
        #expect(WorktreeRowContent(worktree: two, activity: nil, git: nil).agent == nil)
        let one = makeWorktree("w", branch: "b", sessions: [makeSession("a")])
        let row = WorktreeRowContent(worktree: one, activity: nil, git: nil)
        #expect(row.agent == .claude)
        // The agent shows as the icon, so the second line goes to the folder.
        #expect(row.metadata == [.folder("w")])
    }

    @Test func sessionRowsOnlyForSeveralSessions() {
        let a = makeSession("a"), b = makeSession("b")
        let single = makeWorktree("w", sessions: [a])
        #expect(SessionRowContent.rows(for: single, activities: [:], focusedID: a.id, runTitle: { _ in "" }).isEmpty)

        let working = SessionActivity(status: .working)
        let worktree = makeWorktree("w", sessions: [a, b])
        let rows = SessionRowContent.rows(for: worktree, activities: [b.id: working], focusedID: b.id, runTitle: { _ in "" })
        #expect(rows.map(\.id) == [a.id, b.id])
        #expect(rows.map(\.title) == ["a", "b"])
        #expect(rows[0].activity == SessionActivity())
        #expect(rows[1].activity == working)
        #expect(rows.map(\.isFocused) == [false, true])
    }

    /// A run lights up the worktree's row, so something under it has to say that it is the run.
    @Test func aRunBesideASessionGetsARow() throws {
        let a = makeSession("a"), run = UUID()
        var worktree = makeWorktree("w", branch: "b", sessions: [a])
        _ = worktree.openTab(.orchestrator(runID: run), pane: nil, preview: false)
        let waiting = SessionActivity(status: .needsAttention(.question), unread: true)
        let rows = SessionRowContent.rows(for: worktree, activities: [run: waiting], focusedID: run) { $0 == run ? "Migrate auth" : "" }
        #expect(rows.map(\.id) == [a.id, run])
        #expect(rows.map(\.title) == ["a", "Migrate auth"])
        #expect(rows.map(\.agent) == [.claude, nil])
        #expect(rows[1].activity == waiting)
        #expect(rows.map(\.isFocused) == [false, true])
        #expect(WorktreeRowContent(worktree: worktree, activity: waiting, git: nil).agent == nil)

        let tab = try #require(worktree.panes[0].tabs.first { $0.content == .orchestrator(runID: run) })
        worktree.moveTab(id: tab.id, toPane: worktree.panes[0].id, at: 0)
        #expect(SessionRowContent.rows(for: worktree, activities: [:], focusedID: nil) { _ in "" }.map(\.id) == [run, a.id])

        var onlyRun = makeWorktree("r")
        _ = onlyRun.openTab(.orchestrator(runID: run), pane: nil, preview: false)
        #expect(SessionRowContent.rows(for: onlyRun, activities: [:], focusedID: nil) { _ in "" }.isEmpty)
    }

    @Test func sessionRowsFollowTheTabBars() throws {
        let a = makeSession("a"), b = makeSession("b"), c = makeSession("c")
        var worktree = makeWorktree("w", sessions: [a, b, c])
        func order() -> [String] {
            SessionRowContent.rows(for: worktree, activities: [:], focusedID: nil, runTitle: { _ in "" }).map(\.title)
        }
        #expect(order() == ["a", "b", "c"])

        let pane = try #require(worktree.panes.first)
        let tabC = try #require(worktree.tabShowing(c.id))
        worktree.moveTab(id: tabC.id, toPane: pane.id, at: 0)
        #expect(order() == ["c", "a", "b"])

        // A split opens the new pane to the right, so its session moves down.
        let tabC2 = try #require(worktree.tabShowing(c.id))
        #expect(worktree.splitTab(id: tabC2.id) != nil)
        #expect(order() == ["a", "b", "c"])
        let tabA = try #require(worktree.tabShowing(a.id))
        #expect(worktree.splitTab(id: tabA.id) != nil)
        #expect(order() == ["b", "a", "c"])
    }

    @Test func overridesShowTheAgentRunningInAShell() {
        let shell = Session(title: "zsh", agent: .shell, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let one = makeWorktree("w", branch: "b", sessions: [shell])
        #expect(WorktreeRowContent(worktree: one, activity: nil, git: nil).agent == .shell)
        let row = WorktreeRowContent(worktree: one, activity: nil, git: nil, agentOverrides: [shell.id: .claude])
        #expect(row.agent == .claude)

        let other = makeSession("other")
        let two = makeWorktree("w", sessions: [shell, other])
        #expect(WorktreeRowContent(worktree: two, activity: nil, git: nil, agentOverrides: [shell.id: .claude]).agent == nil)
        let rows = SessionRowContent.rows(for: two, activities: [:], focusedID: nil, agentOverrides: [shell.id: .claude], runTitle: { _ in "" })
        #expect(rows.map(\.agent) == [.claude, .claude])
        let plain = SessionRowContent.rows(for: two, activities: [:], focusedID: nil, runTitle: { _ in "" })
        #expect(plain.map(\.agent) == [.shell, .claude])
    }

    @Test func pullRequestAccessibilityLabelNamesTheChecks() {
        let label = { (checks: PullRequestBadge.Checks?) in
            PullRequestBadge(number: 86, state: .open, checks: checks).accessibilityLabel
        }
        #expect(label(nil) == "Pull request 86, open")
        #expect(label(.passing) == "Pull request 86, open, checks passing")
        #expect(label(.running) == "Pull request 86, open, checks running")
        #expect(label(.failing(failed: 2, total: 9)) == "Pull request 86, open, 2 of 9 checks failing")
        #expect(label(.failing(failed: 1, total: 4)) == "Pull request 86, open, 1 of 4 checks failing")
    }

    @Test func checksHelpIsNilWithoutChecks() {
        #expect(PullRequestBadge(number: 1, state: .open).checksHelp == nil)
        #expect(PullRequestBadge(number: 1, state: .open, checks: .passing).checksHelp == "All checks passed")
        #expect(PullRequestBadge(number: 1, state: .open, checks: .running).checksHelp == "Checks running")
        #expect(PullRequestBadge(number: 1, state: .open, checks: .failing(failed: 2, total: 9)).checksHelp == "2 of 9 checks failing")
    }

    @Test func conflictsAreNamedInTheAccessibilityLabelAndHelp() {
        let badge = { (checks: PullRequestBadge.Checks?, conflicts: Bool) in
            PullRequestBadge(number: 86, state: .open, checks: checks, hasConflicts: conflicts)
        }
        #expect(badge(nil, true).accessibilityLabel == "Pull request 86, open, conflicts with the base branch")
        #expect(badge(.passing, true).accessibilityLabel == "Pull request 86, open, conflicts with the base branch, checks passing")
        #expect(badge(nil, false).statusHelp == nil)
        #expect(badge(.running, false).statusHelp == "Checks running")
        #expect(badge(nil, true).statusHelp == "Conflicts with the base branch")
        #expect(badge(.failing(failed: 2, total: 9), true).statusHelp == "Conflicts with the base branch, 2 of 9 checks failing")
        #expect(badge(.failing(failed: 2, total: 9), true).checksHelp == "2 of 9 checks failing")
    }
}
