import ACPKit
@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite
struct ChatHistoryTests {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func info(_ id: String, cwd: String = "/work/app", title: String? = "Title", minutesAgo: Int? = nil) -> SessionInfo {
        let updated = minutesAgo.map { base.addingTimeInterval(TimeInterval(-$0 * 60)).formatted(.iso8601) }
        return SessionInfo(sessionId: id, cwd: cwd, title: title, updatedAt: updated)
    }

    private func record(_ id: String, title: String? = "Title", minutesAgo: Int? = nil) -> ChatHistory.Record {
        ChatHistory.Record(id: id, title: title, updatedAt: minutesAgo.map { base.addingTimeInterval(TimeInterval(-$0 * 60)) })
    }

    /// Yields until `condition` holds. Bounded by turns, not by time.
    private func until(_ condition: () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("Condition never held")
    }

    // MARK: Mapping the agent's list

    @Test func keepsOnlyTheWorktreesConversations() {
        let records = ChatHistory.records(from: [
            info("a", cwd: "/work/app"),
            info("b", cwd: "/work/app/"),
            info("c", cwd: "/work/app/./"),
            info("d", cwd: "/work/other"),
            info("e", cwd: "/work/app/sub"),
        ], in: "/work/app/")
        #expect(Set(records.map(\.id)) == ["a", "b", "c"])
    }

    @Test func agentsAreToldAFolderWithoutItsTrailingSlash() {
        #expect(ChatHistory.agentFolder("/work/app/") == "/work/app")
        #expect(ChatHistory.agentFolder("/work/app") == "/work/app")
        #expect(ChatHistory.agentFolder("/") == "/")
        // Not resolved: the agent's own working directory is spelled this way too.
        #expect(ChatHistory.agentFolder("/private/tmp/app/") == "/private/tmp/app")
    }

    @Test func blankTitlesBecomeUntitled() {
        let records = ChatHistory.records(from: [info("a", title: "  Fix login \n"), info("b", title: "   "), info("c", title: nil)], in: "/work/app")
        #expect(records.map(\.title) == ["Fix login", nil, nil])
        let entries = ChatHistory.entries(from: records, current: nil, open: [])
        #expect(entries.map(\.title) == ["Fix login", ChatHistory.untitled, ChatHistory.untitled])
        #expect(entries.map(\.hasTitle) == [true, false, false])
    }

    @Test func newestFirstAndUndatedLast() {
        let records = ChatHistory.records(from: [
            info("undated1"), info("old", minutesAgo: 600), info("undated2"), info("new", minutesAgo: 1), info("mid", minutesAgo: 60),
        ], in: "/work/app")
        #expect(records.map(\.id) == ["new", "mid", "old", "undated1", "undated2"])
    }

    @Test func pagesMergeWithoutDuplicates() {
        let first = [record("a", minutesAgo: 1), record("b", minutesAgo: 5)]
        let second = [record("b", title: "Renamed", minutesAgo: 2), record("c", minutesAgo: 10)]
        let merged = ChatHistory.merging(second, into: first)
        #expect(merged.map(\.id) == ["a", "b", "c"])
        #expect(merged[1].title == "Renamed")
    }

    @Test func entriesMarkTheirOwnAndOtherTabsConversations() {
        let entries = ChatHistory.entries(from: [record("a"), record("b"), record("c")], current: "a", open: ["a", "b"])
        #expect(entries.map(\.isCurrent) == [true, false, false])
        #expect(entries.map(\.isOpenElsewhere) == [false, true, false])
        #expect(entries.map(\.isOpen) == [true, true, false])
    }

    @Test func searchMatchesEveryWordIgnoringCaseAndAccents() {
        let entries = ChatHistory.entries(from: [
            record("a", title: "Fix the login screen"), record("b", title: "Café menu layout"), record("c", title: nil),
        ], current: nil, open: [])
        #expect(ChatHistory.filter(entries, query: "").map(\.id) == ["a", "b", "c"])
        #expect(ChatHistory.filter(entries, query: "LOGIN fix").map(\.id) == ["a"])
        #expect(ChatHistory.filter(entries, query: "cafe").map(\.id) == ["b"])
        #expect(ChatHistory.filter(entries, query: "untitled").isEmpty)
    }

    // MARK: Loading

    @Test func aListIsFreshForAMinute() {
        let history = ChatHistory()
        let start = ContinuousClock.now
        #expect(history.needsRefresh(for: .panel, at: start))
        history.receive([record("a")], hasMore: false, replacing: true, at: start)
        #expect(!history.needsRefresh(for: .panel, at: start.advanced(by: .seconds(59))))
        #expect(!history.needsRefresh(for: .welcome, at: start.advanced(by: .seconds(59))))
        #expect(history.needsRefresh(for: .retry, at: start.advanced(by: .seconds(1))))
        #expect(history.needsRefresh(for: .panel, at: start.advanced(by: .seconds(60))))
    }

    @Test func invalidatingAsksAgainButKeepsTheRows() {
        let history = ChatHistory()
        let start = ContinuousClock.now
        history.receive([record("a")], hasMore: false, replacing: true, at: start)
        history.invalidate()
        #expect(history.needsRefresh(for: .panel, at: start))
        #expect(history.records.map(\.id) == ["a"])
    }

    @Test func aLaterPageDoesNotRenewTheList() {
        let history = ChatHistory()
        let start = ContinuousClock.now
        history.receive([record("a")], hasMore: true, replacing: true, at: start)
        history.receive([record("b")], hasMore: false, replacing: false, at: start.advanced(by: .seconds(50)))
        #expect(history.records.map(\.id) == ["a", "b"])
        #expect(history.needsRefresh(for: .panel, at: start.advanced(by: .seconds(60))))
    }

    @Test func aSearchLoadsPagesUntilTheEndOrTheLimit() {
        let history = ChatHistory()
        history.receive([record("a")], hasMore: true, replacing: true, at: .now)
        #expect(!history.shouldLoadMore(forQuery: ""))
        #expect(!history.shouldLoadMore(forQuery: "   "))
        #expect(history.shouldLoadMore(forQuery: "fix"))
        history.beginLoading()
        #expect(!history.shouldLoadMore(forQuery: "fix"))
        // Asking again by itself would go on for as long as the text stays.
        history.fail(.message("The cursor expired."))
        #expect(!history.shouldLoadMore(forQuery: "fix"))
        history.beginLoading()
        history.receive([record("a")], hasMore: true, replacing: true, at: .now)
        #expect(history.shouldLoadMore(forQuery: "fix"))
        let many = (0..<ChatHistory.searchLoadLimit).map { record("r\($0)") }
        history.receive(many, hasMore: true, replacing: false, at: .now)
        #expect(!history.shouldLoadMore(forQuery: "fix"))
    }

    @Test func failuresAreSortedByWhatTheViewsDo() {
        let name = "Claude Code"
        #expect(ChatHistory.failure(for: ChatSessionRequestError.unsupported, agentName: name) == .unsupported)
        #expect(ChatHistory.failure(for: ChatAgentServiceError.unsupported, agentName: name) == .unsupported)
        #expect(ChatHistory.failure(for: ACPError.rpc(JSONRPCError(code: JSONRPCError.methodNotFound, message: "nope")), agentName: name) == .unsupported)
        #expect(ChatHistory.failure(for: CancellationError(), agentName: name) == .cancelled)
        #expect(ChatHistory.failure(for: ChatAgentServiceError.cancelled, agentName: name) == .cancelled)
        #expect(ChatHistory.failure(for: ChatAgentServiceError.notInstalled, agentName: name) == .adapterMissing)
        let signIn = ChatHistory.LoadFailure.message("Sign in to Claude Code to see earlier conversations.")
        #expect(ChatHistory.failure(for: ACPError.rpc(JSONRPCError(code: JSONRPCError.authenticationRequired, message: "auth")), agentName: name) == signIn)
        #expect(ChatHistory.failure(for: ChatAgentServiceError.signInRequired(.signInRequired(agentName: name, methods: [])), agentName: name) == signIn)
        #expect(ChatHistory.failure(for: ChatSessionRequestError.timedOut, agentName: name) == .message("Claude Code didn't respond."))
        #expect(ChatHistory.failure(for: ChatAgentServiceError.failed("Broke."), agentName: name) == .message("Broke."))
    }

    @Test func unsupportedHidesTheFeatureAndNothingToListIsEmpty() {
        let history = ChatHistory()
        history.beginLoading()
        history.fail(.nothingToList)
        #expect(history.hasLoaded && history.records.isEmpty && history.phase == .idle)
        history.fail(.message("Broke."))
        #expect(history.phase == .failed("Broke."))
        history.fail(.unsupported)
        #expect(!history.isSupported)
    }

    @Test func aMissingAdapterIsAnEmptyListThatAsksForTheAdapterUntilAListArrives() {
        let history = ChatHistory()
        history.beginLoading()
        history.fail(.adapterMissing)
        #expect(history.hasLoaded && history.records.isEmpty && history.phase == .idle)
        #expect(history.needsAdapter)
        history.beginLoading()
        #expect(!history.needsAdapter)
        history.fail(.adapterMissing)
        history.receive([ChatHistory.Record(id: "a", title: "A", updatedAt: nil)], hasMore: false, replacing: true, at: .now)
        #expect(!history.needsAdapter)
    }

    // MARK: The blank chat rule

    @Test func onlyAChatWithNothingToLoseIsBlank() {
        let blank = ChatHistory.BlankCheck(hasUserMessage: false, isConversationConfirmed: false, isTurnRunning: false, hasQueuedPrompts: false, hasDraft: false)
        #expect(blank.isBlank)
        var check = blank
        check.hasUserMessage = true
        #expect(!check.isBlank)
        check = blank
        check.isConversationConfirmed = true
        #expect(!check.isBlank)
        check = blank
        check.isTurnRunning = true
        #expect(!check.isBlank)
        check = blank
        check.hasQueuedPrompts = true
        #expect(!check.isBlank)
        check = blank
        check.hasDraft = true
        #expect(!check.isBlank)
    }

    @Test func chatsFollowTheRule() {
        let fresh = ChatSession.preview(.empty)
        // Preview chats stand for a conversation that was restored, which is something to lose.
        #expect(!fresh.isBlankForHistory)
        fresh.isAgentSessionIDConfirmed = false
        #expect(fresh.isBlankForHistory)
        fresh.draft = "half a thought"
        #expect(!fresh.isBlankForHistory)
        let finished = ChatSession.preview(.finished)
        finished.isAgentSessionIDConfirmed = false
        #expect(!finished.isBlankForHistory)
    }

    // MARK: Deleting

    /// An undo window that ends when the test says so. A wait that starts after the end is over
    /// at once, so the test need not know when the timer began.
    private actor Window {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private var isEnded = false

        nonisolated var wait: @Sendable (Duration) async throws -> Void {
            { _ in await self.waitForEnd() }
        }

        private func waitForEnd() async {
            guard !isEnded else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func end() {
            isEnded = true
            for waiter in waiters { waiter.resume() }
            waiters = []
        }
    }

    /// Records the deletions sent to the agent and answers with `problem`.
    @MainActor
    private final class Agent {
        var deleted: [String] = []
        var problem: String?
    }

    private func makeHistory(window: Window, agent: Agent, open: Set<String> = []) -> ChatHistory {
        let history = ChatHistory(wait: window.wait)
        history.receive([record("a", minutesAgo: 1), record("b", minutesAgo: 2), record("c", minutesAgo: 3)], hasMore: false, replacing: true, at: .now)
        history.openConversations = open
        history.performDelete = { id in
            agent.deleted.append(id)
            return agent.problem
        }
        return history
    }

    @Test func deletingHidesTheRowAndUndoBringsItBack() async {
        let agent = Agent()
        let history = makeHistory(window: Window(), agent: agent)
        history.delete("b")
        #expect(history.entries(current: nil).map(\.id) == ["a", "c"])
        #expect(history.pendingDeletion?.record.id == "b")
        #expect(history.undoDelete())
        #expect(history.entries(current: nil).map(\.id) == ["a", "b", "c"])
        #expect(history.pendingDeletion == nil)
        #expect(!history.undoDelete())
        await Task.yield()
        #expect(agent.deleted.isEmpty)
    }

    @Test func theEndOfTheUndoWindowSendsTheDeletion() async throws {
        let window = Window()
        let agent = Agent()
        let history = makeHistory(window: window, agent: agent)
        history.delete("b")
        await window.end()
        // Not `until`: the end of the window comes from another actor, which may have to wait for a thread.
        try await waitUntil("the row is gone") { history.records.count == 2 }
        #expect(agent.deleted == ["b"])
        #expect(history.pendingDeletion == nil)
        #expect(history.entries(current: nil).map(\.id) == ["a", "c"])
        #expect(history.needsRefresh(for: .panel, at: .now))
    }

    @Test func closingThePanelSendsTheDeletionAtOnce() async {
        let agent = Agent()
        let history = makeHistory(window: Window(), agent: agent)
        history.delete("a")
        await history.commitPendingDeletion()?.value
        #expect(agent.deleted == ["a"])
        #expect(history.records.map(\.id) == ["b", "c"])
        #expect(!history.undoDelete())
    }

    @Test func aFailedDeletionRestoresTheRowAndSaysWhy() async {
        let agent = Agent()
        agent.problem = "Claude Code didn't respond."
        let history = makeHistory(window: Window(), agent: agent)
        history.delete("c")
        await history.commitPendingDeletion()?.value
        #expect(history.entries(current: nil).map(\.id) == ["a", "b", "c"])
        #expect(history.deletionError == "Claude Code didn't respond.")
        history.delete("b")
        #expect(history.deletionError == nil)
    }

    @Test func aSecondDeletionSendsTheFirst() async {
        let agent = Agent()
        let history = makeHistory(window: Window(), agent: agent)
        history.delete("a")
        history.delete("b")
        await until { agent.deleted == ["a"] && history.records.count == 2 }
        #expect(history.pendingDeletion?.record.id == "b")
        #expect(history.undoDelete())
        #expect(history.entries(current: nil).map(\.id) == ["b", "c"])
    }

    @Test func anUndoneDeletionIgnoresTheEndOfItsWindow() async {
        let window = Window()
        let agent = Agent()
        let history = makeHistory(window: window, agent: agent)
        history.delete("a")
        history.undoDelete()
        await window.end()
        for _ in 0..<100 { await Task.yield() }
        #expect(agent.deleted.isEmpty)
        #expect(history.records.count == 3)
    }

    @Test func onlyTheLatestDeletionOfAllListsCanBeUndone() async {
        let agent = Agent()
        let (first, second) = (makeHistory(window: Window(), agent: agent), makeHistory(window: Window(), agent: agent))
        first.delete("a", among: [first, second])
        second.delete("b", among: [first, second])
        #expect(first.pendingDeletion == nil && second.pendingDeletion?.record.id == "b")
        await until { agent.deleted == ["a"] }
        // One that is not taken off changes nothing about the last one.
        first.openConversations = ["c"]
        first.delete("c", among: [first, second])
        #expect(second.pendingDeletion?.record.id == "b")
    }

    // MARK: Deletions cut off by quitting

    @Test func whatTheAgentHasNotConfirmedIsKept() async {
        let agent = Agent()
        let history = makeHistory(window: Window(), agent: agent)
        var kept: [Set<String>] = []
        history.keepDeletions = { kept.append($0) }
        history.delete("a")
        #expect(kept == [["a"]])
        history.undoDelete()
        #expect(kept.last == [])
        history.delete("a")
        history.delete("b")
        #expect(kept.last == ["a", "b"])
        await history.commitPendingDeletion()?.value
        await until { kept.last == [] }
        #expect(Set(agent.deleted) == ["a", "b"])
    }

    @Test func aDeletionFromBeforeQuittingIsSentWithTheNextList() async {
        let agent = Agent()
        let history = ChatHistory(unfinishedDeletions: ["b", "gone", "open"])
        var kept: Set<String>?
        history.keepDeletions = { kept = $0 }
        history.performDelete = { agent.deleted.append($0); return nil }
        history.openConversations = ["open"]
        // No list, no word about what is in it.
        history.fail(.adapterMissing)
        #expect(kept == nil)
        history.receive([record("a"), record("b"), record("open")], hasMore: true, replacing: true, at: .now)
        #expect(history.entries(current: nil).map(\.id) == ["a", "open"])
        // May be on a later page.
        #expect(kept == ["b", "gone"])
        await until { agent.deleted == ["b"] && kept == ["gone"] }
        history.receive([record("c")], hasMore: false, replacing: false, at: .now)
        #expect(kept == [])
        #expect(agent.deleted == ["b"])
    }

    @Test func aRunsConversationsAreMarkedAndStay() {
        let history = makeHistory(window: Window(), agent: Agent())
        history.runConversations = ["b"]
        #expect(history.entries(current: nil).map(\.isInRun) == [false, true, false])
        #expect(history.entries(current: nil).map(\.isOpen) == [false, true, false])
        history.delete("b")
        #expect(history.pendingDeletion == nil)
    }

    @Test func openConversationsCannotBeDeleted() {
        let agent = Agent()
        let history = makeHistory(window: Window(), agent: agent, open: ["a"])
        history.delete("a")
        #expect(history.pendingDeletion == nil)
        history.canDelete = false
        history.delete("b")
        #expect(history.pendingDeletion == nil)
        history.delete("missing")
        #expect(history.pendingDeletion == nil)
    }
}
