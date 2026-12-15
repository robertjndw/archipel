import Foundation
import GitKit
import Testing
@testable import InspectorUI

struct InspectorTabsTests {
    @Test func offersThePullRequestTabOnlyWithAPullRequest() {
        #expect(InspectorTabs(stored: .files, hasPullRequest: false).available == [.files, .changes])
        #expect(InspectorTabs(stored: .files, hasPullRequest: true).available == [.files, .changes, .pullRequest])
    }

    @Test func aStoredPullRequestTabShowsChangesUntilThereIsOne() {
        #expect(InspectorTabs(stored: .pullRequest, hasPullRequest: false).shown == .changes)
        #expect(InspectorTabs(stored: .pullRequest, hasPullRequest: true).shown == .pullRequest)
        #expect(InspectorTabs(stored: .files, hasPullRequest: false).shown == .files)
        #expect(InspectorTabs(stored: .changes, hasPullRequest: true).shown == .changes)
    }
}

struct PullRequestSendMenuTests {
    private let one = PullRequestAgentTarget(id: UUID(), title: "Claude Code", symbolName: "sparkle")
    private let two = PullRequestAgentTarget(id: UUID(), title: "Codex", symbolName: "terminal")

    private func actions(_ targets: [PullRequestAgentTarget], newSession: String? = "New Claude Session") -> PullRequestActions {
        PullRequestActions(
            agentTargets: targets, newSessionTitle: newSession, isSendingFeedback: false,
            send: { _, _, _ in }, openURL: { _ in }, openFileAtLine: { _, _ in }
        )
    }

    private func pullRequest(_ state: GitPullRequest.State, isDraft: Bool = false) -> GitPullRequest {
        GitPullRequest(number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: state, isDraft: isDraft)
    }

    @Test func oneSessionGetsItDirectly() {
        #expect(PullRequestSendMenu(targets: [one], newSessionTitle: "New Claude Session") == .direct(.session(one.id)))
        #expect(PullRequestSendMenu(targets: [one], newSessionTitle: nil) == .direct(.session(one.id)))
    }

    @Test func withoutSessionsTheDefaultAgentStartsIfItTakesPrompts() {
        #expect(PullRequestSendMenu(targets: [], newSessionTitle: "New Claude Session") == .direct(.newSession))
        #expect(PullRequestSendMenu(targets: [], newSessionTitle: nil) == nil)
    }

    @Test func severalSessionsMakeTheUserChoose() {
        #expect(PullRequestSendMenu(targets: [one, two], newSessionTitle: "New Claude Session") == .choose(targets: [one, two], newSessionTitle: "New Claude Session"))
        #expect(PullRequestSendMenu(targets: [one, two], newSessionTitle: nil) == .choose(targets: [one, two], newSessionTitle: nil))
    }

    @Test func onlyAnOpenPullRequestWithActionsTakesFeedback() {
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.open), actions: actions([one])) == .direct(.session(one.id)))
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.open, isDraft: true), actions: actions([one])) != nil)
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.merged), actions: actions([one])) == nil)
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.closed), actions: actions([one])) == nil)
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.open), actions: nil) == nil)
        #expect(PullRequestSendMenu(pullRequest: pullRequest(.open), actions: actions([], newSession: nil)) == nil)
    }
}

struct PullRequestChecksTests {
    private func check(_ name: String, _ status: CICheck.Status) -> CICheck {
        CICheck(name: name, workflow: "CI", status: status)
    }

    @Test func sortsFailuresThenRunningThenTheRestKeepingTheHostsOrder() {
        let checks = [
            check("a", .passed), check("b", .failed), check("c", .skipped), check("d", .pending),
            check("e", .failed), check("f", .passed), check("g", .pending),
        ]
        #expect(PullRequestChecks.sorted(checks).map(\.name) == ["b", "e", "d", "g", "a", "c", "f"])
        #expect(PullRequestChecks.sorted([]).isEmpty)
    }

    @Test func summarizesWhatNeedsAttention() {
        #expect(PullRequestChecks.summary([]) == nil)
        #expect(PullRequestChecks.summary([check("a", .passed), check("b", .skipped)]) == "All passed")
        #expect(PullRequestChecks.summary([check("a", .failed), check("b", .failed), check("c", .passed), check("d", .skipped)]) == "2 failing · 2 passed")
        #expect(PullRequestChecks.summary([check("a", .pending), check("b", .pending), check("c", .pending)]) == "3 running")
        #expect(PullRequestChecks.summary([check("a", .failed), check("b", .pending), check("c", .passed)]) == "1 failing · 1 running · 1 passed")
        #expect(PullRequestChecks.summary([check("a", .failed)]) == "1 failing")
    }

    @Test func describesAThread() {
        let comment = ReviewThread.Comment(author: "a", body: "b")
        let thread = ReviewThread(id: "T", path: "Sources/A.swift", line: 12, comments: [comment, comment, comment])
        #expect(thread.location == "Sources/A.swift:12")
        #expect(thread.replyCount == 2)
        #expect(thread.isResolvable)
        let wholeFile = ReviewThread(path: "README.md", line: nil, comments: [])
        #expect(wholeFile.location == "README.md")
        #expect(wholeFile.replyCount == 0)
        #expect(!wholeFile.isResolvable)
    }
}

@MainActor
struct ReviewThreadsModelTests {
    private let request = GitPullRequest(number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: .open, isDraft: false)
    private let threads = [
        ReviewThread(id: "A", path: "a.swift", line: 1, comments: []),
        ReviewThread(id: "B", path: "b.swift", line: 2, comments: []),
        ReviewThread(id: "C", path: "c.swift", line: 3, comments: []),
    ]

    /// Holds a load until the test lets it go.
    @MainActor
    private final class Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { continuation != nil }
        func wait() async { await withCheckedContinuation { continuation = $0 } }
        func open() {
            continuation?.resume()
            continuation = nil
        }
    }

    @MainActor
    private final class Calls {
        var resolved: [String] = []
    }

    @Test func loadsAndKeepsThreadsWhenALaterLoadFails() async {
        var fails = false
        let threads = threads
        let model = ReviewThreadsModel(source: ReviewThreadSource(
            load: { _ in
                if fails { throw GitError(message: "offline") }
                return threads
            },
            resolve: { _, _ in }
        ))
        #expect(model.threads == nil)
        await model.load(request)
        #expect(model.threads == threads)
        #expect(model.loadError == nil)
        #expect(!model.isLoading)

        fails = true
        await model.load(request)
        #expect(model.threads == threads)
        #expect(model.loadError == "offline")

        fails = false
        await model.load(request)
        #expect(model.loadError == nil)
    }

    @Test func resolvingRemovesTheThread() async {
        let calls = Calls()
        let threads = threads
        let model = ReviewThreadsModel(source: ReviewThreadSource(
            load: { _ in threads },
            resolve: { thread, _ in calls.resolved.append(thread.id) }
        ))
        await model.load(request)
        let problem = await model.resolve(threads[1], of: request)
        #expect(problem == nil)
        #expect(model.threads?.map(\.id) == ["A", "C"])
        #expect(calls.resolved == ["B"])
    }

    @Test func aRefusedResolveBringsTheThreadBackInPlace() async {
        let threads = threads
        let model = ReviewThreadsModel(source: ReviewThreadSource(
            load: { _ in threads },
            resolve: { _, _ in throw GitError(message: "no permission") }
        ))
        await model.load(request)
        let problem = await model.resolve(threads[1], of: request)
        #expect(model.threads == threads)
        #expect(problem?.contains("b.swift:2") == true)
        #expect(problem?.contains("no permission") == true)
    }

    @Test func aThreadWithoutAnIDIsLeftAlone() async {
        let calls = Calls()
        let anonymous = ReviewThread(path: "x.swift", line: 1, comments: [])
        let model = ReviewThreadsModel(source: ReviewThreadSource(
            load: { _ in [anonymous] },
            resolve: { thread, _ in calls.resolved.append(thread.id) }
        ))
        await model.load(request)
        #expect(await model.resolve(anonymous, of: request) == nil)
        #expect(model.threads == [anonymous])
        #expect(calls.resolved.isEmpty)
    }

    @Test func aLoadThatStartedBeforeTheResolveDoesNotBringTheThreadBack() async {
        let gate = Gate()
        var gated = false
        let threads = threads
        let model = ReviewThreadsModel(source: ReviewThreadSource(
            load: { _ in
                if gated { await gate.wait() }
                return threads
            },
            resolve: { _, _ in }
        ))
        await model.load(request)
        gated = true
        let slowLoad = Task { await model.load(request) }
        while !gate.isWaiting { await Task.yield() }
        #expect(await model.resolve(threads[0], of: request) == nil)
        gate.open()
        await slowLoad.value
        #expect(model.threads?.map(\.id) == ["B", "C"])
    }
}
