import Testing
@testable import ArchipelCore

struct OngoingWorkTests {
    private var working: SessionActivity {
        var activity = SessionActivity()
        activity.apply(.launched, isBeingViewed: false)
        activity.apply(.promptSubmitted, isBeingViewed: false)
        return activity
    }

    @Test func idleSessionsAndFinishedRunsAreNoWork() {
        var work = OngoingWork()
        work.addSession(titled: "Shell", activity: SessionActivity(), foregroundCommand: { nil }, isUnseenAtWork: { false })
        work.addRun(isActive: false)
        #expect(work.isEmpty)
    }

    /// Its status alone says nothing about any of these.
    @Test func workNoStatusReportsCounts() {
        var work = OngoingWork()
        work.addSession(titled: "Shell", activity: SessionActivity(), foregroundCommand: { "npm run dev" }, isUnseenAtWork: { false })
        work.addSession(titled: "Far away", activity: SessionActivity(), foregroundCommand: { nil }, isUnseenAtWork: { true })
        work.addRun(isActive: true)

        #expect(work.commands == ["npm run dev"])
        #expect(work.unseen == 1)
        #expect(work.agents == 1)
        #expect(work.sessions.map(\.title) == ["Shell", "Far away"])
    }

    @Test func aWorkingAgentIsNotAlsoAskedForItsCommand() {
        var work = OngoingWork()
        work.addSession(titled: "Claude", activity: working, foregroundCommand: {
            Issue.record("The status already says it works.")
            return "claude"
        }, isUnseenAtWork: { true })
        #expect(work.agents == 1)
        #expect(work.commands.isEmpty)
        #expect(work.unseen == 0)
    }

    @Test func aPausedRunIsNotAtWorkButStillSomethingToLose() {
        var work = OngoingWork()
        work.addRun(isActive: true, isAtWork: false)
        work.addRun(isActive: false, isAtWork: false)
        #expect(work.agents == 0)
        #expect(work.restingRuns == 1)
        #expect(!work.isEmpty)
    }

    @Test func severalWorktreesAddUpAndNameACommandOnce() {
        var first = OngoingWork()
        first.addSession(titled: "One", activity: working, foregroundCommand: { nil }, isUnseenAtWork: { false })
        first.addSession(titled: "Two", activity: SessionActivity(), foregroundCommand: { "make" }, isUnseenAtWork: { false })
        var second = OngoingWork()
        second.addSession(titled: "Three", activity: SessionActivity(), foregroundCommand: { "make" }, isUnseenAtWork: { false })
        second.addRun(isActive: true)
        first.add(second)

        #expect(first.agents == 2)
        #expect(first.commands == ["make"])
        #expect(first.sessions.count == 3)
    }

    @Test func workOnAMachineThatIsAwayMayStillGoOn() {
        var activity = working
        activity.isOutOfTouch = true
        var work = OngoingWork()
        work.addSession(titled: "One", activity: activity, foregroundCommand: { nil }, isUnseenAtWork: { false })
        #expect(work.agents == 0 && work.unseen == 1)
    }
}
