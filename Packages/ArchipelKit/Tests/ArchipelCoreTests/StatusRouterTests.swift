import Foundation
import Testing
@testable import ArchipelCore

/// Two sessions and a run in one worktree, changed one event at a time the way the app does it.
struct StatusRouterTests {
    private struct Scene {
        let a = makeSession("a"), b = makeSession("b"), run = UUID()
        let worktree: Worktree
        var router = StatusRouter()
        var activities: [UUID: SessionActivity] = [:]
        var isAppActive = false

        init() {
            var worktree = makeWorktree("w", sessions: [a, b])
            _ = worktree.openTab(.orchestrator(runID: run), pane: nil, preview: false)
            self.worktree = worktree
        }

        @discardableResult
        mutating func apply(_ event: AgentEvent, to id: UUID, isViewed: Bool = false) -> StatusRouter.Effects {
            let before = activities[id] ?? SessionActivity()
            var after = before
            after.apply(event, isBeingViewed: isViewed)
            activities[id] = after
            let isOver = if case .backgroundTasksEnded = event { true } else { false }
            return router.route(StatusRouter.Change(
                id: id, from: before, to: after, in: worktree, activities: activities,
                isViewed: isViewed, isAppActive: isAppActive, isOver: isOver
            ))
        }

        mutating func see(_ id: UUID) {
            activities[id]?.markViewed()
            router.seen(id)
        }

        mutating func comeBack() -> StatusPulse? {
            let glows = router.takeAwaitedGlows(in: [worktree], activities: activities)
            return glows.first?.glow
        }
    }

    // MARK: Notifications

    /// The glow is the worktree's and waits. Nothing else would ever name this session.
    @Test func aResultIsAnnouncedWhileAnotherSessionWorks() {
        for busy in [\Scene.b.id, \.run] {
            var scene = Scene()
            scene.isAppActive = true
            scene.apply(.promptSubmitted, to: scene.a.id)
            scene.apply(.promptSubmitted, to: scene[keyPath: busy])
            let first = scene.apply(.turnFinished(message: nil), to: scene.a.id)
            #expect(first.notifies)
            #expect(first.glow == nil)
            let last = scene.apply(.turnFinished(message: nil), to: scene[keyPath: busy])
            #expect(last.notifies)
            #expect(last.glow == .finished)
        }
    }

    @Test func aResultWithWorkOfItsOwnRunningWaitsForIt() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        #expect(!scene.apply(.turnFinished(message: nil, tasks: [BackgroundTask(id: "x")]), to: scene.a.id).notifies)
        #expect(scene.apply(.backgroundTasksEnded(["x"]), to: scene.a.id).notifies)
    }

    @Test func requestsFailuresAndExitsAreAnnouncedOnce() {
        let news: [AgentEvent] = [
            .attentionRequested(.permission, message: "ls"), .turnFailed(message: "API Error"),
            .processExited(code: 0), .processExited(code: 1), .startFailed(message: "Can't Start Claude Code"),
        ]
        for event in news {
            var scene = Scene()
            scene.apply(.promptSubmitted, to: scene.a.id)
            #expect(scene.apply(event, to: scene.a.id).notifies, "\(event)")
            #expect(!scene.apply(event, to: scene.a.id).notifies, "\(event)")
        }
    }

    @Test func launchesPromptsAndStoppedTurnsAreNotAnnounced() {
        var scene = Scene()
        for event in [AgentEvent.launched, .sessionStarted, .bell, .promptSubmitted, .activity, .turnInterrupted] {
            #expect(!scene.apply(event, to: scene.a.id).notifies, "\(event)")
        }
    }

    @Test func whatIsOnScreenIsNotAnnouncedButStaysUnread() {
        var scene = Scene()
        scene.isAppActive = true
        scene.apply(.promptSubmitted, to: scene.a.id)
        let effects = scene.apply(.turnFinished(message: nil), to: scene.a.id, isViewed: true)
        #expect(effects == .init(glow: .finished, notifies: false, outdatesNotification: true))
        #expect(scene.activities[scene.a.id]?.unread == true)
    }

    @Test func aSecondRequestTakesTheButtonsFromTheFirst() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        scene.apply(.attentionRequested(.permission, message: "ls"), to: scene.a.id)
        let second = scene.apply(.attentionRequested(.permission, message: "rm", namesCall: false), to: scene.a.id)
        #expect(second.notifies && second.outdatesNotification)
        #expect(!scene.apply(.bell, to: scene.a.id).outdatesNotification)
    }

    // MARK: Glows

    @Test func leavingAShellAfterAFailedCommandSetsNothingOff() {
        var scene = Scene()
        scene.isAppActive = true
        scene.apply(.launched, to: scene.a.id)
        let effects = scene.apply(.processExited(code: 1, isShell: true), to: scene.a.id, isViewed: true)
        #expect(effects.glow == nil && !effects.notifies)
    }

    @Test func aStoppedTurnReleasesTheGlowOfAnotherResultUnlessThatWasSeen() {
        for wasSeen in [false, true] {
            var scene = Scene()
            scene.isAppActive = true
            scene.apply(.promptSubmitted, to: scene.a.id)
            scene.apply(.promptSubmitted, to: scene.b.id)
            scene.apply(.turnFinished(message: nil), to: scene.a.id)
            if wasSeen { scene.see(scene.a.id) }
            let stop = scene.apply(.turnInterrupted, to: scene.b.id)
            #expect(stop.glow == (wasSeen ? nil : .finished))
            #expect(!stop.notifies)
        }
    }

    @Test func aGlowInTheBackgroundWaitsForTheUser() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        #expect(scene.apply(.turnFinished(message: nil), to: scene.a.id).glow == nil)
        #expect(scene.comeBack() == .finished)
        #expect(scene.comeBack() == nil)
    }

    @Test func theMostUrgentOfSeveralPlays() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        scene.apply(.attentionRequested(.permission, message: nil), to: scene.a.id)
        scene.apply(.promptSubmitted, to: scene.b.id)
        scene.apply(.turnFailed(message: nil), to: scene.b.id)
        #expect(scene.comeBack() == .needsInput)
    }

    @Test func aRequestAnsweredFromItsNotificationDoesNotGlow() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        scene.apply(.attentionRequested(.permission, message: nil), to: scene.a.id)
        scene.activities[scene.a.id]?.resolveRequest(to: .working)
        var other = scene
        #expect(scene.comeBack() == nil)
        // And doesn't hide what came of it.
        other.apply(.turnFinished(message: nil), to: other.a.id)
        #expect(other.comeBack() == .finished)
    }

    @Test func aResultThatWentBackToWorkOrWasReadDoesNotGlow() {
        var working = Scene()
        working.apply(.promptSubmitted, to: working.a.id)
        working.apply(.turnFinished(message: nil), to: working.a.id)
        var read = working
        working.apply(.promptSubmitted, to: working.b.id)
        #expect(working.comeBack() == nil)
        read.see(read.a.id)
        #expect(read.comeBack() == nil)
    }

    @Test func aWorktreeThatIsGoneIsForgotten() {
        var scene = Scene()
        scene.apply(.promptSubmitted, to: scene.a.id)
        scene.apply(.turnFinished(message: nil), to: scene.a.id)
        scene.router.forget(except: [])
        #expect(scene.comeBack() == nil)
    }

    /// A result that arrived before the machine was lost is different: it is complete, and stays.
    @Test func whatAMachineThatIsAwayLastDidIsNotNews() {
        var scene = Scene()
        scene.isAppActive = true
        var away = SessionActivity()
        away.isOutOfTouch = true
        scene.activities[scene.a.id] = away
        let asks = scene.apply(.attentionRequested(.permission, message: "Run make?"), to: scene.a.id)
        #expect(asks == StatusRouter.Effects(outdatesNotification: true))
        #expect(scene.activities[scene.a.id]?.statusDescription == "Last seen waiting for you")
        scene.apply(.promptSubmitted, to: scene.a.id)
        #expect(scene.activities[scene.a.id]?.statusDescription == "Last seen working")
        #expect(scene.apply(.turnFinished(message: nil), to: scene.a.id).notifies)
    }
}

struct StatusWordingTests {
    private func activity(after events: AgentEvent...) -> SessionActivity {
        var activity = SessionActivity()
        for event in events { activity.apply(event, isBeingViewed: false) }
        return activity
    }

    @Test func theDescriptionSaysWhatTheGlyphShows() {
        #expect(activity().statusDescription == nil)
        #expect(activity(after: .launched).statusDescription == "Starting")
        // At its first prompt, and after a turn the user stopped.
        #expect(activity(after: .launched, .sessionStarted).statusDescription == nil)
        #expect(activity(after: .promptSubmitted, .turnInterrupted).statusDescription == nil)
        #expect(activity(after: .promptSubmitted).statusDescription == "Working")
        #expect(activity(after: .attentionRequested(.permission, message: nil)).statusDescription == "Needs your approval")
        #expect(activity(after: .attentionRequested(.question, message: nil)).statusDescription == "Waiting for you")
        #expect(activity(after: .turnFinished(message: nil, tasks: [BackgroundTask(id: "x")])).statusDescription == "Working")
        #expect(activity(after: .turnFailed(message: nil)).statusDescription == "Stopped by an error")
        #expect(activity(after: .processExited(code: 0)).statusDescription == "Ended")
        #expect(activity(after: .processExited(code: 3)).statusDescription == "Exited with code 3")
        var finished = activity(after: .promptSubmitted, .turnFinished(message: nil))
        #expect(finished.statusDescription == "Finished, unread")
        finished.markViewed()
        #expect(finished.statusDescription == "Finished")
    }

    /// A chat is tried again in place, and its next start may report itself without a launch.
    @Test func aFailedStartIsAnErrorUntilAStartWorks() {
        var chat = activity(after: .launched, .startFailed(message: "Can't Start Claude Code"))
        #expect(chat.attention == .failed)
        #expect(chat.lastMessage == "Can't Start Claude Code")
        #expect(!chat.hasWorkInFlight)
        chat.apply(.sessionStarted, isBeingViewed: false)
        #expect(chat.statusDescription == nil)
        #expect(chat.attention == nil)
        // A turn that failed is not taken back by a session that reports itself late.
        var turn = activity(after: .promptSubmitted, .turnFailed(message: "API Error"))
        turn.apply(.sessionStarted, isBeingViewed: false)
        #expect(turn.attention == .failed)
    }
}
