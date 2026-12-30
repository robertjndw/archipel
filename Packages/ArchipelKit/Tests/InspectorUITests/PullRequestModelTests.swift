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

    @Test func describesAThread() {
        let comment = ReviewThread.Comment(author: "a", body: "b")
        let thread = ReviewThread(id: "T", path: "Sources/A.swift", line: 12, comments: [comment, comment, comment])
        #expect(thread.location == "Sources/A.swift:12")
        #expect(thread.shortLocation == "A.swift:12")
        #expect(thread.replyCount == 2)
        #expect(thread.isResolvable)
        let wholeFile = ReviewThread(path: "README.md", line: nil, comments: [])
        #expect(wholeFile.location == "README.md")
        #expect(wholeFile.replyCount == 0)
        #expect(!wholeFile.isResolvable)
    }
}

struct PullRequestOverviewTests {
    private func overview(
        _ statuses: [CICheck.Status], state: GitPullRequest.State = .open, base: String? = "main",
        mergeability: GitPullRequest.Mergeability = .unknown
    ) -> PullRequestOverview {
        PullRequestOverview(GitPullRequest(
            number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: state, isDraft: false, baseBranch: base,
            checks: statuses.enumerated().map { CICheck(name: "c\($0.offset)", status: $0.element) }, mergeability: mergeability
        ))
    }

    @Test func saysHowTheChecksAreDoing() {
        let cases: [([CICheck.Status], PullRequestOverview.Phase, String, String?)] = [
            ([], .noChecks, "No checks", nil),
            ([.pending], .running, "1 check running", nil),
            ([.pending, .pending, .passed], .running, "2 checks running", "1 passed"),
            ([.failed], .failing, "1 check failing", nil),
            ([.failed, .failed, .pending, .passed, .skipped], .failing, "2 checks failing", "1 running · 2 passed"),
            ([.passed], .passing, "All checks passed", "1 check"),
            ([.passed, .skipped], .passing, "All checks passed", "2 checks"),
        ]
        for (statuses, phase, title, detail) in cases {
            let overview = overview(statuses)
            #expect(overview.phase == phase)
            #expect(overview.title == title)
            #expect(overview.detail == detail)
        }
    }

    @Test func aReviewThatIsMissingShowsBesidePassedChecks() {
        func detail(_ decision: GitPullRequest.ReviewDecision?, _ checks: [CICheck], state: GitPullRequest.State = .open) -> String? {
            PullRequestOverview(GitPullRequest(
                number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: state, isDraft: false,
                checks: checks, reviewDecision: decision
            )).detail
        }
        let passed = [CICheck(name: "c", status: .passed)]
        #expect(detail(.changesRequested, passed) == "Changes requested · 1 check")
        #expect(detail(.reviewRequired, []) == "Review required")
        #expect(detail(.approved, passed) == "1 check")
        #expect(detail(.changesRequested, passed, state: .merged) == "All checks passed")
    }

    @Test func conflictsComeBeforeEveryCheckAndKeepTheChecksInTheDetail() {
        let cases: [([CICheck.Status], String?)] = [
            ([], nil),
            ([.passed, .skipped], "All checks passed"),
            ([.failed, .failed, .passed, .passed, .passed, .passed], "2 failed · 4 passed"),
            ([.pending, .passed], "1 running · 1 passed"),
            ([.failed, .pending], "1 failed · 1 running"),
        ]
        for (statuses, detail) in cases {
            let overview = overview(statuses, mergeability: .conflicting)
            #expect(overview.phase == .conflicts)
            #expect(overview.title == "Conflicts with main")
            #expect(overview.detail == detail)
        }
        #expect(overview([.failed], base: nil, mergeability: .conflicting).title == "Has conflicts")
        // The failing checks are still counted, for the ring and the rows.
        #expect(overview([.failed, .passed], mergeability: .conflicting).needingAttention.map(\.name) == ["c0"])
    }

    @Test func onlyAnOpenPullRequestShowsConflicts() {
        #expect(overview([.passed], mergeability: .mergeable).phase == .passing)
        #expect(overview([.failed], mergeability: .unknown).phase == .failing)
        #expect(overview([.passed], state: .merged, mergeability: .conflicting).phase == .merged)
        #expect(overview([.passed], state: .merged, mergeability: .conflicting).title == "Merged into main")
        #expect(overview([.failed], state: .closed, mergeability: .conflicting).phase == .closed)
    }

    @Test func aFinishedPullRequestSpeaksOfItselfFirst() {
        #expect(overview([.passed], state: .merged).title == "Merged into main")
        #expect(overview([.passed], state: .merged, base: nil).title == "Merged")
        #expect(overview([.passed], state: .merged).detail == "All checks passed")
        #expect(overview([.failed, .passed], state: .closed).title == "Closed without merging")
        #expect(overview([.failed, .passed], state: .closed).detail == "1 failed · 1 passed")
        #expect(overview([], state: .merged).detail == nil)
    }

    @Test func listsOnlyWhatNeedsSomeone() {
        let open = overview([.passed, .pending, .failed, .skipped])
        #expect(open.needingAttention.map(\.name) == ["c2", "c1"])
        #expect(open.settled.map(\.name) == ["c0", "c3"])
        let merged = overview([.passed, .failed], state: .merged)
        #expect(merged.needingAttention.isEmpty)
        #expect(merged.settled.map(\.name) == ["c1", "c0"])
    }

    @Test func failuresComeBeforeCommentsAsTheNextStep() {
        #expect(PullRequestNextStep(failedChecks: 2, comments: 3) == .fixChecks(2))
        #expect(PullRequestNextStep(failedChecks: 0, comments: 3) == .addressComments(3))
        #expect(PullRequestNextStep(failedChecks: 0, comments: 0) == nil)
    }

    @Test func conflictsComeBeforeFailuresAndComments() {
        #expect(PullRequestNextStep(hasConflicts: true, failedChecks: 2, comments: 3) == .resolveConflicts)
        #expect(PullRequestNextStep(hasConflicts: true, failedChecks: 0, comments: 0) == .resolveConflicts)
        #expect(PullRequestNextStep(hasConflicts: false, failedChecks: 2, comments: 3) == .fixChecks(2))
        #expect(PullRequestNextStep(hasConflicts: false, failedChecks: 0, comments: 0) == nil)
        #expect(PullRequestNextStep.resolveConflicts.title == "Resolve Conflicts")
    }

    @Test func theBottomBarSendsFeedbackWhileOpenAndOffersArchivingOnceMerged() {
        let menu = PullRequestSendMenu.direct(.newSession)
        #expect(PullRequestBottomBar(state: .open, step: .fixChecks(1), menu: menu, canArchive: false) == .nextStep(.fixChecks(1), menu))
        #expect(PullRequestBottomBar(state: .open, step: nil, menu: menu, canArchive: true) == nil)
        #expect(PullRequestBottomBar(state: .open, step: .fixChecks(1), menu: nil, canArchive: true) == nil)
        #expect(PullRequestBottomBar(state: .merged, step: nil, menu: nil, canArchive: true) == .archive)
        #expect(PullRequestBottomBar(state: .merged, step: nil, menu: nil, canArchive: false) == nil)
        #expect(PullRequestBottomBar(state: .closed, step: nil, menu: nil, canArchive: true) == nil)
        #expect(PullRequestBottomBar(state: .merged, step: nil, menu: nil, canArchive: false, canRemove: true) == .remove)
        #expect(PullRequestBottomBar(state: .open, step: nil, menu: nil, canArchive: false, canRemove: true) == nil)
    }

    @Test func aChangedCountKeepsTheBarsKind() {
        let menu = PullRequestSendMenu.direct(.newSession)
        let before = PullRequestBottomBar(state: .open, step: .fixChecks(2), menu: menu, canArchive: false)
        let after = PullRequestBottomBar(state: .open, step: .addressComments(1), menu: menu, canArchive: false)
        #expect(before?.kind == after?.kind)
        #expect(before?.kind != PullRequestBottomBar.Kind.archive)
    }

    @Test func aDurationNeedsAStartAndAnEnd() {
        let start = Date(timeIntervalSince1970: 1_000)
        func text(_ started: Date?, _ completed: Date?) -> String? {
            CICheck(name: "a", status: .passed, startedAt: started, completedAt: completed).durationText
        }
        #expect(text(start, start.addingTimeInterval(134)) != nil)
        #expect(text(start, start) == nil)
        #expect(text(start, nil) == nil)
        #expect(text(nil, start) == nil)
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

    @Test func aRememberedPullRequestListsItsThreadsBeforeLoading() async {
        let memory = ReviewThreadMemory()
        var answer = threads
        let source = ReviewThreadSource(load: { _ in answer }, resolve: { _, _ in }, memory: memory)
        let first = ReviewThreadsModel(source: source, showing: request)
        #expect(first.threads == nil)
        await first.load(request)
        _ = await first.resolve(threads[0], of: request)

        let second = ReviewThreadsModel(source: source, showing: request)
        #expect(second.threads?.map(\.id) == ["B", "C"])
        answer = []
        await second.load(request)
        #expect(ReviewThreadsModel(source: source, showing: request).threads == [])

        let other = GitPullRequest(number: 2, url: URL(string: "https://github.com/o/r/pull/2")!, title: "T", state: .open, isDraft: false)
        #expect(ReviewThreadsModel(source: source, showing: other).threads == nil)
    }

    @Test func outdatedThreadsAreCountedAndNotListed() async {
        let threads = [
            ReviewThread(id: "a", path: "a", line: 1, comments: []),
            ReviewThread(id: "b", path: "b", line: 1, isOutdated: true, comments: []),
        ]
        let request = GitPullRequest(number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: .open, isDraft: false)
        let model = ReviewThreadsModel(source: ReviewThreadSource(load: { _ in threads }, resolve: { _, _ in }))
        await model.load(request)
        #expect(model.threads?.map(\.id) == ["a"])
        #expect(model.outdatedCount == 1)
        #expect(await model.resolve(threads[0], of: request) == nil)
        #expect(model.threads == [])
        #expect(model.outdatedCount == 1)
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

@MainActor
struct ConflictsModelTests {
    private func request(_ mergeability: GitPullRequest.Mergeability = .conflicting, state: GitPullRequest.State = .open) -> GitPullRequest {
        GitPullRequest(
            number: 1, url: URL(string: "https://github.com/o/r/pull/1")!, title: "T", state: state, isDraft: false,
            baseBranch: "main", mergeability: mergeability
        )
    }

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
        var loads = 0
        var fails = false
        var gated = false
    }

    @Test func loadsAndKeepsFilesWhenALaterLoadFails() async {
        let calls = Calls()
        let model = ConflictsModel(source: ConflictSource(load: { _ in
            if calls.fails { throw GitError(message: "offline") }
            return ["a.swift", "b/c.swift"]
        }))
        #expect(model.files == nil)
        await model.load(request())
        #expect(model.files == ["a.swift", "b/c.swift"])
        #expect(model.loadError == nil)
        #expect(!model.isLoading)

        calls.fails = true
        await model.load(request())
        #expect(model.files == ["a.swift", "b/c.swift"])
        #expect(model.loadError == "offline")
        #expect(!model.isLoading)

        calls.fails = false
        await model.load(request())
        #expect(model.loadError == nil)
    }

    @Test func theNewestLoadWins() async {
        let gate = Gate()
        let calls = Calls()
        calls.gated = true
        let model = ConflictsModel(source: ConflictSource(load: { _ in
            if calls.gated {
                await gate.wait()
                return ["old.swift"]
            }
            return ["new.swift"]
        }))
        let slowLoad = Task { await model.load(request()) }
        while !gate.isWaiting { await Task.yield() }
        calls.gated = false
        await model.load(request())
        #expect(model.files == ["new.swift"])
        gate.open()
        await slowLoad.value
        #expect(model.files == ["new.swift"])
        #expect(!model.isLoading)
    }

    @Test func withoutConflictsItForgetsTheFilesAndAsksNothing() async {
        let calls = Calls()
        let model = ConflictsModel(source: ConflictSource(load: { _ in
            calls.loads += 1
            return ["a.swift"]
        }))
        await model.load(request())
        #expect(calls.loads == 1)
        await model.load(request(.mergeable))
        await model.load(request(.unknown))
        await model.load(request(.conflicting, state: .merged))
        #expect(calls.loads == 1)
        #expect(model.files == nil)
        #expect(model.loadError == nil)
    }

    @Test func aCancelledLoadIsNoError() async {
        let model = ConflictsModel(source: ConflictSource(load: { _ in throw CancellationError() }))
        await model.load(request())
        #expect(model.loadError == nil)
        #expect(model.files == nil)
    }
}
