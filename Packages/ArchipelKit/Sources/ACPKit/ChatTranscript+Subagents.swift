import Foundation

/// A subagent the agent exposes as a session of its own, as its parent last described it.
public struct ChatSubagent: Sendable, Hashable, Identifiable {
    /// Its session id.
    public let id: String
    /// The session that owns it. Nil for the chat's own session; another subagent's id when
    /// subagents nest.
    public internal(set) var parentSessionId: String?
    /// The call in its parent's transcript that links to it with `session` content, when one
    /// does. Set once: the first call to link to it while it was new keeps it.
    public internal(set) var toolCallId: String?
    public internal(set) var title: String?
    public internal(set) var description: String?
    /// Absolute. Nil when it works where its parent does.
    public internal(set) var cwd: String?
    public internal(set) var additionalDirectories: [String]?
    /// Nil while unconfirmed: never reported, cleared, or only known from a replay.
    public internal(set) var state: SubagentState?
    /// `cancelSubagent` may send `session/cancel` for it.
    public internal(set) var canCancel = false
    /// The id its work is reported to the owner under: the call it was linked to when that call
    /// came first, since the owner may already have heard of the call, otherwise its own id.
    public internal(set) var workID: String
    /// The item of its parent's transcript it was announced after; nil at the very start. Where
    /// a view puts a subagent that no call links to.
    public internal(set) var anchorItemID: String?
    /// How many items its parent's transcript had when it was announced.
    var anchorIndex: Int

    /// The id of the call `mainItems`, `steps(ofToolCall:in:)` and `backgroundWork` show for a
    /// subagent no call links to, and `backgroundWork` lists while it runs.
    public var standInCallID: String { Self.standInPrefix + id }

    static let standInPrefix = "subagent:"

    init(id: String, parentSessionId: String?, anchorIndex: Int, anchorItemID: String?) {
        self.id = id
        self.parentSessionId = parentSessionId
        self.anchorIndex = anchorIndex
        self.anchorItemID = anchorItemID
        workID = id
    }
}

/// A message one session sent another, as one transcript holds it.
public struct ChatSessionMessage: Sendable, Hashable, Identifiable {
    /// Its id in the transcript that holds it.
    public let messageId: String
    public internal(set) var senderSessionId: String?
    public internal(set) var recipientSessionId: String?
    public internal(set) var senderMessageId: String?
    public internal(set) var recipientMessageId: String?
    public internal(set) var content: ChatMessage
    /// The item it came after in its transcript; nil at the very start.
    public internal(set) var anchorItemID: String?

    public var id: String { content.id }
}

/// Where `ChatTranscript.apply(_:from:)` put an update.
public enum UpdateTarget: Sendable, Hashable {
    /// The chat's own session.
    case main
    /// The transcript of the subagent with this session id.
    case subagent(String)
    /// A session that is neither: nothing was changed.
    case dropped
}

/// A tool call's place: the session whose transcript holds it, nil for the chat's own.
struct SubagentLink: Hashable, Sendable {
    var session: String?
    var callID: String
}

extension ChatTranscript {
    // MARK: Routing

    /// Applies an update the agent sent for `sessionId`. The chat's own session goes to `items`;
    /// a subagent's, at any depth, to that subagent's own transcript; anything else is dropped.
    /// While `sessionID` is unknown every session that is not a known subagent counts as the
    /// chat's own: `session/new` can stream updates before it answers.
    @discardableResult
    public mutating func apply(_ update: SessionUpdate, from sessionId: String) -> UpdateTarget {
        let target = target(of: sessionId)
        switch target {
        case .dropped:
            break
        case .main:
            apply(update)
        case let .subagent(child):
            if case let .subagent(nested) = update {
                applySubagentUpdate(nested, parent: child)
            } else {
                modifySubagentTranscript(child) { $0.apply(update) }
                // A subagent's transcript does not know the subagents, so its links are made here.
                if let id = update.linkableToolCallID { linkReferences(ofToolCall: id, in: child) }
            }
        }
        switch target {
        case .dropped: break
        case .main: keepToLimits(after: update, in: nil)
        case let .subagent(child): keepToLimits(after: update, in: child)
        }
        return target
    }

    /// Where an update for `sessionId` goes.
    public func target(of sessionId: String) -> UpdateTarget {
        if sessionId == sessionID { return .main }
        if subagentTranscripts[sessionId] != nil { return .subagent(sessionId) }
        return sessionID == nil ? .main : .dropped
    }

    // MARK: Reading

    public func subagent(id: String) -> ChatSubagent? {
        subagentIndices[id].map { subagents[$0] }
    }

    /// The subagent `toolCallId` links to, or stands in for, in the transcript of `session`
    /// (nil for the chat's own).
    public func subagent(forToolCall toolCallId: String, in session: String? = nil) -> ChatSubagent? {
        if let id = subagentLinks[SubagentLink(session: ownKey(session), callID: toolCallId)] { return subagent(id: id) }
        // Stand-in ids hold the subagent's own id, which is unique on the connection.
        guard toolCallId.hasPrefix(ChatSubagent.standInPrefix) else { return nil }
        return subagent(id: String(toolCallId.dropFirst(ChatSubagent.standInPrefix.count)))
    }

    /// The subagent's own transcript: what it said and did.
    public func transcript(ofSubagent id: String) -> ChatTranscript? {
        subagentTranscripts[id]
    }

    /// Whether the subagent is at work: so reported, or not reported either way while the call
    /// that links to it has not finished.
    public func isRunning(_ subagent: ChatSubagent) -> Bool {
        if let state = subagent.state { return state.isWorking }
        guard let callID = subagent.toolCallId, let call = toolCall(id: callID, in: subagent.parentSessionId) else { return false }
        return !call.status.isFinished
    }

    /// The tool call with this id in the transcript of `session`, nil for the chat's own.
    public func toolCall(id: String, in session: String?) -> ToolCall? {
        guard let key = ownKey(session) else { return toolCall(id: id) }
        return subagentTranscripts[key]?.toolCall(id: id)
    }

    /// The chat's items as the conversation shows them: what subagents did is left out, and
    /// shown with the call that links to each instead. A subagent no call links to gets a stand-in
    /// call (`ChatSubagent.standInCallID`) where it was announced.
    public var mainItems: [ChatItem] {
        presentation().items
    }

    /// What the subagent behind a call did: its own transcript when the protocol exposes it,
    /// otherwise the calls Claude marked with this call as their parent.
    public func steps(ofToolCall toolCallId: String, in session: String? = nil) -> [ChatItem] {
        presentation(of: session).steps[toolCallId] ?? []
    }

    /// `mainItems` of the transcript of `session` (nil for the chat's own) together with
    /// `steps(ofToolCall:in:)` for each call that has any, worked out in one pass.
    public func presentation(of session: String? = nil) -> (items: [ChatItem], steps: [String: [ChatItem]]) {
        guard let key = ownKey(session) else {
            // Nearly every chat has no exposed subagents, and this runs on each render.
            guard !subagents.isEmpty else { return Self.withoutMetaSteps(items) }
            return present(items, of: nil)
        }
        guard let child = subagentTranscripts[key] else { return ([], [:]) }
        return present(child.items, of: key)
    }

    /// The tool calls among each call's steps, by call: what `BackgroundWork` and the subagent
    /// rows show today.
    public func stepCalls(ofSession session: String? = nil) -> [String: [ToolCall]] {
        presentation(of: session).steps.mapValues { steps in steps.compactMap(\.toolCallValue) }
    }

    /// `items` without the steps Claude marks with the call of the subagent that made them, and
    /// those steps by that call. A step whose call never came stays where it is: it has nowhere
    /// else to go.
    public static func withoutMetaSteps(_ items: [ChatItem]) -> (items: [ChatItem], steps: [String: [ChatItem]]) {
        guard items.contains(where: { $0.toolCallValue?.parentToolCallId != nil }) else { return (items, [:]) }
        let known = Set(items.compactMap { $0.toolCallValue?.toolCallId })
        var main: [ChatItem] = []
        var steps: [String: [ChatItem]] = [:]
        for item in items {
            if let parent = item.toolCallValue?.parentToolCallId, known.contains(parent) {
                steps[parent, default: []].append(item)
            } else {
                main.append(item)
            }
        }
        return (main, steps)
    }

    // MARK: Local changes

    /// `markToolCallCancelled(id:)` in the transcript of `session`, nil for the chat's own.
    public mutating func markToolCallCancelled(id: String, in session: String?) {
        guard let key = ownKey(session) else { return markToolCallCancelled(id: id) }
        modifySubagentTranscript(key) { $0.markToolCallCancelled(id: id) }
    }

    /// `appendQuestion` in the transcript of `session`, nil for the chat's own. The id it returns
    /// works with `setQuestionOutcome(_:id:)` and `question(id:)` here.
    public mutating func appendQuestion(message: String, toolCallId: String?, in session: String?) -> String {
        guard let key = ownKey(session), subagentTranscripts[key] != nil else {
            return appendQuestion(message: message, toolCallId: toolCallId)
        }
        var id = ""
        modifySubagentTranscript(key) { id = $0.appendQuestion(message: message, toolCallId: toolCallId) }
        subagentQuestions[id] = key
        return id
    }

    /// Fills in the call a request is about when its transcript has none yet, so the card has a
    /// row to belong to. Codex asks before it announces the call.
    public mutating func ensureToolCall(_ update: ToolCallUpdate, in session: String?) {
        guard toolCall(id: update.toolCallId, in: session) == nil else { return }
        var update = update
        if let limits { update.shorten(to: limits.text) }
        defer { noteGrowth(SessionUpdate.toolCallUpdate(update).weight) }
        guard let key = ownKey(session) else { return apply(.toolCallUpdate(update)) }
        modifySubagentTranscript(key) { $0.apply(.toolCallUpdate(update)) }
    }

    // MARK: Announcements

    /// Takes in a `subagent_update` sent on `parent` (nil for the chat's own session).
    mutating func applySubagentUpdate(_ update: SubagentUpdate, parent: String?) {
        let id = update.sessionId
        // A session cannot own itself or an ancestor, and the chat's own session is nobody's child.
        guard id != sessionID, id != parent, !isAncestor(id, of: parent) else { return }
        let index: Int
        if let existing = subagentIndices[id] {
            index = existing
        } else {
            guard depth(of: parent) < Self.subagentDepth, subagents.count < limits?.subagents ?? .max else { return }
            let anchor = parent.flatMap { subagentTranscripts[$0]?.items } ?? items
            subagents.append(ChatSubagent(id: id, parentSessionId: parent, anchorIndex: anchor.count, anchorItemID: anchor.last?.id))
            index = subagents.count - 1
            subagentIndices[id] = index
            var transcript = ChatTranscript()
            transcript.sessionID = id
            transcript.itemScope = ChatSubagent.standInPrefix + id
            // Nobody echoes a subagent's prompts locally, so its own user messages are its record.
            transcript.ignoresUserMessageChunks = false
            transcript.isReplaying = isReplaying
            subagentTranscripts[id] = transcript
            // Its row goes where it was announced, so what the parent says next is a message of
            // its own after it, not more of the one before.
            if let parent {
                modifySubagentTranscript(parent) { $0.startsNewMessage = true }
            } else {
                startsNewMessage = true
            }
        }
        var subagent = subagents[index]
        update.title.apply(to: &subagent.title)
        update.description.apply(to: &subagent.description)
        update.cwd.apply(to: &subagent.cwd)
        update.additionalDirectories.apply(to: &subagent.additionalDirectories)
        update.state.apply(to: &subagent.state)
        // What a replay says a subagent may do is history and never permits anything now.
        if !isReplaying {
            switch update.capabilities {
            case .unchanged: break
            case .clear: subagent.canCancel = false
            case let .set(capabilities): subagent.canCancel = capabilities.cancel
            }
        }
        subagents[index] = subagent
        if case .set(.idle(.cancelled?, _)) = update.state {
            // The protocol asks to show what it left unfinished as cancelled, as after a cancelled turn.
            modifySubagentTranscript(id) { $0.markUnfinishedToolCallsCancelled() }
        }
    }

    /// Links a call to the subagents its `session` content names, in the transcript of `session`.
    /// Only a call that came before the subagent, or right after, is the one that started it;
    /// a later one only refers to it, such as one waiting on it.
    mutating func linkReferences(ofToolCall callID: String, in session: String?) {
        guard !subagents.isEmpty, let call = toolCall(id: callID, in: session) else { return }
        let key = ownKey(session)
        let link = SubagentLink(session: key, callID: callID)
        guard subagentLinks[link] == nil else { return }
        let transcript = key.flatMap { subagentTranscripts[$0] } ?? self
        guard let callIndex = transcript.toolCallIndices[callID] else { return }
        for case let .session(childID) in call.content {
            guard let index = subagentIndices[childID] else { continue }
            let child = subagents[index]
            guard child.parentSessionId == key, child.toolCallId == nil, callIndex <= child.anchorIndex else { continue }
            subagents[index].toolCallId = callID
            if callIndex < child.anchorIndex { subagents[index].workID = callID }
            subagentLinks[link] = childID
            return
        }
    }

    // MARK: Session messages

    mutating func applySessionMessage(_ message: SessionMessage) {
        modifySessionMessage(message.messageId) { stored in
            message.senderSessionId.apply(to: &stored.senderSessionId)
            message.recipientSessionId.apply(to: &stored.recipientSessionId)
            message.senderMessageId.apply(to: &stored.senderMessageId)
            message.recipientMessageId.apply(to: &stored.recipientMessageId)
            switch message.content {
            case .unchanged:
                break
            case .clear:
                stored.content = ChatMessage(id: stored.content.id, messageId: stored.messageId)
            case let .set(blocks):
                var content = ChatMessage(id: stored.content.id, messageId: stored.messageId)
                blocks.forEach { content.append($0) }
                stored.content = content
            }
        }
    }

    /// Changes the message with this id, starting one where the conversation is now when the id
    /// is new: chunks can come before the upsert that says who sent it.
    mutating func modifySessionMessage(_ messageId: String, _ body: (inout ChatSessionMessage) -> Void) {
        let index: Int
        if let existing = sessionMessageIndices[messageId] {
            index = existing
        } else {
            let id = Self.scoped("session-message:\(messageId)", in: itemScope)
            sessionMessages.append(ChatSessionMessage(messageId: messageId, content: ChatMessage(id: id, messageId: messageId), anchorItemID: items.last?.id))
            index = sessionMessages.count - 1
            sessionMessageIndices[messageId] = index
        }
        body(&sessionMessages[index])
    }

    mutating func removeFirstSessionMessages(_ count: Int) {
        guard count > 0 else { return }
        sessionMessages.removeFirst(count)
        sessionMessageIndices = sessionMessageIndices.compactMapValues { $0 < count ? nil : $0 - count }
    }

    // MARK: Ending

    /// The calls linked to subagents that are still at work, which a turn's end leaves running.
    func callsOfRunningSubagents() -> Set<String> {
        guard !subagents.isEmpty else { return [] }
        // Only a state the agent reported: an unreported one counts as running by the very call
        // this would spare, and the two would keep each other going for good.
        return Set(subagents.lazy.filter { $0.parentSessionId == nil && $0.state?.isWorking == true }.compactMap(\.toolCallId))
    }

    /// What a replay said about subagents is history: none is confirmed to be at work, and none
    /// may be cancelled until the agent says so again.
    mutating func endReplayedSubagentStates() {
        for index in subagents.indices {
            subagents[index].canCancel = false
            if subagents[index].state?.isWorking == true { subagents[index].state = nil }
        }
    }

    /// Nothing outlives the agent's process. What a subagent was doing is no longer known, which
    /// is not the same as finished, failed or cancelled.
    mutating func endSubagentWork() {
        for index in subagents.indices {
            subagents[index].canCancel = false
            if isRunning(subagents[index]) { subagents[index].state = .unknown }
        }
        forEachSubagentTranscript { $0.endBackgroundWork() }
    }

    mutating func forEachSubagentTranscript(_ body: (inout ChatTranscript) -> Void) {
        guard !subagentTranscripts.isEmpty else { return }
        for id in subagentTranscripts.keys {
            modifySubagentTranscript(id, body)
        }
    }

    // MARK: Background work

    func backgroundWorkWithSubagents() -> [ToolCall] {
        let linked = Set(subagentLinks.keys.lazy.filter { $0.session == nil }.map(\.callID))
        var unlinked: [Int: [ChatSubagent]] = [:]
        var nested: [ChatSubagent] = []
        for subagent in subagents where subagent.toolCallId == nil || subagent.parentSessionId != nil {
            if subagent.parentSessionId == nil {
                unlinked[subagent.anchorIndex, default: []].append(subagent)
            } else {
                nested.append(subagent)
            }
        }
        var work: [ToolCall] = []
        func addRunning(_ subagent: ChatSubagent) {
            if isRunning(subagent) { work.append(standIn(for: subagent)) }
        }
        // Subagent calls listed under their own id that no subagent links to yet. A subagent
        // announced after one is taken to be its own until the link comes, which can be a few
        // updates later: listing both meanwhile would start one subagent twice.
        var unclaimedCalls = 0
        func addUnlinked(at index: Int) {
            for subagent in unlinked[index] ?? [] where isRunning(subagent) {
                if unclaimedCalls > 0 {
                    unclaimedCalls -= 1
                } else {
                    work.append(standIn(for: subagent))
                }
            }
        }
        for (index, item) in items.enumerated() {
            addUnlinked(at: index)
            guard case let .toolCall(call) = item else { continue }
            if linked.contains(call.toolCallId) {
                if let subagent = subagent(forToolCall: call.toolCallId) { addRunning(subagent) }
                continue
            }
            if let parent = call.parentToolCallId, linked.contains(parent) { continue }
            guard let running = Self.runsInBackground(item) else { continue }
            work.append(running)
            if running.startsSubagent || running.startedBackgroundSubagent { unclaimedCalls += 1 }
        }
        addUnlinked(at: items.count)
        nested.forEach(addRunning)
        return work
    }

    // MARK: Presenting

    private func present(_ items: [ChatItem], of session: String?) -> (items: [ChatItem], steps: [String: [ChatItem]]) {
        let children = subagents.filter { $0.parentSessionId == session }
        guard !children.isEmpty else { return Self.withoutMetaSteps(items) }
        let linked = Set(subagentLinks.keys.lazy.filter { $0.session == session }.map(\.callID))
        let known = Set(items.compactMap { $0.toolCallValue?.toolCallId })
        var unlinked: [Int: [ChatSubagent]] = [:]
        for child in children where child.toolCallId == nil {
            unlinked[min(child.anchorIndex, items.count), default: []].append(child)
        }
        var main: [ChatItem] = []
        var steps: [String: [ChatItem]] = [:]
        func addStandIns(at index: Int) {
            for child in unlinked[index] ?? [] {
                let call = standIn(for: child)
                main.append(.toolCall(call))
                steps[call.toolCallId] = presentation(of: child.id).items
            }
        }
        for (index, item) in items.enumerated() {
            addStandIns(at: index)
            if let call = item.toolCallValue {
                if let parent = call.parentToolCallId, known.contains(parent) {
                    // Claude's own record of a subagent's step. When the protocol exposes that
                    // subagent too, its transcript says the same, and wins.
                    if !linked.contains(parent) { steps[parent, default: []].append(item) }
                    continue
                }
                if linked.contains(call.toolCallId), let child = subagent(forToolCall: call.toolCallId, in: session) {
                    steps[call.toolCallId] = presentation(of: child.id).items
                }
            }
            main.append(item)
        }
        addStandIns(at: items.count)
        return (main, steps)
    }

    /// A call to show for a subagent that no call links to, built from what its parent said
    /// about it. Its replies to the parent are its content, as a finished subagent call's
    /// result would be.
    func standIn(for subagent: ChatSubagent) -> ToolCall {
        var call = ToolCall(
            toolCallId: subagent.standInCallID,
            title: subagent.title ?? subagent.description ?? "",
            kind: .think,
            status: standInStatus(of: subagent)
        )
        call.toolName = "Agent"
        let parentMessages = subagent.parentSessionId.flatMap { subagentTranscripts[$0]?.sessionMessages } ?? sessionMessages
        let replies = parentMessages.filter { $0.senderSessionId == subagent.id && !$0.content.text.isEmpty }
        call.content = [.session(sessionId: subagent.id)] + replies.map { .content(.text($0.content.text)) }
        if let prompt = parentMessages.last(where: { $0.recipientSessionId == subagent.id && !$0.content.text.isEmpty }) {
            call.rawInput = ["prompt": .string(prompt.content.text)]
        }
        if let scope = subagent.parentSessionId { call.itemScope = ChatSubagent.standInPrefix + scope }
        return call
    }

    private func standInStatus(of subagent: ChatSubagent) -> ToolCallStatus {
        switch subagent.state {
        case .running?, .requiresAction?: return .inProgress
        case .idle(.cancelled?, _)?: return .cancelled
        case .idle(.error?, _)?: return .failed
        // Not at work, and the stand-in has no way to say "not known": the glyph of a call that
        // finished claims the least.
        case .idle?, .unknown?, .other?, nil: return .completed
        }
    }

    // MARK: Helpers

    /// `session` as the key of a subagent's transcript; nil for the chat's own session.
    private func ownKey(_ session: String?) -> String? {
        guard let session, session != sessionID else { return nil }
        return session
    }

    /// How many subagents there are from `session` up.
    private func depth(of session: String?) -> Int {
        var (depth, current) = (0, session)
        while let next = current, depth < Self.subagentDepth {
            depth += 1
            current = subagent(id: next)?.parentSessionId
        }
        return depth
    }

    private func isAncestor(_ id: String, of session: String?) -> Bool {
        var current = session
        var seen: Set<String> = []
        while let next = current, seen.insert(next).inserted {
            if next == id { return true }
            current = subagent(id: next)?.parentSessionId
        }
        return false
    }

    /// Edits a subagent's transcript in place: taken out of the map first, so its storage is
    /// uniquely held and appending to it never copies it.
    mutating func modifySubagentTranscript(_ id: String, _ body: (inout ChatTranscript) -> Void) {
        guard var transcript = subagentTranscripts.removeValue(forKey: id) else { return }
        body(&transcript)
        subagentTranscripts[id] = transcript
    }
}

extension ChatItem {
    /// The call of a tool call item.
    public var toolCallValue: ToolCall? {
        if case let .toolCall(call) = self { call } else { nil }
    }
}

extension SessionUpdate {
    /// The call an update can give `session` content to.
    var linkableToolCallID: String? {
        switch self {
        case let .toolCall(call): call.content.contains(where: \.isSessionReference) ? call.toolCallId : nil
        case let .toolCallUpdate(update): update.content?.contains(where: \.isSessionReference) == true ? update.toolCallId : nil
        default: nil
        }
    }
}

private extension ToolCallContent {
    var isSessionReference: Bool {
        if case .session = self { true } else { false }
    }
}
