import Foundation
import Testing
@testable import ArchipelCore

struct AttentionTests {
    let a = makeSession("a"), b = makeSession("b"), c = makeSession("c"), d = makeSession("d")

    func workspace() -> Workspace {
        var ws = Workspace()
        let second = ws.addIsland(name: "Work")
        let first = ws.islands[0].id
        let p1 = makeProject("p1", sessions: [a, b])
        let p2 = makeProject("p2", sessions: [c])
        let p3 = makeProject("p3", sessions: [d])
        ws.addProject(p1, to: first)
        ws.addProject(p2, to: first)
        ws.addProject(p3, to: second)
        return ws
    }

    func activities() -> [Session.ID: SessionActivity] {
        [
            a.id: SessionActivity(status: .needsAttention(.permission), unread: true),
            b.id: SessionActivity(status: .finished, unread: true),
            c.id: SessionActivity(status: .working),
            d.id: SessionActivity(status: .needsAttention(.question)),
        ]
    }

    @Test func rollUps() {
        let ws = workspace()
        let acts = activities()
        // A waiting session is unread as well, and is still one session.
        #expect(attentionSummary(of: [a, b, c], activities: acts) == .init(needsAttention: 1, unread: 1, working: 1))
        #expect(attentionSummary(of: ws.islands[0].projects[0].worktrees[0], activities: acts) == .init(needsAttention: 1, unread: 1))
        #expect(attentionSummary(of: ws.islands[0].projects[0], activities: acts) == .init(needsAttention: 1, unread: 1))
        #expect(attentionSummary(of: ws.islands[0], activities: acts) == .init(needsAttention: 1, unread: 1, working: 1))
        #expect(attentionSummary(of: ws.islands[1], activities: acts) == .init(needsAttention: 1, unread: 0))
        #expect(attentionSummary(of: ws, activities: acts) == .init(needsAttention: 2, unread: 1, working: 1))
        #expect(attentionSummary(of: ws, activities: [:]) == .zero)
    }

    @Test func nextCyclesThroughIslandsInOrder() {
        let ws = workspace()
        let acts = activities()
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == a.id)
        #expect(nextSessionNeedingAttention(after: a.id, in: ws, activities: acts) == d.id)
        #expect(nextSessionNeedingAttention(after: d.id, in: ws, activities: acts) == a.id)
    }

    @Test func nextPrefersAttentionOverUnreadFinished() {
        let ws = workspace()
        var acts = activities()
        acts[a.id] = nil
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == d.id)
    }

    @Test func nextFallsBackToUnreadFinished() {
        let ws = workspace()
        var acts = activities()
        acts[a.id] = nil
        acts[d.id] = nil
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == b.id)
        acts[b.id]?.markViewed()
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == nil)
    }

    @Test func nextWithUnknownCurrentStartsAtTop() {
        #expect(nextSessionNeedingAttention(after: .init(), in: workspace(), activities: activities()) == a.id)
    }

    @Test func theJumpCanLeaveWhatOtherWindowsShowAlone() {
        var ws = workspace()
        let first = ws.activeWindowID
        ws.selectWorktree(ws.islands[0].projects[0].worktrees[0].id)
        let second = ws.openWindow(on: ws.islands[1].id)
        let acts = activities()
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts, leavingOtherWindowsOf: second) == d.id)
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts, leavingOtherWindowsOf: first) == a.id)
        ws.selectWorktree(ws.islands[1].projects[0].worktrees[0].id)
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: [d.id: acts[d.id]!], leavingOtherWindowsOf: first) == nil)
    }

    @Test func theNeedsMeListKeepsOnlyRowsThatNeededTheUserOrWereGoneTo() {
        var ws = workspace()
        let waiting = ws.islands[0].projects[0].worktrees[0].id, quiet = ws.islands[0].projects[1].worktrees[0].id
        let acts = [a.id: activities()[a.id]!]
        // A file opened in the worktree on screen: it was not listed and is not now.
        #expect(needsMePin(after: nil, movingFrom: quiet, to: quiet, in: ws, activities: acts) == nil)
        #expect(needsMePin(after: nil, movingFrom: waiting, to: waiting, in: ws, activities: acts) == waiting)
        // Its request was dealt with, and the row holds still.
        #expect(needsMePin(after: waiting, movingFrom: waiting, to: waiting, in: ws, activities: [:]) == waiting)
        #expect(needsMePin(after: waiting, movingFrom: waiting, to: quiet, in: ws, activities: acts) == quiet)
        // The selected row was archived, and the window landed on a worktree nobody asked for.
        let feature = makeWorktree("p1-feat")
        ws.addWorktree(feature, to: ws.islands[0].projects[0].id)
        ws.archiveWorktree(id: feature.id)
        #expect(needsMePin(after: feature.id, movingFrom: feature.id, to: quiet, in: ws, activities: acts) == nil)
        #expect(needsMePin(after: feature.id, movingFrom: feature.id, to: waiting, in: ws, activities: acts) == waiting)
    }

    @Test func dominantSignalAndDescription() {
        #expect(AttentionSummary.zero.dominant == nil)
        #expect(AttentionSummary.zero.accessibilityDescription.isEmpty)
        #expect(AttentionSummary(working: 2).dominant == .working)
        #expect(AttentionSummary(failed: 1, unread: 2, working: 2).dominant == .failed)
        #expect(AttentionSummary(failed: 1, unread: 2).accessibilityDescription == "1 stopped by an error, 2 finished")
        #expect(AttentionSummary(unread: 1).dominant == .unread)
        #expect(AttentionSummary(unread: 1, working: 2).dominant == .working)
        let all = AttentionSummary(needsAttention: 3, unread: 1, working: 1)
        #expect(all.dominant == .needsAttention(3))
        #expect(all.accessibilityDescription == "3 waiting for you, 1 finished, 1 agent working")
    }

    @Test func startingCountsAsWorking() {
        let acts = [a.id: SessionActivity(status: .starting), b.id: SessionActivity(status: .finished)]
        #expect(attentionSummary(of: [a, b], activities: acts) == .init(working: 1))
    }

    @Test func attentionWorktreesSpanIslandsAndMatchTheJump() {
        let ws = workspace()
        var acts = activities()
        let first = ws.islands[0].projects[0].worktrees[0].id
        let other = ws.islands[1].projects[0].worktrees[0].id
        #expect(worktreesNeedingAttention(in: ws, activities: acts) == [first, other])

        // The jump only lands on sessions that this filter lists too.
        acts[a.id] = nil
        acts[d.id] = nil
        #expect(worktreesNeedingAttention(in: ws, activities: acts) == [first])
        #expect(ws.worktree(containing: nextSessionNeedingAttention(after: nil, in: ws, activities: acts)!)?.id == first)

        acts[b.id]?.markViewed()
        #expect(worktreesNeedingAttention(in: ws, activities: acts).isEmpty)
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == nil)
    }

    @Test func workingAndFreshSessionsDoNotNeedMe() {
        #expect(!SessionActivity(status: .working, unread: true).needsMe)
        #expect(!SessionActivity(status: .finished).needsMe)
        #expect(SessionActivity(status: .finished, unread: true).needsMe)
        #expect(SessionActivity(status: .needsAttention(.question)).needsMe)
    }

    @Test func everySessionIsCountedOnceAsItsMostPressingState() {
        #expect(SessionActivity(status: .needsAttention(.permission), unread: true).attention == .needsUser)
        #expect(SessionActivity(status: .starting).attention == .working)
        // A bell during a turn: the turn is what there is to say about the session.
        #expect(SessionActivity(status: .working, unread: true).attention == .working)
        #expect(SessionActivity(status: .finished, unread: true).attention == .unread)
        #expect(SessionActivity(status: .finished).attention == nil)
        #expect(SessionActivity(status: .notStarted).attention == nil)
    }

    /// An exit is news like a result: what counts it also lists it and jumps to it. A crash is no result
    /// though, so it must not get the mark of one.
    @Test func anUnreadExitIsCountedListedAndJumpedTo() {
        let ws = workspace()
        var exited = SessionActivity(status: .working)
        exited.apply(.processExited(code: 1), isBeingViewed: false)
        let acts = [c.id: exited]
        #expect(exited.attention == .failed)
        #expect(attentionSummary(of: ws, activities: acts) == .init(failed: 1))
        #expect(attentionSummary(of: ws, activities: [c.id: exited, a.id: SessionActivity(status: .working)]).dominant == .failed)
        #expect(worktreesNeedingAttention(in: ws, activities: acts) == [ws.islands[0].projects[1].worktrees[0].id])
        #expect(nextSessionNeedingAttention(after: nil, in: ws, activities: acts) == c.id)
    }

    @Test func aCleanExitIsNewsOnlyToSomeoneWhoDidNotSeeIt() {
        var exited = SessionActivity(status: .finished)
        exited.apply(.processExited(code: 0), isBeingViewed: false)
        #expect(exited.attention == .unread)
        var watched = SessionActivity(status: .finished)
        watched.apply(.processExited(code: 0), isBeingViewed: true)
        #expect(watched.attention == nil)
        var crashed = SessionActivity(status: .finished)
        crashed.apply(.processExited(code: 1), isBeingViewed: true)
        #expect(crashed.attention == .failed)
        crashed.markViewed()
        #expect(crashed.attention == nil)
    }

    /// `exit` after a command that failed hands on that command's code.
    @Test func leavingAShellIsNoCrash() {
        func activity(from status: SessionStatus = .finished, isShell: Bool = true, isBeingViewed: Bool = true) -> SessionActivity {
            var activity = SessionActivity(status: status)
            activity.apply(.processExited(code: 1, isShell: isShell), isBeingViewed: isBeingViewed)
            return activity
        }
        #expect(activity().attention == nil)
        #expect(activity(isShell: false).attention == .failed)
        #expect(activity(isBeingViewed: false).attention == .failed)
        #expect(activity(from: .working).attention == .failed)
    }

    /// The row of a session that ended cleanly says so, whatever its last turn came to.
    @Test func aCleanExitAfterAFailedTurnIsNoError() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFailed(message: "API Error"), isBeingViewed: false)
        activity.markViewed()
        activity.apply(.processExited(code: 0), isBeingViewed: false)
        #expect(activity.attention == .unread)
        #expect(activity.statusDescription == "Ended")
    }

    @Test func theJumpAndTheBadgeFollowTheSummary() {
        #expect(AttentionSummary(working: 1).next == nil)
        #expect(AttentionSummary(unread: 1, working: 1).next == .unread)
        #expect(AttentionSummary(failed: 1, unread: 1).next == .failed)
        #expect(AttentionSummary(needsAttention: 2, failed: 1).next == .needsUser)
        #expect(AttentionSummary(needsAttention: 2, failed: 1, unread: 4, working: 1).dockBadge == 2)
        #expect(AttentionSummary(failed: 1, unread: 4).dockBadge == 0)
    }

    /// With one session no row but the worktree's own shows how its last turn ended.
    @Test func anOnlySessionStandsForItsWorktreeOnceRead() {
        var failed = SessionActivity(status: .working)
        failed.apply(.turnFailed(message: "API Error"), isBeingViewed: false)
        failed.markViewed()
        for read in [failed, SessionActivity(status: .finished, completedTurn: true), SessionActivity(status: .exited(code: 1))] {
            #expect(rowSubject(of: [a.id], activities: [a.id: read]) == a.id)
            #expect(rowSubject(of: [a.id, b.id], activities: [a.id: read]) == nil)
            #expect(rowSubject(of: [a.id, b.id], activities: [a.id: read, b.id: SessionActivity(status: .working)]) == b.id)
        }
        #expect(rowSubject(of: [a.id], activities: [a.id: SessionActivity(status: .finished)]) == nil)
        #expect(rowSubject(of: [a.id], activities: [:]) == nil)
    }

    @Test func aGroupIsStoodForByItsMostPressingSession() {
        var acts = [
            a.id: SessionActivity(status: .finished, unread: true),
            b.id: SessionActivity(status: .working),
            c.id: SessionActivity(status: .working),
        ]
        #expect(mostPressingSession(of: [a, b, c], activities: acts) == b.id)
        // The session picked and the summary's strongest signal are the same ranking.
        #expect(attentionSummary(of: [a, b, c], activities: acts).dominant == .working)
        acts[c.id] = SessionActivity(status: .needsAttention(.question))
        #expect(mostPressingSession(of: [a, b, c], activities: acts) == c.id)
        #expect(mostPressingSession(of: [a], activities: [a.id: SessionActivity(status: .finished)]) == nil)
    }

    @Test func finishedTurnWithSubagentsRunningCountsAsWorking() {
        var activity = SessionActivity(status: .working)
        activity.apply(.subagentStarted(id: "x"), isBeingViewed: false)
        activity.apply(.turnFinished(message: nil), isBeingViewed: false)
        let summary = attentionSummary(of: [a], activities: [a.id: activity])
        #expect(summary == .init(working: 1))
        #expect(summary.dominant == .working)
    }

    // MARK: Orchestrator runs

    /// A run reports under its own id through the same activities, so every roll-up has to count
    /// it with the sessions around it.
    @Test func aRunCountsLikeASessionInEveryRollUp() throws {
        var ws = Workspace()
        let island = ws.islands[0].id
        ws.addProject(makeProject("p1", sessions: [a]), to: island)
        ws.addProject(makeProject("p2"), to: island)
        let withSession = ws.allWorktrees[0].id
        let onlyRun = ws.allWorktrees[1].id
        let run = UUID(), quietRun = UUID()
        ws.openTab(.orchestrator(runID: run), in: onlyRun, preview: false)
        ws.openTab(.orchestrator(runID: quietRun), in: withSession, preview: false)
        let activities: [Session.ID: SessionActivity] = [
            a.id: SessionActivity(status: .working),
            run: SessionActivity(status: .needsAttention(.question)),
        ]

        let worktree = try #require(ws.worktree(id: onlyRun))
        #expect(attentionSummary(of: worktree, activities: activities) == AttentionSummary(needsAttention: 1))
        #expect(attentionSummary(of: ws, activities: activities) == AttentionSummary(needsAttention: 1, working: 1))
        #expect(mostPressing(of: worktree.attentionIDs, activities: activities) == run)
        #expect(worktreesNeedingAttention(in: ws, activities: activities) == [onlyRun])
        #expect(nextSessionNeedingAttention(after: a.id, in: ws, activities: activities) == run)
        #expect(ws.allAttentionIDs == [a.id, quietRun, run])
    }

    // MARK: Machines that are away

    private func lost(_ activity: SessionActivity) -> SessionActivity {
        var activity = activity
        activity.isOutOfTouch = true
        return activity
    }

    @Test(arguments: [SessionStatus.starting, .working, .needsAttention(.permission), .needsAttention(.question)])
    func whatNobodyHearsOfIsNeitherWorkingNorWaiting(_ status: SessionStatus) {
        let activity = lost(SessionActivity(status: status, unread: status.needsUser))
        #expect(activity.isLastKnown && !activity.showsProgress && !activity.needsMe)
        #expect(attentionSummary(of: [a], activities: [a.id: activity]) == .zero)
        #expect(nextSessionNeedingAttention(after: nil, in: workspace(), activities: [a.id: activity]) == nil)
        // Closing it still has to ask.
        #expect(activity.hasWorkInFlight == (status != .starting))
        var back = activity
        back.isOutOfTouch = false
        #expect(back.attention == (status.needsUser ? .needsUser : .working))
    }

    @Test func aTurnThatOnlyWaitsForItsTasksIsLastKnownAsWell() {
        var activity = SessionActivity(status: .working)
        activity.apply(.turnFinished(message: "Started it.", tasks: [BackgroundTask(id: "1")]), isBeingViewed: false)
        #expect(activity.attention == .working)
        #expect(lost(activity).isLastKnown && lost(activity).attention == nil)
    }

    @Test func whatHadArrivedBeforeStays() {
        let result = lost(SessionActivity(status: .finished, unread: true, completedTurn: true))
        #expect(!result.isLastKnown && result.attention == .unread)
        var failed = SessionActivity(status: .working)
        failed.apply(.turnFailed(message: "Rate limit"), isBeingViewed: false)
        #expect(lost(failed).attention == .failed)
        #expect(!lost(SessionActivity(status: .finished)).isLastKnown)
    }

    @Test func aRowStandsForALostSessionOnlyWithoutAnotherToShow() {
        var acts = [a.id: lost(SessionActivity(status: .working)), b.id: SessionActivity(status: .finished, completedTurn: true)]
        #expect(mostPressing(of: [b.id, a.id], activities: acts) == a.id)
        acts[b.id]?.unread = true
        #expect(mostPressing(of: [a.id, b.id], activities: acts) == b.id)
    }

    @Test func aLostRequestIsNotInTheRowsText() {
        let worktree = Worktree(path: URL(filePath: "/w"), branch: "b", sessions: [a])
        let asks = SessionActivity(status: .needsAttention(.permission), unread: true, lastMessage: "Run make?")
        #expect(WorktreeRowContent(worktree: worktree, activity: asks, git: nil).isUnread)
        let content = WorktreeRowContent(worktree: worktree, activity: lost(asks), git: nil)
        #expect(!content.isUnread && content.trailing == .status(lost(asks)))
        if case .message = content.detail { Issue.record("The request can't be answered.") }
    }
}
