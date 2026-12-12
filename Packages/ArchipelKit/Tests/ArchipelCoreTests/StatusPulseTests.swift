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
    private func pulse(_ activity: inout SessionActivity, _ event: AgentEvent, siblings: [SessionActivity] = [], at offset: TimeInterval = 0) -> StatusPulse? {
        let before = activity
        activity.apply(event, isBeingViewed: false, at: Self.start + offset)
        return StatusPulse.kind(from: before, to: activity, siblings: siblings)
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
        #expect(pulse(&activity, .turnFinished(message: nil, backgroundTasks: 0, subagents: ["a"], tasks: []), at: 1) == nil)
        #expect(pulse(&activity, .subagentActivity(id: "a", startedTask: "shell"), at: 10) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: ["shell"]), at: 20) == nil)
        #expect(activity.subagents.count == 1)
        #expect(pulse(&activity, .promptSubmitted, at: 21) == nil)
        #expect(pulse(&activity, .turnFinished(message: "Still waiting", backgroundTasks: 1, subagents: [], tasks: ["shell"]), at: 22) == nil)
        #expect(activity.showsProgress)
        #expect(!activity.unread)

        // The shell ends, Claude starts the subagent again, and it reports for good.
        #expect(pulse(&activity, .subagentStarted(id: "a"), at: 60) == nil)
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: []), at: 70) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .promptSubmitted, at: 71) == nil)
        #expect(pulse(&activity, .turnFinished(message: "Done", backgroundTasks: 0, subagents: [], tasks: []), at: 80) == .finished)
    }

    @Test func aSubagentStoppingBesideSomeoneElsesShellIsDone() {
        var activity = working(subagents: ["a"])
        #expect(pulse(&activity, .subagentFinished(id: "a", runningTasks: ["dev-server"]), at: 10) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, backgroundTasks: 1, subagents: [], tasks: ["dev-server"]), at: 20) == .finished)
    }

    @Test func aWaitingSubagentWhoseShellIsGoneAtTheTurnEndIsDropped() {
        var activity = working(subagents: ["a"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a", runningTasks: ["shell"]), isBeingViewed: false, at: Self.start)
        #expect(pulse(&activity, .turnFinished(message: nil, backgroundTasks: 0, subagents: [], tasks: []), at: 5) == .finished)
        #expect(activity.subagents.count == 0)
    }

    /// What it left running may be a dev server, which never ends.
    @Test func aWaitingSubagentExpiresLikeAnyOther() {
        var activity = working(subagents: ["a"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a", runningTasks: ["shell"]), isBeingViewed: false, at: Self.start)
        // Turn ends in between do not keep it alive.
        #expect(pulse(&activity, .turnFinished(message: nil, backgroundTasks: 1, subagents: [], tasks: ["shell"]), at: 9 * 60) == nil)
        #expect(pulse(&activity, .promptSubmitted, at: 11 * 60) == nil)
        #expect(activity.subagents.count == 0)
        #expect(pulse(&activity, .turnFinished(message: nil, backgroundTasks: 1, subagents: [], tasks: ["shell"]), at: 11 * 60 + 1) == .finished)
    }

    @Test func aStopWithoutAListKeepsASubagentThatStartedATask() {
        var activity = working(subagents: ["a", "b"])
        activity.apply(.subagentActivity(id: "a", startedTask: "shell"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "a"), isBeingViewed: false, at: Self.start)
        activity.apply(.subagentFinished(id: "b"), isBeingViewed: false, at: Self.start)
        #expect(activity.subagents.count == 1)
    }
}
