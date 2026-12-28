import Foundation
import Testing
@testable import ArchipelCore

struct StatusPulseTests {
    @Test func aFinishedTurnGlowsGreen() {
        #expect(StatusPulse.kind(from: .working, to: .finished) == .finished)
        #expect(StatusPulse.kind(from: .needsAttention(.question), to: .finished) == .finished)
    }

    @Test func aRequestGlowsOnceUntilItIsAnswered() {
        #expect(StatusPulse.kind(from: .working, to: .needsAttention(.permission)) == .needsInput)
        #expect(StatusPulse.kind(from: .finished, to: .needsAttention(.question)) == .needsInput)
        #expect(StatusPulse.kind(from: .needsAttention(.permission), to: .needsAttention(.question)) == nil)
    }

    @Test func onlyAFailedExitGlows() {
        #expect(StatusPulse.kind(from: .working, to: .exited(code: 1)) == .failed)
        #expect(StatusPulse.kind(from: .finished, to: .exited(code: 0)) == nil)
    }

    @Test func staysQuietWhenNotAResult() {
        #expect(StatusPulse.kind(from: .starting, to: .finished) == nil)
        #expect(StatusPulse.kind(from: .notStarted, to: .finished) == nil)
        #expect(StatusPulse.kind(from: .finished, to: .working) == nil)
    }

    @Test func theMostPressingWinsWhenTheyPileUp() {
        let piled: [StatusPulse] = [.finished, .needsInput, .failed]
        #expect(piled.max() == .needsInput)
    }

    // MARK: Worktree

    private static let start = Date(timeIntervalSince1970: 1_700_000_000)

    /// Applies `event` and returns the glow the worktree plays for it.
    private func pulse(_ activity: inout SessionActivity, _ event: AgentEvent, siblings: [SessionActivity] = [], releasesSibling: Bool = false, at offset: TimeInterval = 0) -> StatusPulse? {
        let before = activity
        activity.apply(event, isBeingViewed: false, at: Self.start + offset)
        let isOver = if case .backgroundTasksEnded = event { true } else { false }
        return StatusPulse.kind(from: before, to: activity, siblings: siblings, releasesSibling: releasesSibling, isOver: isOver)
    }

    private func working(subagents: [String] = []) -> SessionActivity {
        var activity = SessionActivity(status: .working)
        for id in subagents { activity.apply(.subagentStarted(id: id), isBeingViewed: false, at: Self.start) }
        return activity
    }

    @Test func aTurnEndingInAnIdleWorktreeGlows() {
        var activity = working()
        #expect(pulse(&activity, .turnFinished(message: nil), siblings: [SessionActivity(status: .finished)]) == .finished)
    }

    @Test func aStoppedTurnDoesNotGlow() {
        // The other session's result is unread, but it glowed when it came in.
        let done = SessionActivity(status: .finished, unread: true, completedTurn: true)
        var activity = working()
        #expect(pulse(&activity, .turnInterrupted, siblings: [done]) == nil)
        // The same with a request on screen, and for an agent that quits in the middle of a turn.
        for event in [AgentEvent.turnInterrupted, .agentLeft] {
            for status in [SessionStatus.working, .needsAttention(.permission)] {
                var activity = SessionActivity(status: status)
                #expect(pulse(&activity, event, siblings: [done]) == nil)
            }
        }
    }

    @Test func aStoppedTurnReleasesTheResultItHeldBack() {
        let done = SessionActivity(status: .finished, unread: true, completedTurn: true)
        var activity = working()
        #expect(pulse(&activity, .turnInterrupted, siblings: [done, SessionActivity(status: .working)], releasesSibling: true) == nil)
        activity = working()
        #expect(pulse(&activity, .turnInterrupted, siblings: [done], releasesSibling: true) == .finished)
    }

    @Test func theMainStopWithSubagentsRunningDoesNotGlow() {
        var activity = working(subagents: ["a", "b"])
        #expect(pulse(&activity, .turnFinished(message: nil)) == nil)
        #expect(pulse(&activity, .subagentActivity(id: "a"), at: 5) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a"), at: 10) == nil)
    }

    @Test func theLastSubagentLeavingDoesNotGlow() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil)) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a"), at: 10) == nil)
    }

    @Test func theTurnAfterABackgroundSubagentGlows() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil)) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a"), at: 10) == nil)
        #expect(pulse(&activity, .activity, at: 11) == nil)
        #expect(pulse(&activity, .turnFinished(message: nil), at: 20) == .finished)
    }

    @Test func aSubagentEndingInsideTheTurnDoesNotGlow() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .subagentFinished(id: "a"), at: 10) == nil)
    }

    @Test func aSiblingStillWorkingHoldsTheGlowBack() {
        var activity = working()
        #expect(pulse(&activity, .turnFinished(message: nil), siblings: [SessionActivity(status: .working)]) == nil)

        var other = working(subagents: ["a"])
        other.apply(.turnFinished(message: nil), isBeingViewed: false, at: Self.start)
        var last = working()
        #expect(pulse(&last, .turnFinished(message: nil), siblings: [other]) == nil)
    }

    @Test func aBootingSiblingDoesNotHoldTheGlowBack() {
        var activity = working()
        #expect(pulse(&activity, .turnFinished(message: nil), siblings: [SessionActivity(status: .starting)]) == .finished)
    }

    @Test func requestsAndFailuresGlowWhileTheWorktreeIsBusy() {
        let busy = [SessionActivity(status: .working)]
        var asking = working(subagents: ["a"])
        #expect(pulse(&asking, .attentionRequested(.permission, message: nil), siblings: busy) == .needsInput)
        var crashing = working(subagents: ["a"])
        #expect(pulse(&crashing, .processExited(code: 1), siblings: busy) == .failed)
    }

    @Test func gettingReadyAfterLaunchStillDoesNotGlow() {
        var activity = SessionActivity()
        #expect(pulse(&activity, .launched) == nil)
        #expect(pulse(&activity, .sessionStarted) == nil)
    }

    @Test func anExpiredSubagentDoesNotGlow() {
        var activity = working(subagents: ["lost"])
        activity.apply(.turnFinished(message: nil), isBeingViewed: false, at: Self.start)
        let before = activity
        activity.expireSubagents(at: Self.start + 11 * 60)
        #expect(StatusPulse.kind(from: before, to: activity, siblings: []) == nil)
    }

    @Test func aQuietSubagentTheAgentStillListsHoldsTheGlowBack() {
        var activity = working(subagents: ["quiet", "gone"])
        // Long past the quiet limit, so the next event drops both from the roster.
        let late: TimeInterval = 11 * 60
        #expect(pulse(&activity, .activity, at: late) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["quiet"]), at: late + 1) == nil)
        #expect(activity.subagents.count == 1)
        #expect(activity.showsProgress)
        #expect(!activity.unread)

        // The agent picks up its result and ends the next turn with nothing left running.
        #expect(pulse(&activity, .subagentFinished(id: "quiet"), at: late + 60) == nil)
        #expect(pulse(&activity, .promptSubmitted, at: late + 61) == nil)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: []), at: late + 70) == .finished)
    }

    @Test func aSubagentTheAgentNoLongerListsDoesNotHoldTheGlowBack() {
        var activity = working(subagents: ["lost"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: []), at: 5) == .finished)
        #expect(activity.subagents.count == 0)
    }

    @Test func aTurnEndThatListsNothingKeepsTheRoster() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil), at: 5) == nil)
        #expect(activity.subagents.count == 1)
    }

    /// A subagent that has only a background shell left to wait for stops, and Claude tells the
    /// main agent, which ends a short turn of its own while the shell is still running.
    @Test func aSubagentWaitingOnItsOwnShellHoldsTheGlowBack() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(pulse(&activity, .subagentActivity(id: "a", startedTask: "shell"), at: 10) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: ["shell"]), at: 20) == nil)
        #expect(activity.subagents.count == 1)
        #expect(pulse(&activity, .promptSubmitted, at: 21) == nil)
        #expect(pulse(&activity, .turnFinished(message: "Still waiting", subagents: [], tasks: [BackgroundTask(id: "shell")]), at: 22) == nil)
        #expect(activity.showsProgress)
        #expect(!activity.unread)

        // The shell ends, Claude starts the subagent again, and it reports for good.
        #expect(pulse(&activity, .subagentStarted(id: "a"), at: 60) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: []), at: 70) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .promptSubmitted, at: 71) == nil)
        #expect(pulse(&activity, .turnFinished(message: "Done", subagents: [], tasks: []), at: 80) == .finished)
    }

    @Test func aSubagentStoppingBesideSomeoneElsesShellIsDone() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: ["dev-server"]), at: 10) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: [BackgroundTask(id: "dev-server")]), at: 20) == nil)
        #expect(pulse(&activity, .backgroundTasksAreServers(["dev-server"]), at: 26) == .finished)
    }

    /// Hooks captured from Claude 2.1.357, for a workflow with two agents in a row.
    @Test func aWorkflowGlowsOnceItsResultIsIn() {
        let workflow = [BackgroundTask(id: "w", kind: .job)]
        var activity = working()
        #expect(pulse(&activity, .subagentStarted(id: "a"), at: 4) == nil)
        #expect(pulse(&activity, .turnFinished(message: "started", subagents: [], tasks: workflow), at: 5) == nil)
        #expect(pulse(&activity, .subagentActivity(id: "a"), at: 20) == nil)
        for (event, time) in [
            (AgentEvent.subagentFinished(id: "a", runningTasks: ["w"]), 21.4), (.subagentStarted(id: "b"), 21.5),
            (.subagentActivity(id: "b"), 22), (.subagentFinished(id: "b", runningTasks: ["w"]), 38.8),
        ] {
            #expect(pulse(&activity, event, at: time) == nil)
            #expect(activity.showsProgress)
            #expect(!activity.unread)
        }
        #expect(pulse(&activity, .promptSubmitted, at: 38.9) == nil)
        #expect(pulse(&activity, .turnFinished(message: "finished", subagents: [], tasks: []), at: 40) == .finished)
        #expect(activity.unread)
    }

    /// The session used to look done for a moment before the turn with the subagent's result.
    @Test func aSubagentReportingBackIsNotTheEnd() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: [], reportsBack: true), at: 10) == nil)
        #expect(activity.showsProgress)
        #expect(!activity.unread)
        #expect(pulse(&activity, .promptSubmitted, at: 11) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: []), at: 12) == .finished)
    }

    /// No hook reports a denial, so the request is still open when the subagent gives up.
    @Test func aSubagentReportingAfterItsRequestWasDeniedIsNotTheEnd() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(pulse(&activity, .attentionRequested(.permission, message: "Bash", subagent: "a"), at: 2) == .needsInput)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: [], reportsBack: true), at: 10) == nil)
        #expect(activity.showsProgress)
    }

    @Test func aSubagentReportingInsideATurnIsGoneAtOnce() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: [], reportsBack: true), at: 10) == nil)
        #expect(activity.subagents.count == 0)
    }

    @Test(arguments: [BackgroundTask.Kind.command, .job])
    func stoppingTheLastTaskReleasesTheResult(kind: BackgroundTask.Kind) {
        var activity = working()
        let tasks = [BackgroundTask(id: "x", kind: kind), BackgroundTask(id: "y", kind: kind)]
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: tasks), at: 1) == nil)
        #expect(pulse(&activity, .backgroundTasksEnded(["x"]), at: 20) == nil)
        #expect(!activity.unread)
        #expect(pulse(&activity, .backgroundTasksEnded(["y"]), at: 30) == .finished)
        #expect(activity.unread)
        // The transcript still contains the ends, so they can be reported again.
        #expect(pulse(&activity, .backgroundTasksEnded(["x", "y"]), at: 33) == nil)
    }

    @Test func aStoppedSubagentIsNotWaitedFor() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(pulse(&activity, .backgroundTasksEnded(["a"]), at: 5) == .finished)
        #expect(!activity.showsProgress)
    }

    @Test func aSubagentTheAgentListsIsWaitedForHoweverQuiet() {
        var activity = working(subagents: ["a", "lost"])
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(activity.subagents.nextExpiry == nil)
        activity.expireSubagents(at: Self.start + 60 * 60)
        #expect(activity.showsProgress)
        #expect(!activity.unread)
    }

    /// No hook reports that a stopped workflow's agents stopped too.
    @Test func stoppingAWorkflowTakesItsAgentsAlong() {
        var activity = working()
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: [BackgroundTask(id: "w", kind: .job)]), at: 1) == nil)
        #expect(pulse(&activity, .subagentStarted(id: "step"), at: 2) == nil)
        #expect(pulse(&activity, .backgroundTasksEnded(["w"]), at: 5) == .finished)
        #expect(!activity.showsProgress)
    }

    @Test func aFailedTurnGlowsRedAtOnce() {
        var activity = working()
        activity.apply(.backgroundTaskStarted(BackgroundTask(id: "w", kind: .job)), isBeingViewed: false, at: Self.start)
        // Not held back by what is still running, here or in another tab.
        let busy = [SessionActivity(status: .working)]
        #expect(pulse(&activity, .turnFailed(message: "API Error"), siblings: busy, at: 1) == .failed)
        #expect(pulse(&activity, .turnFailed(message: "API Error"), at: 2) == nil)
        #expect(pulse(&activity, .promptSubmitted, at: 3) == nil)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: []), at: 4) == .finished)
    }

    @Test func aStartThatFailsAgainGlowsAgainOnceTheFirstWasSeen() {
        var activity = SessionActivity(status: .starting)
        #expect(pulse(&activity, .startFailed(message: "Can't Start Claude Code")) == .failed)
        #expect(pulse(&activity, .startFailed(message: "Can't Start Claude Code"), at: 1) == nil)
        activity.markViewed()
        #expect(pulse(&activity, .startFailed(message: "Can't Start Claude Code"), at: 2) == .failed)
        #expect(pulse(&activity, .sessionStarted, at: 3) == nil)
    }

    @Test func aTeammateAtWorkHoldsTheResult() {
        var activity = working(subagents: ["mate"])
        let team = [BackgroundTask(id: "t", kind: .standing)]
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: team), at: 1) == nil)
        #expect(activity.showsProgress)
    }

    @Test func aWorkflowHoldsBackAnotherTabButACommandDoesNot() {
        for (kind, expected) in [(BackgroundTask.Kind.job, StatusPulse?.none), (.command, .finished)] {
            var other = working()
            other.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "x", kind: kind)]), isBeingViewed: false, at: Self.start)
            var activity = working()
            #expect(pulse(&activity, .turnFinished(message: nil), siblings: [other]) == expected)
        }
    }

    @Test func aWaitingSubagentWhoseShellIsGoneAtTheTurnEndIsDropped() {
        var activity = working(subagents: ["a"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a", runningTasks: ["shell"]), isBeingViewed: false, at: Self.start)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: []), at: 5) == .finished)
        #expect(activity.subagents.count == 0)
    }

    /// What it left running may be a dev server, which never ends.
    @Test func aWaitingSubagentExpiresLikeAnyOther() {
        var activity = working(subagents: ["a"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a", runningTasks: ["shell"]), isBeingViewed: false, at: Self.start)
        // Turn ends in between do not keep it alive.
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: [BackgroundTask(id: "shell")]), at: 9 * 60) == nil)
        #expect(pulse(&activity, .promptSubmitted, at: 11 * 60) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, subagents: [], tasks: [BackgroundTask(id: "shell")]), at: 11 * 60 + 1) == nil)
        #expect(pulse(&activity, .backgroundTasksAreServers(["shell"]), at: 11 * 60 + 5) == .finished)
    }

    @Test func aStopWithoutAListKeepsASubagentThatStartedATask() {
        var activity = working(subagents: ["a", "b"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "b"), isBeingViewed: false, at: Self.start)
        #expect(activity.subagents.count == 1)
    }
}
