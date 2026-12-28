import ACPKit
import Foundation
import Observation

/// An agent's earlier conversations in one worktree, as the chat views show them: the recent ones
/// under the welcome and all of them in the history panel. The host may show them in a list of
/// its own as well, next to other agents'.
///
/// The app owns it and fills it, from a chat's connection or a `ChatAgentService`, and shares one
/// between the chat tabs of the same agent and worktree. The views only read it and ask through
/// `ChatViewActions.History`. Whether a conversation is the one a tab shows depends on the tab, so
/// `entries(current:)` takes that from the view.
///
/// Deleting is undoable for `undoWindow`: the row goes at once, and the agent is only asked once
/// the window has passed or `commitPendingDeletion()` is called, which whoever shows the
/// list does as it closes.
@MainActor @Observable
public final class ChatHistory {
    /// One conversation as the agent listed it.
    public struct Record: Identifiable, Equatable, Sendable {
        public var id: String
        /// Nil when the agent gave none, or only white space.
        public var title: String?
        public var updatedAt: Date?

        public init(id: String, title: String?, updatedAt: Date?) {
            self.id = id
            self.title = title
            self.updatedAt = updatedAt
        }
    }

    /// A conversation as one tab shows it.
    public struct Entry: Identifiable, Equatable, Sendable {
        public var id: String
        /// The agent's title, or `ChatHistory.untitled`.
        public var title: String
        public var hasTitle: Bool
        public var updatedAt: Date?
        /// The conversation of the tab that shows the list.
        public var isCurrent: Bool
        /// Open in another tab of the app.
        public var isOpenElsewhere: Bool
        /// Held by an orchestrated run, which goes back to it.
        public var isInRun: Bool

        /// A conversation open in any tab, a run's included, is never offered for deletion: the
        /// agent would lose it under a chat that still works on it.
        public var isOpen: Bool { isCurrent || isOpenElsewhere || isInRun }

        public init(
            id: String, title: String, hasTitle: Bool = true, updatedAt: Date?, isCurrent: Bool = false, isOpenElsewhere: Bool = false, isInRun: Bool = false
        ) {
            self.id = id
            self.title = title
            self.hasTitle = hasTitle
            self.updatedAt = updatedAt
            self.isCurrent = isCurrent
            self.isOpenElsewhere = isOpenElsewhere
            self.isInRun = isInRun
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        /// The text is for the user.
        case failed(String)
    }

    /// What asked for the list, which decides where it may come from.
    public enum Trigger: Equatable, Sendable {
        /// The welcome of a ready chat appeared. Only a connection that is open already is asked,
        /// since a welcome is no reason to start an agent.
        case welcome
        /// The user opened the panel, or the host's own list.
        case panel
        /// The user asked again after a failure. Ignores the cache.
        case retry
    }

    /// Why a load did not bring a list, sorted by what the views do about it.
    public enum LoadFailure: Equatable, Sendable {
        /// The agent does not list conversations: the feature goes away.
        case unsupported
        /// Nobody waits for the answer any more.
        case cancelled
        /// There cannot be anything to list.
        case nothingToList
        /// The agent's chat adapter was never installed, so there is no way to ask it. The host can
        /// offer to install it.
        case adapterMissing
        case message(String)
    }

    /// A deletion that can still be undone.
    public struct PendingDeletion: Equatable, Sendable {
        public var record: Record

        public var title: String { record.title ?? ChatHistory.untitled }
    }

    public nonisolated static let untitled = String(localized: "Untitled conversation")
    /// How long a list is good for before opening the panel asks again.
    public static let freshness: Duration = .seconds(60)
    public static let defaultUndoWindow: Duration = .seconds(5)
    /// While a search is typed, pages are fetched until the agent has no more or this many
    /// conversations are loaded, whichever comes first.
    public static let searchLoadLimit = 500

    /// Newest first, conversations without a time last.
    public private(set) var records: [Record] = []
    public private(set) var phase: Phase = .idle
    public var hasFailed: Bool { if case .failed = phase { true } else { false } }
    /// The agent has another page.
    public private(set) var hasMore = false
    /// There are older conversations, and whoever listed these can't be asked for them any more.
    public private(set) var isCut = false
    /// Whether a list ever came back. Until then the views show the loading state, not "empty".
    public private(set) var hasLoaded = false
    /// The last load found no chat adapter to ask. Cleared by the next list that arrives.
    public private(set) var needsAdapter = false
    /// Whether the agent lists conversations. The views hide every way in while this is false.
    public var isSupported: Bool
    public var canDelete: Bool
    /// Ids of the conversations open in a tab of the app, the asking one included.
    public var openConversations: Set<String> = []
    /// Ids of the conversations that runs of the app still need.
    public var runConversations: Set<String> = []
    public private(set) var pendingDeletion: PendingDeletion?
    /// Why the last deletion failed, until the next one or until dismissed.
    public private(set) var deletionError: String?
    /// Deletions sent to the agent and not answered yet. Their rows stay away meanwhile.
    public private(set) var deleting: Set<String> = []
    /// Deletions from an earlier run of the app that the agent never confirmed. Their rows stay away,
    /// and the agent is asked again once its list arrives.
    private var leftovers: Set<String>

    /// Asks the agent to delete a conversation; returns what to tell the user when it could not.
    /// Nil hook: the row is only taken away here.
    @ObservationIgnored public var performDelete: (@MainActor (String) async -> String?)?
    /// Told all deletions the agent has not confirmed, whenever they change, so that they outlive the
    /// app: pass them to the next `init`.
    @ObservationIgnored public var keepDeletions: (@MainActor (Set<String>) -> Void)?

    @ObservationIgnored private var loadedAt: ContinuousClock.Instant?
    @ObservationIgnored private let undoWindow: Duration
    @ObservationIgnored private let wait: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var deletionTimer: Task<Void, Never>?
    @ObservationIgnored private var deletionGeneration = 0

    /// `wait` stands in for `Task.sleep` in tests, so the undo window can pass on command.
    public init(
        isSupported: Bool = true, canDelete: Bool = true, unfinishedDeletions: Set<String> = [],
        undoWindow: Duration = ChatHistory.defaultUndoWindow,
        wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.isSupported = isSupported
        self.canDelete = canDelete
        leftovers = unfinishedDeletions
        self.undoWindow = undoWindow
        self.wait = wait
    }

    // MARK: Reading

    /// The conversations to show to the tab whose own conversation is `current`, without the ones
    /// being deleted.
    public func entries(current: String?) -> [Entry] {
        let hidden = unfinishedDeletions
        return Self.entries(from: records.filter { !hidden.contains($0.id) }, current: current, open: openConversations, inRuns: runConversations)
    }

    private var unfinishedDeletions: Set<String> {
        leftovers.union(deleting).union(pendingDeletion.map { [$0.record.id] } ?? [])
    }

    public static func entries(from records: [Record], current: String?, open: Set<String>, inRuns: Set<String> = []) -> [Entry] {
        records.map { record in
            let isCurrent = record.id == current
            return Entry(
                id: record.id, title: record.title ?? untitled, hasTitle: record.title != nil, updatedAt: record.updatedAt,
                isCurrent: isCurrent, isOpenElsewhere: !isCurrent && open.contains(record.id), isInRun: inRuns.contains(record.id)
            )
        }
    }

    /// The entries whose title holds every word of `query`, ignoring case and accents, in their
    /// order. Untitled ones only match when nothing is typed.
    public static func filter(_ entries: [Entry], query: String) -> [Entry] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            entry.hasTitle && words.allSatisfy { entry.title.localizedStandardContains($0) }
        }
    }

    /// Whether a search for `query` should fetch another page: only the loaded pages are
    /// searched, so a match further back would otherwise never show. Not after a failure, which the
    /// next try would most likely run into again: that one is the user's.
    public func shouldLoadMore(forQuery query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespaces).isEmpty && hasMore && phase == .idle && records.count < Self.searchLoadLimit
    }

    // MARK: Turning the agent's list into records

    /// The conversations of `directory`, a folder as the app knows it, newest first. The directory is
    /// also sent with the request, but an agent may list everything anyway.
    public static func records(from sessions: [SessionInfo], in directory: String) -> [Record] {
        let folder = ChatFolder(directory)
        // Standardizing asks this Mac's disk, which knows nothing of a path from another machine.
        func key(_ path: String) -> String? { folder.isRemote ? folder.url(ofAgentPath: path)?.absoluteString : standardized(path) }
        guard let wanted = key(folder.agentPath) else { return [] }
        let records = sessions.lazy
            .filter { key($0.cwd) == wanted }
            .map { session in
                let title = session.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                return Record(id: session.sessionId, title: title?.isEmpty == false ? title : nil, updatedAt: session.updatedDate)
            }
        return sorted(Array(records))
    }

    /// `page` added to `existing`: a conversation listed twice keeps its first place's record
    /// replaced by the newer one, and the whole is sorted again.
    public static func merging(_ page: [Record], into existing: [Record]) -> [Record] {
        var byID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var order = existing.map(\.id)
        for record in page {
            if byID[record.id] == nil { order.append(record.id) }
            byID[record.id] = record
        }
        return sorted(order.compactMap { byID[$0] })
    }

    /// Newest first; conversations without a time keep their order behind the dated ones.
    static func sorted(_ records: [Record]) -> [Record] {
        records.enumerated().sorted { lhs, rhs in
            switch (lhs.element.updatedAt, rhs.element.updatedAt) {
            case let (left?, right?) where left != right: left > right
            case (nil, _?): false
            case (_?, nil): true
            default: lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// A folder the way agents are told about it: no trailing slash, which a stored folder URL
    /// carries. Agents key their conversations by this string, so `session/new` and
    /// `session/list` must spell it the same way. Nothing else is rewritten: resolving symlinks
    /// here would turn `/private/tmp` into `/tmp` and no longer match what the agent sees.
    public nonisolated static func agentFolder(_ path: String) -> String {
        path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    /// Paths compared as directories: `/a/b/` and `/a/./b` are `/a/b`.
    static func standardized(_ path: String) -> String {
        let standardized = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL.path(percentEncoded: false)
        return standardized.count > 1 && standardized.hasSuffix("/") ? String(standardized.dropLast()) : standardized
    }

    // MARK: Loading

    /// Whether `trigger` should fetch now: a retry always does, otherwise only a list older than
    /// `freshness`, one invalidated since, or none at all.
    public func needsRefresh(for trigger: Trigger, at now: ContinuousClock.Instant) -> Bool {
        if trigger == .retry { return true }
        guard let loadedAt else { return true }
        return loadedAt.duration(to: now) >= Self.freshness
    }

    /// The list no longer says what the agent holds: a conversation was started, renamed or
    /// deleted. What is shown stays until the next fetch replaces it.
    public func invalidate() {
        loadedAt = nil
    }

    public func beginLoading() {
        phase = .loading
        needsAdapter = false
    }

    /// A page arrived. `replacing` for a first page, which drops what an earlier list held. `isCut`
    /// when there is more that can't be asked for.
    public func receive(_ page: [Record], hasMore: Bool, isCut: Bool = false, replacing: Bool, at now: ContinuousClock.Instant) {
        take(page, hasMore: hasMore, isCut: isCut, replacing: replacing, at: now)
        finishLeftovers()
    }

    private func take(_ page: [Record], hasMore: Bool, isCut: Bool, replacing: Bool, at now: ContinuousClock.Instant) {
        self.isCut = isCut
        records = replacing ? Self.sorted(page) : Self.merging(page, into: records)
        self.hasMore = hasMore
        hasLoaded = true
        needsAdapter = false
        phase = .idle
        if replacing { loadedAt = now }
    }

    public func fail(_ failure: LoadFailure) {
        switch failure {
        case .unsupported:
            isSupported = false
            phase = .idle
        case .cancelled:
            phase = .idle
        case .nothingToList:
            take([], hasMore: false, isCut: false, replacing: true, at: .now)
        case .adapterMissing:
            take([], hasMore: false, isCut: false, replacing: true, at: .now)
            needsAdapter = true
        case let .message(text):
            phase = .failed(text)
        }
    }

    /// Why loading failed, sorted by what the views do about it. `agentName` is the agent's name
    /// as the user knows it.
    public nonisolated static func failure(for error: any Error, agentName: String) -> LoadFailure {
        if error is CancellationError { return .cancelled }
        if let error = error as? ChatSessionRequestError {
            switch error {
            case .unsupported: return .unsupported
            case .timedOut: return .message(String(localized: "\(agentName) didn't respond."))
            case .conversationIsOpen, .notATerminalMethod: return .message(error.localizedDescription)
            }
        }
        if let error = error as? ChatAgentServiceError {
            switch error {
            case .unsupported: return .unsupported
            case .cancelled: return .cancelled
            case .notInstalled: return .adapterMissing
            case .signInRequired: return .message(signInMessage(agentName: agentName))
            case let .couldNotStart(failure): return .message(failure.message)
            case let .failed(message): return .message(message)
            }
        }
        if let error = error as? ACPError {
            if error.isAuthenticationRequired { return .message(signInMessage(agentName: agentName)) }
            if error.isCancelled { return .cancelled }
            if error.code == JSONRPCError.methodNotFound { return .unsupported }
            if case .connectionClosed = error { return .message(String(localized: "\(agentName) quit unexpectedly.")) }
        }
        return .message(ChatSession.readableMessage(error))
    }

    private nonisolated static func signInMessage(agentName: String) -> String {
        String(localized: "Sign in to \(agentName) to see earlier conversations.")
    }

    // MARK: Deleting

    /// `delete(_:)` for a list shown together with `others`, where only the latest deletion of them
    /// all can be undone.
    public func delete(_ id: String, among others: [ChatHistory]) {
        delete(id)
        guard pendingDeletion?.record.id == id else { return }
        for other in others where other !== self { other.commitPendingDeletion() }
    }

    /// Takes the conversation off the list and starts the undo window. A deletion still pending
    /// is sent first: only the latest can be undone. Does nothing for a conversation open in a
    /// tab, or when the agent cannot delete.
    public func delete(_ id: String) {
        guard canDelete, !openConversations.contains(id), !runConversations.contains(id), !deleting.contains(id),
              pendingDeletion?.record.id != id, let record = records.first(where: { $0.id == id })
        else { return }
        commitPendingDeletion()
        deletionError = nil
        pendingDeletion = PendingDeletion(record: record)
        keepUnfinishedDeletions()
        deletionGeneration += 1
        let generation = deletionGeneration
        let wait = wait
        let window = undoWindow
        deletionTimer = Task { [weak self] in
            do {
                try await wait(window)
            } catch {
                return
            }
            guard let self, self.deletionGeneration == generation else { return }
            self.commitPendingDeletion()
        }
    }

    /// Puts the pending deletion's conversation back. False when there was none.
    @discardableResult
    public func undoDelete() -> Bool {
        guard pendingDeletion != nil else { return false }
        deletionTimer?.cancel()
        deletionTimer = nil
        deletionGeneration += 1
        pendingDeletion = nil
        keepUnfinishedDeletions()
        return true
    }

    /// Sends the pending deletion now, rather than when the undo window ends. The returned task
    /// ends once the agent answered.
    @discardableResult
    public func commitPendingDeletion() -> Task<Void, Never>? {
        guard let pending = pendingDeletion else { return nil }
        deletionTimer?.cancel()
        deletionTimer = nil
        deletionGeneration += 1
        pendingDeletion = nil
        return send(pending.record.id)
    }

    private func send(_ id: String) -> Task<Void, Never> {
        deleting.insert(id)
        let perform = performDelete
        return Task { [weak self] in
            let problem = await perform?(id)
            guard let self else { return }
            self.deleting.remove(id)
            self.keepUnfinishedDeletions()
            if let problem {
                // The row comes back where it was, since the records never lost it.
                self.deletionError = problem
            } else {
                self.records.removeAll { $0.id == id }
                self.invalidate()
            }
        }
    }

    /// Asks for the deletions an earlier run of the app left behind. One that is not in the list was
    /// done after all, unless the list goes on.
    private func finishLeftovers() {
        guard canDelete, !leftovers.isEmpty else { return }
        let listed = leftovers.intersection(records.map(\.id))
        let isWhole = !hasMore && !isCut
        // Opened since by other means, so it is wanted again.
        let held = openConversations.union(runConversations)
        leftovers = isWhole ? [] : leftovers.subtracting(listed)
        for id in listed.subtracting(held) { _ = send(id) }
        keepUnfinishedDeletions()
    }

    private func keepUnfinishedDeletions() {
        keepDeletions?(unfinishedDeletions)
    }

    public func dismissDeletionError() {
        deletionError = nil
    }
}

extension ChatHistory {
    /// The rule for opening a conversation in a tab's place rather than beside it: nothing would
    /// be lost. No message went out (an unconfirmed conversation id says the agent holds nothing
    /// for it yet), no turn runs, nothing waits in the queue, and the composer is empty, since
    /// what is typed there was not meant for the other conversation.
    public struct BlankCheck: Equatable, Sendable {
        public var hasUserMessage: Bool
        public var isConversationConfirmed: Bool
        public var isTurnRunning: Bool
        public var hasQueuedPrompts: Bool
        public var hasDraft: Bool

        public init(hasUserMessage: Bool, isConversationConfirmed: Bool, isTurnRunning: Bool, hasQueuedPrompts: Bool, hasDraft: Bool) {
            self.hasUserMessage = hasUserMessage
            self.isConversationConfirmed = isConversationConfirmed
            self.isTurnRunning = isTurnRunning
            self.hasQueuedPrompts = hasQueuedPrompts
            self.hasDraft = hasDraft
        }

        public var isBlank: Bool {
            !hasUserMessage && !isConversationConfirmed && !isTurnRunning && !hasQueuedPrompts && !hasDraft
        }
    }
}

extension ChatSession {
    /// Whether a conversation from the history can take this chat's place without anything being
    /// lost; see `ChatHistory.BlankCheck`.
    public var isBlankForHistory: Bool {
        ChatHistory.BlankCheck(
            hasUserMessage: transcript.items.contains { if case .userMessage = $0 { true } else { false } },
            isConversationConfirmed: isAgentSessionIDConfirmed,
            isTurnRunning: isTurnRunning,
            hasQueuedPrompts: !queuedPrompts.isEmpty,
            hasDraft: !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
        ).isBlank
    }
}
