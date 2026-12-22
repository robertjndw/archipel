import Foundation
import Testing
@testable import ArchipelCore
#if canImport(WidgetKit)
import WidgetKit
#endif

struct WorkspaceActivityLifecycleTests {
    func running() -> WorkspaceActivityLifecycle {
        var lifecycle = WorkspaceActivityLifecycle()
        #expect(lifecycle.desire(true, canStart: true) == .start)
        lifecycle.started()
        return lifecycle
    }

    @Test func startsWhenThereIsSomethingToShow() {
        var lifecycle = WorkspaceActivityLifecycle()
        #expect(lifecycle.desire(false, canStart: true) == .none)
        #expect(lifecycle.desire(true, canStart: true) == .start)
        #expect(!lifecycle.isRunning)
    }

    @Test func updatesWhileRunningAndEndsWhenNothingIsLeft() {
        var lifecycle = running()
        #expect(lifecycle.desire(true, canStart: false) == .update)
        #expect(lifecycle.desire(false, canStart: true) == .end)
        #expect(!lifecycle.isRunning)
        #expect(lifecycle.desire(false, canStart: true) == .none)
    }

    @Test func inTheBackgroundTheStartWaitsForActivation() {
        var lifecycle = WorkspaceActivityLifecycle()
        #expect(lifecycle.desire(true, canStart: false) == .none)
        #expect(lifecycle.waitsForActivation)
        // Coming to the front alone does not do it: the app has to be made active first.
        #expect(lifecycle.desire(true, canStart: true) == .none)
        lifecycle.appBecameActive()
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }

    @Test func aFailedStartIsNotRetriedUntilActivation() {
        var lifecycle = WorkspaceActivityLifecycle()
        #expect(lifecycle.desire(true, canStart: true) == .start)
        lifecycle.startFailed()
        #expect(lifecycle.desire(true, canStart: true) == .none)
        // Not even after a new episode.
        #expect(lifecycle.desire(false, canStart: true) == .none)
        #expect(lifecycle.desire(true, canStart: true) == .none)
        lifecycle.appBecameActive()
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }

    @Test func aDismissedActivityStaysAwayForTheRestOfTheEpisode() {
        var lifecycle = running()
        lifecycle.endedBySystem()
        #expect(!lifecycle.isRunning)
        #expect(lifecycle.desire(true, canStart: true) == .none)
        lifecycle.appBecameActive()
        #expect(lifecycle.desire(true, canStart: true) == .none)
        // Nothing to show once, then something again: a new episode.
        #expect(lifecycle.desire(false, canStart: true) == .none)
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }

    @Test func anEndWeAskedForIsNotADismissal() {
        var lifecycle = running()
        #expect(lifecycle.desire(false, canStart: true) == .end)
        // The system reports the end we asked for too.
        lifecycle.endedBySystem()
        #expect(!lifecycle.isDismissed)
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }

    @Test func turningTheFeatureOnTriesAgain() {
        var lifecycle = running()
        lifecycle.endedBySystem()
        lifecycle.startFailed()
        // Off is nothing to show.
        #expect(lifecycle.desire(false, canStart: true) == .none)
        lifecycle.turnedOn()
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }

    @Test func nothingStartsDuringCleanup() {
        var lifecycle = WorkspaceActivityLifecycle()
        lifecycle.beginCleanup()
        #expect(lifecycle.desire(true, canStart: true) == .none)
        #expect(!lifecycle.waitsForActivation)
        lifecycle.finishCleanup()
        #expect(lifecycle.desire(true, canStart: true) == .start)
    }
}

struct WorkspaceActivityAnswersTests {
    let session = UUID()
    let request = SessionActivity.PendingRequest(reason: .permission, summary: "Run tests?", requester: .main)

    func subject(_ status: String = "needsAttention.permission", request: SessionActivity.PendingRequest? = nil, session: UUID? = nil) -> WorkspaceActivityAnswers.Subject {
        .init(sessionID: session ?? self.session, request: request ?? self.request, status: status)
    }

    @Test func theTokenStaysForTheSameSubject() {
        var answers = WorkspaceActivityAnswers()
        var minted = 0
        let mint = { minted += 1; return "t\(minted)" }
        #expect(answers.token(for: subject(), mint: mint) == "t1")
        #expect(answers.token(for: subject(), mint: mint) == "t1")
        #expect(answers.subject(answeredBy: session, token: "t1") == subject())
    }

    @Test func anotherRequestOrStatusMintsANewToken() {
        var answers = WorkspaceActivityAnswers()
        let first = answers.token(for: subject())!
        let other = answers.token(for: subject(request: .init(reason: .permission, summary: "Delete build?", requester: .main)))!
        #expect(other != first)
        #expect(answers.subject(answeredBy: session, token: first) == nil)
        let restatused = answers.token(for: subject("needsAttention.question", request: .init(reason: .permission, summary: "Delete build?", requester: .main)))!
        #expect(restatused != other)
        #expect(answers.subject(answeredBy: session, token: other) == nil)
    }

    @Test func aTokenOnlyAnswersItsOwnSession() {
        var answers = WorkspaceActivityAnswers()
        let token = answers.token(for: subject())!
        #expect(answers.subject(answeredBy: UUID(), token: token) == nil)
    }

    @Test func clearingAndSpendingRetireTheToken() {
        var answers = WorkspaceActivityAnswers()
        let token = answers.token(for: subject())!
        answers.spend("someone else's")
        #expect(answers.subject(answeredBy: session, token: token) != nil)
        answers.spend(token)
        #expect(answers.subject(answeredBy: session, token: token) == nil)
        // The same request afterwards is a new token, not the spent one.
        #expect(answers.token(for: subject()) != token)

        let again = answers.token(for: subject())!
        #expect(answers.token(for: nil) == nil)
        #expect(answers.subject(answeredBy: session, token: again) == nil)
    }
}

struct WorkspaceActivityLinkTests {
    @Test func roundTrips() {
        let id = UUID()
        let url = WorkspaceActivityLink.url(for: id)
        #expect(url.absoluteString == "archipel://session/\(id.uuidString)")
        #expect(WorkspaceActivityLink.sessionID(from: url) == id)
        #expect(WorkspaceActivityLink.sessionID(from: URL(string: "ARCHIPEL://Session/\(id.uuidString.lowercased())")!) == id)
    }

    @Test func rejectsOtherURLs() {
        let id = UUID().uuidString
        for string in ["https://session/\(id)", "archipel://run/\(id)", "archipel://session/", "archipel://session/nope", "archipel://session/\(id)/more"] {
            #expect(WorkspaceActivityLink.sessionID(from: URL(string: string)!) == nil, "\(string)")
        }
        #expect(WorkspaceActivityLink.isOurs(URL(string: "archipel://run/x")!))
        #expect(!WorkspaceActivityLink.isOurs(URL(string: "https://example.com")!))
    }

    #if canImport(WidgetKit)
    @Test func userActivityTypeMatchesWidgetKit() {
        #expect(WorkspaceActivityLink.userActivityType == NSUserActivityTypeLiveActivity)
    }
    #endif
}
