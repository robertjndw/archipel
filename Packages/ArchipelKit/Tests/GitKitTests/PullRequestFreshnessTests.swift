import Foundation
import Testing
@testable import GitKit

struct PullRequestFreshnessTests {
    @Test func noneOnAPushedBranchIsAskedAgainBeforeAFoundPullRequest() {
        let age = Duration.seconds(90)
        let poll = Duration.seconds(300)
        #expect(PullRequestFreshness.isDue(.none, age: age, hasUpstream: true, requestedAge: poll))
        #expect(!PullRequestFreshness.isDue(.found(checksPending: false), age: age, hasUpstream: true, requestedAge: poll))
    }

    @Test func unpushedBranchWaitsForTheLongInterval() {
        let poll = Duration.seconds(300)
        #expect(!PullRequestFreshness.isDue(.none, age: .seconds(90), hasUpstream: false, requestedAge: poll))
        #expect(PullRequestFreshness.isDue(.none, age: .seconds(300), hasUpstream: false, requestedAge: poll))
    }

    @Test func firstFailureIsRetriedSoonRepeatedOnesSlowly() {
        let poll = Duration.seconds(300)
        #expect(PullRequestFreshness.isDue(.failed(repeatedly: false), age: .seconds(60), hasUpstream: true, requestedAge: poll))
        #expect(!PullRequestFreshness.isDue(.failed(repeatedly: false), age: .seconds(10), hasUpstream: true, requestedAge: poll))
        #expect(!PullRequestFreshness.isDue(.failed(repeatedly: true), age: .seconds(60), hasUpstream: true, requestedAge: poll))
    }

    @Test func callerLimitWinsWhenShorter() {
        #expect(PullRequestFreshness.isDue(.found(checksPending: false), age: .seconds(31), hasUpstream: true, requestedAge: .seconds(30)))
        #expect(PullRequestFreshness.isDue(.found(checksPending: false), age: .zero, hasUpstream: true, requestedAge: .zero))
    }

    @Test func pendingChecksAreAskedForSoonerThanAFinishedPullRequest() {
        let poll = Duration.seconds(300)
        #expect(PullRequestFreshness.isDue(.found(checksPending: true), age: .seconds(30), hasUpstream: true, requestedAge: poll))
        #expect(!PullRequestFreshness.isDue(.found(checksPending: true), age: .seconds(20), hasUpstream: true, requestedAge: poll))
        #expect(!PullRequestFreshness.isDue(.found(checksPending: false), age: .seconds(30), hasUpstream: true, requestedAge: poll))
    }

    @Test func onlyOpenPullRequestsWithRunningChecksCountAsPending() {
        func lookup(_ state: GitPullRequest.State, _ statuses: [CICheck.Status]) -> PullRequestLookup {
            let checks = statuses.enumerated().map { CICheck(name: "c\($0.offset)", status: $0.element) }
            let pr = GitPullRequest(number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "t", state: state, isDraft: false, checks: checks)
            return PullRequestLookup(branch: "b", pullRequest: pr, checkedAt: .now)
        }
        #expect(lookup(.open, [.passed, .pending]).answer == .found(checksPending: true))
        #expect(lookup(.open, [.failed, .pending]).answer == .found(checksPending: false))
        #expect(lookup(.open, [.passed]).answer == .found(checksPending: false))
        #expect(lookup(.open, []).answer == .found(checksPending: false))
        #expect(lookup(.merged, [.pending]).answer == .found(checksPending: false))
    }
}
