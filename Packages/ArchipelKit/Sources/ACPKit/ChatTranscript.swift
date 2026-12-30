import Foundation

/// A message as shown in the chat: its text, plus any non-text content that came with it.
public struct ChatMessage: Sendable, Hashable, Identifiable {
    public var id: String
    /// All text blocks of the message, joined in order.
    public var text: String
    /// Images, resource links and other non-text blocks, in order.
    public var attachments: [ContentBlock]
    /// The agent's id for the message, when it sends one.
    public var messageId: String?

    public init(id: String, text: String = "", attachments: [ContentBlock] = [], messageId: String? = nil) {
        self.id = id
        self.text = text
        self.attachments = attachments
        self.messageId = messageId
    }

    mutating func append(_ block: ContentBlock) {
        if case let .text(text) = block {
            self.text += text
        } else {
            attachments.append(block)
        }
    }
}

/// A turn that ended short of done, for a line under its last reply.
public struct ChatTurnStop: Sendable, Hashable, Identifiable {
    public var id: String
    /// Never `.endTurn` or `.cancelled`: those end a turn the way the user expects.
    public var reason: StopReason

    public init(id: String, reason: StopReason) {
        self.id = id
        self.reason = reason
    }

    /// Whether a turn that ended for `reason` gets a line. Hitting a limit or a refusal leaves
    /// the work unfinished without the reply saying so; a reason this client does not know may
    /// too.
    public static func marks(_ reason: StopReason) -> Bool {
        switch reason {
        case .endTurn, .cancelled: false
        case .maxTokens, .maxTurnRequests, .refusal, .unknown: true
        }
    }
}

/// The agent shrinking the conversation's context, where in the conversation it happened.
public struct ChatCompaction: Sendable, Hashable, Identifiable {
    /// The agent's id for it.
    public var compactionId: String
    public var status: CompactionStatus
    /// What the agent kept, as it streamed or replaced it. Empty when there is none.
    public var summary: ChatMessage
    /// Why it failed, in the agent's words.
    public var error: String?
    /// Set in a subagent's transcript, so its compactions never share an id with the chat's own.
    public internal(set) var itemScope: String?

    public var id: String { ChatTranscript.scoped("compaction:\(compactionId)", in: itemScope) }

    public init(compactionId: String, status: CompactionStatus = .inProgress, summary: ChatMessage? = nil, error: String? = nil) {
        self.compactionId = compactionId
        self.status = status
        self.summary = summary ?? ChatMessage(id: "compaction:\(compactionId)")
        self.error = error
    }
}

/// A question the agent asked the user through an elicitation, and how it ended.
///
/// Only this client knows of it: agents do not replay elicitations, so a conversation restored
/// with `session/load` has none of these, and the replay rebuilds the transcript without them.
/// What the agent did with an answer shows in its own tool call.
public struct ChatQuestionRecord: Sendable, Hashable, Identifiable {
    public enum Outcome: Sendable, Hashable {
        /// Still open.
        case pending
        /// What was sent, field by field in the form's order: the field's title and the answer
        /// as shown, with choices by their titles. Empty when the form was sent without answers.
        case answered([ChatQuestionAnswer])
        case declined
        /// Dismissed, withdrawn by the agent, or cancelled with the turn.
        case cancelled
        /// The user agreed to open the agent's page.
        case openedLink
    }

    public var id: String
    /// What the agent asked, in its words.
    public var message: String
    public var outcome: Outcome
    /// The tool call that asked, when the agent said.
    public var toolCallId: String?

    public init(id: String, message: String, outcome: Outcome = .pending, toolCallId: String? = nil) {
        self.id = id
        self.message = message
        self.outcome = outcome
        self.toolCallId = toolCallId
    }
}

/// One answered field of a question, ready to show.
public struct ChatQuestionAnswer: Sendable, Hashable {
    public var label: String
    public var value: String

    public init(label: String, value: String) {
        self.label = label
        self.value = value
    }
}

/// One of the agent's plans. An agent can keep several at once, each under its own id.
public struct ChatPlan: Sendable, Hashable, Identifiable {
    public enum Content: Sendable, Hashable {
        case entries([PlanEntry])
        /// The plan as Markdown, with the absolute path of the file that holds it, if any.
        case markdown(String, path: String?)
    }

    /// The id the legacy `plan` update goes under. Agents only send that update when the client
    /// did not ask for plans by id, so it never meets a real one.
    public static let legacyID = "archipel.legacy-plan"

    public var id: String
    public var content: Content

    public init(id: String, content: Content) {
        self.id = id
        self.content = content
    }
}

/// One row of the chat.
public enum ChatItem: Sendable, Hashable, Identifiable {
    case userMessage(ChatMessage)
    case agentMessage(ChatMessage)
    case agentThought(ChatMessage)
    case toolCall(ToolCall)
    /// Follows the last reply of a turn that stopped at a limit or was refused.
    case turnStop(ChatTurnStop)
    case compaction(ChatCompaction)
    /// A question the agent asked the user, kept where it was asked.
    case question(ChatQuestionRecord)

    /// Stable for the life of the transcript. Tool calls use their call id, which the agent keeps unique.
    public var id: String {
        switch self {
        case let .userMessage(message), let .agentMessage(message), let .agentThought(message): message.id
        case let .toolCall(call): ChatTranscript.scoped("tool:\(call.toolCallId)", in: call.itemScope)
        case let .turnStop(stop): stop.id
        case let .compaction(compaction): compaction.id
        case let .question(question): question.id
        }
    }

    /// The message of a user, agent or thought item. A compaction's summary is not one.
    public var message: ChatMessage? {
        switch self {
        case let .userMessage(message), let .agentMessage(message), let .agentThought(message): message
        case .toolCall, .turnStop, .compaction, .question: nil
        }
    }

    var role: ChatTranscript.Role? {
        switch self {
        case .userMessage: .user
        case .agentMessage: .agent
        case .agentThought: .thought
        case .toolCall, .turnStop, .compaction, .question: nil
        }
    }

    /// Put in place of an item while its payload is edited, so the payload is uniquely referenced
    /// and appending to a long message does not copy it.
    private static let vacant = ChatItem.agentThought(ChatMessage(id: ""))

    mutating func modifyMessage(_ body: (inout ChatMessage) -> Void) {
        switch self {
        case var .userMessage(message):
            self = Self.vacant
            body(&message)
            self = .userMessage(message)
        case var .agentMessage(message):
            self = Self.vacant
            body(&message)
            self = .agentMessage(message)
        case var .agentThought(message):
            self = Self.vacant
            body(&message)
            self = .agentThought(message)
        case .toolCall, .turnStop, .compaction, .question:
            break
        }
    }

    mutating func modifyToolCall(_ body: (inout ToolCall) -> Void) {
        guard case var .toolCall(call) = self else { return }
        self = Self.vacant
        body(&call)
        self = .toolCall(call)
    }

    mutating func modifyCompaction(_ body: (inout ChatCompaction) -> Void) {
        guard case var .compaction(compaction) = self else { return }
        self = Self.vacant
        body(&compaction)
        self = .compaction(compaction)
    }
}

/// The state of a chat, built by folding session updates and local events into display items.
///
/// A pure value: the owner feeds it updates in the order they arrived and renders `items`.
///
/// A `session/load` replay is folded between `beginReplay()` and `endReplay()`. Replays are
/// coarser than live turns (a message arrives as one chunk, a tool call as its final state), but
/// they end in the same content.
public struct ChatTranscript: Sendable, Equatable {
    enum Role {
        case user, agent, thought
    }

    public internal(set) var items: [ChatItem] = []
    /// The agent's plans, in the order they first appeared. Each update replaces its plan whole.
    public private(set) var plans: [ChatPlan] = []
    public private(set) var availableCommands: [AvailableCommand] = []
    public private(set) var availableModes: [SessionMode] = []
    public private(set) var currentModeId: String?
    public private(set) var configOptions: [SessionConfigOption] = []
    public private(set) var usage: UsageUpdate?
    public private(set) var title: String?
    /// How the most recent turn ended, once it has. Nil after a turn that failed.
    public private(set) var lastStopReason: StopReason?
    /// What the agent predicts the user sends next, most likely first. See `ACPDraft.swift`.
    public internal(set) var promptSuggestions: [PromptSuggestion] = []

    /// Drops `user_message_chunk` updates outside a replay while set, which is the default. Live
    /// prompts are shown by `appendUserPrompt`; none of the Claude, Codex and OpenCode adapters
    /// echo them, but one that did would otherwise show every prompt twice.
    public var ignoresUserMessageChunks = true

    /// True between `beginReplay()` and `endReplay()`. The owner can use it to hold back side
    /// effects, such as notifications, for history.
    public internal(set) var isReplaying = false

    /// The chat's own session id, once known. Updates for other sessions are only taken for its
    /// subagents; see `apply(_:from:)`.
    public var sessionID: String?

    /// The subagents the agent announced, at any depth, in the order they came. Only kept in the
    /// chat's own transcript; a subagent's transcript has none.
    public internal(set) var subagents: [ChatSubagent] = []
    var subagentIndices: [String: Int] = [:]
    /// Each subagent's own transcript, by its session id. Flat: nesting is only in
    /// `ChatSubagent.parentSessionId`, and these never route anything on.
    var subagentTranscripts: [String: ChatTranscript] = [:]
    /// Which subagent a tool call links to, by the session the call is in and its id.
    var subagentLinks: [SubagentLink: String] = [:]
    /// The subagent whose transcript holds a question, by the question's id.
    var subagentQuestions: [String: String] = [:]
    /// Messages to and from other sessions, in the order they first came.
    public internal(set) var sessionMessages: [ChatSessionMessage] = []
    var sessionMessageIndices: [String: Int] = [:]
    /// Put before every item id of a subagent's transcript.
    var itemScope: String?

    var toolCallIndices: [String: Int] = [:]
    private var compactionIndices: [String: Int] = [:]
    private var questionIndices: [String: Int] = [:]
    private var nextQuestionNumber = 0
    /// Plan ids, the most recently updated last.
    private var planRecency: [String] = []
    private var nextTurnStopNumber = 0
    private var lastAgentMessageIndex: Int?
    private var nextMessageNumber = 0
    /// Nil keeps everything.
    public internal(set) var limits: ChatTranscriptLimits?
    /// The oldest items were dropped to keep to `limits`.
    public internal(set) var isMissingBeginning = false
    /// At least what all of it weighs. Only kept with `limits`.
    var possibleWeight = 0
    /// Set at a turn's end, so the next turn's first chunk never continues the last message.
    var startsNewMessage = false

    public init(limits: ChatTranscriptLimits? = nil) { self.limits = limits }

    /// The steps of the plan updated most recently among those made of steps. Empty when there is
    /// none.
    public var plan: [PlanEntry] {
        for id in planRecency.reversed() {
            if let plan = plans.first(where: { $0.id == id }), case let .entries(entries) = plan.content { return entries }
        }
        return []
    }

    /// The plan the agent is working through now: the first with a step in progress, otherwise the
    /// one updated most recently. Nil without plans.
    public var activePlanID: String? {
        let working = plans.first { plan in
            if case let .entries(entries) = plan.content { entries.contains { $0.status == .inProgress } } else { false }
        }
        return working?.id ?? planRecency.last
    }

    /// The text of the latest agent message, for notifications and previews.
    public var lastAgentText: String? {
        lastAgentMessageIndex.flatMap { items[$0].message?.text }
    }

    /// Like `lastAgentText`, but nil when the agent has said nothing since the last prompt.
    public var lastAgentTextOfTurn: String? {
        guard let index = lastAgentMessageIndex else { return nil }
        let isFromEarlierTurn = items[(index + 1)...].contains { if case .userMessage = $0 { true } else { false } }
        return isFromEarlierTurn ? nil : items[index].message?.text
    }

    // MARK: Updates from the agent

    public mutating func apply(_ update: SessionUpdate) {
        switch update {
        case let .userMessageChunk(chunk):
            guard isReplaying || !ignoresUserMessageChunks else { return }
            append(chunk, as: .user)
        case let .agentMessageChunk(chunk):
            append(chunk, as: .agent)
        case let .agentThoughtChunk(chunk):
            append(chunk, as: .thought)
        case let .toolCall(call):
            if let index = toolCallIndices[call.toolCallId] {
                items[index].modifyToolCall { existing in
                    // A re-announcement replaces the call but not output collected so far.
                    var replacement = call
                    replacement.itemScope = existing.itemScope
                    if replacement.terminalOutput == nil { replacement.terminalOutput = existing.terminalOutput }
                    if replacement.terminalExitCode == nil { replacement.terminalExitCode = existing.terminalExitCode }
                    replacement.keepBackgroundState(of: existing)
                    existing = replacement
                }
            } else {
                var call = call
                call.itemScope = itemScope
                appendItem(.toolCall(call))
                toolCallIndices[call.toolCallId] = items.count - 1
            }
            noteSubagentHandback(by: call.toolCallId)
            if !subagents.isEmpty, let id = update.linkableToolCallID { linkReferences(ofToolCall: id, in: nil) }
        case let .toolCallUpdate(update):
            if let index = toolCallIndices[update.toolCallId] {
                items[index].modifyToolCall { $0.merge(update) }
            } else {
                // The announcement got lost or never came; the update is all there is to show.
                var call = update.asToolCall
                call.itemScope = itemScope
                appendItem(.toolCall(call))
                toolCallIndices[update.toolCallId] = items.count - 1
            }
            noteSubagentHandback(by: update.toolCallId)
            if !subagents.isEmpty, let id = SessionUpdate.toolCallUpdate(update).linkableToolCallID { linkReferences(ofToolCall: id, in: nil) }
        case let .plan(entries):
            setPlan(ChatPlan(id: ChatPlan.legacyID, content: .entries(entries)))
        case let .planUpdate(content):
            switch content {
            case let .items(planId, entries):
                setPlan(ChatPlan(id: planId, content: .entries(entries)))
            case let .markdown(planId, markdown, path):
                setPlan(ChatPlan(id: planId, content: .markdown(markdown, path: path)))
            case .unknown:
                // It replaces the plan under its id with something this client cannot show, and
                // the old content shown as current would be wrong.
                if let planId = content.planId { removePlan(planId) }
            }
        case let .planRemoved(planId):
            removePlan(planId)
        case let .availableCommands(commands):
            availableCommands = commands
        case let .currentMode(modeId):
            currentModeId = modeId
        case let .configOptions(options):
            configOptions = options
        case let .sessionInfo(info):
            if let title = info.title { self.title = title }
        case let .usage(usage):
            self.usage = usage
        case let .compaction(update):
            applyCompaction(update)
        case let .compactionSummaryChunk(chunk):
            modifyCompaction(chunk.compactionId) { $0.summary.append(chunk.content) }
        case let .subagent(update):
            applySubagentUpdate(update, parent: nil)
        case let .sessionMessage(message):
            applySessionMessage(message)
        case let .sessionMessageChunk(chunk):
            modifySessionMessage(chunk.messageId) { $0.content.append(chunk.content) }
        case .notice:
            // Notices are for the moment, not the record; the owner shows them.
            break
        case .unknown:
            applyDraftUpdate(update)
        }
    }

    /// Takes over the modes and config options a session reported when it started.
    public mutating func apply(_ setup: SessionSetup) {
        if let modes = setup.modes {
            availableModes = modes.availableModes
            currentModeId = modes.currentModeId
        }
        if let options = setup.configOptions {
            configOptions = options
        }
    }

    /// Takes over the config options `session/set_config_option` returned.
    public mutating func setConfigOptions(_ options: [SessionConfigOption]) {
        configOptions = options
    }

    /// Records a mode change once `session/set_mode` succeeded. Agents do not confirm it with a
    /// `current_mode_update`.
    public mutating func setCurrentMode(_ modeId: String) {
        currentModeId = modeId
    }

    /// The tool call with this id, for instance to fill in a permission request whose own tool
    /// call is nearly empty (Codex sends little more than the id).
    public func toolCall(id: String) -> ToolCall? {
        guard let index = toolCallIndices[id], case let .toolCall(call) = items[index] else { return nil }
        return call
    }

    // MARK: Local events

    /// Shows the user's prompt right away, as its own message.
    public mutating func appendUserPrompt(_ blocks: [ContentBlock]) {
        var message = makeMessage(messageId: nil)
        blocks.forEach { message.append($0) }
        appendItem(.userMessage(message))
        noteGrowth(blocks.reduce(1024) { $0 + $1.weight })
        dropPromptSuggestions()
    }

    /// Takes the prompt at the very end out again, as the agent never got it.
    public mutating func removeLastPrompt() {
        if case .userMessage = items.last { items.removeLast() }
    }

    /// Marks the end of a turn, with its stop reason or nil when the prompt failed.
    ///
    /// Tool calls still pending or running are marked cancelled whatever the reason: an agent
    /// sends no final update for a call that was rejected or cut short (Codex never does), and
    /// nothing can change them once the turn is over.
    /// A turn that hit a limit or was refused gets a `.turnStop` item after its last one.
    public mutating func endTurn(_ reason: StopReason?) {
        lastStopReason = reason
        if let reason, ChatTurnStop.marks(reason) {
            defer { nextTurnStopNumber += 1 }
            appendItem(.turnStop(ChatTurnStop(id: Self.scoped("turn-stop-\(nextTurnStopNumber)", in: itemScope), reason: reason)))
        }
        startsNewMessage = true
        // A subagent can outlive the turn that started it, and the call that links to it is
        // still its row.
        markUnfinishedToolCallsCancelled(sparing: callsOfRunningSubagents())
    }

    /// Starts folding replayed history: user message chunks are taken from here on.
    public mutating func beginReplay() {
        isReplaying = true
        startsNewMessage = true
        forEachSubagentTranscript { $0.beginReplay() }
    }

    /// Ends the replay. Calls left unfinished in the history belong to turns long over.
    public mutating func endReplay() {
        isReplaying = false
        startsNewMessage = true
        markUnfinishedToolCallsCancelled()
        forEachSubagentTranscript { $0.endReplay() }
        endReplayedSubagentStates()
        endBackgroundWork()
    }

    /// Adds a question the agent just asked, where the conversation is now. Returns its id, for
    /// `setQuestionOutcome(_:id:)`.
    public mutating func appendQuestion(message: String, toolCallId: String?) -> String {
        defer { nextQuestionNumber += 1 }
        let id = Self.scoped("question-\(nextQuestionNumber)", in: itemScope)
        appendItem(.question(ChatQuestionRecord(id: id, message: message, toolCallId: toolCallId)))
        questionIndices[id] = items.count - 1
        return id
    }

    /// Records how a question ended. It stays where it was asked.
    public mutating func setQuestionOutcome(_ outcome: ChatQuestionRecord.Outcome, id: String) {
        if let owner = subagentQuestions[id] {
            subagentTranscripts[owner]?.setQuestionOutcome(outcome, id: id)
            return
        }
        guard let index = questionIndices[id], case var .question(question) = items[index], question.outcome != outcome else { return }
        question.outcome = outcome
        items[index] = .question(question)
    }

    /// The question with this id, as recorded.
    public func question(id: String) -> ChatQuestionRecord? {
        if let owner = subagentQuestions[id] { return subagentTranscripts[owner]?.question(id: id) }
        guard let index = questionIndices[id], case let .question(question) = items[index] else { return nil }
        return question
    }

    // MARK: Background work

    /// The calls whose command or subagent is still running: shells left in the background, and
    /// subagents, whether the turn waits for them or not. In the order they started.
    ///
    /// A subagent the protocol exposes is listed by its stand-in call (`ChatSubagent.standInCallID`)
    /// for as long as it runs, in place of the call that links to it; Claude's own steps of such
    /// a call are left out, so nothing is listed twice.
    public var backgroundWork: [ToolCall] {
        guard !subagents.isEmpty else { return items.compactMap { Self.runsInBackground($0) } }
        return backgroundWorkWithSubagents()
    }

    static func runsInBackground(_ item: ChatItem) -> ToolCall? {
        guard case let .toolCall(call) = item else { return nil }
        return call.isRunningInBackground || (call.startsSubagent && !call.status.isFinished) ? call : nil
    }

    /// Takes everything left in the background as over, compactions included. Nothing outlives
    /// the agent's process, and a replayed history only tells of work that was started, never
    /// of how it ended. The agent's suggestions go too: only it can keep them current.
    public mutating func endBackgroundWork() {
        dropPromptSuggestions()
        for index in toolCallIndices.values {
            items[index].modifyToolCall { call in
                if call.isRunningInBackground { call.backgroundWorkEnded = true }
            }
        }
        endCompactions()
        endSubagentWork()
    }

    /// Takes compactions still in progress as cancelled: they cannot outlive the agent's process,
    /// and a replay never tells how one ended.
    public mutating func endCompactions() {
        for index in compactionIndices.values {
            items[index].modifyCompaction { compaction in
                if compaction.status == .inProgress { compaction.status = .cancelled }
            }
        }
    }

    // MARK: Plans and compactions

    private mutating func setPlan(_ plan: ChatPlan) {
        if let index = plans.firstIndex(where: { $0.id == plan.id }) {
            plans[index] = plan
        } else {
            plans.append(plan)
        }
        planRecency.removeAll { $0 == plan.id }
        planRecency.append(plan.id)
    }

    var oldestPlan: ChatPlan? { planRecency.first.flatMap { id in plans.first { $0.id == id } } }

    mutating func removePlan(_ id: String) {
        plans.removeAll { $0.id == id }
        planRecency.removeAll { $0 == id }
    }

    private mutating func applyCompaction(_ update: CompactionUpdate) {
        modifyCompaction(update.compactionId) { compaction in
            compaction.status = update.status
            switch update.summary {
            case .unchanged:
                break
            case .clear:
                compaction.summary = ChatMessage(id: compaction.summary.id)
            case let .set(blocks):
                var summary = ChatMessage(id: compaction.summary.id)
                blocks.forEach { summary.append($0) }
                compaction.summary = summary
            }
            update.error.apply(to: &compaction.error)
        }
    }

    /// Changes the compaction with this id, starting one in progress where the conversation is
    /// now when the id is new. Its place stays where it was first seen.
    mutating func modifyCompaction(_ id: String, _ body: (inout ChatCompaction) -> Void) {
        if compactionIndices[id] == nil {
            var compaction = ChatCompaction(compactionId: id)
            compaction.itemScope = itemScope
            compaction.summary.id = Self.scoped(compaction.summary.id, in: itemScope)
            appendItem(.compaction(compaction))
            compactionIndices[id] = items.count - 1
        }
        guard let index = compactionIndices[id] else { return }
        items[index].modifyCompaction(body)
    }

    /// A background subagent's last act is to hand its report back, which is the one sign of
    /// its end the agent gives. A subagent that is stopped or fails says nothing, and counts as
    /// running until the agent's process ends.
    private mutating func noteSubagentHandback(by id: String) {
        guard let index = toolCallIndices[id], case let .toolCall(call) = items[index],
              call.toolName == "SubagentHandback", call.status.isFinished,
              let parent = call.parentToolCallId, let parentIndex = toolCallIndices[parent]
        else { return }
        items[parentIndex].modifyToolCall { $0.backgroundWorkEnded = true }
    }

    /// Marks background tasks as ended. `ids` are Claude's task ids, not tool call ids.
    public mutating func endBackgroundTasks(_ ids: Set<String>) {
        for index in toolCallIndices.values {
            items[index].modifyToolCall { call in
                guard let task = call.backgroundTaskId ?? call.startedTaskID, ids.contains(task) else { return }
                call.backgroundWorkEnded = true
            }
        }
    }

    /// Whether a tool call of the main agent is still running.
    public var hasUnfinishedToolCall: Bool {
        toolCallIndices.values.contains { index in
            guard let call = items[index].toolCallValue else { return false }
            return !call.status.isFinished && !call.isRunningInBackground && call.parentToolCallId == nil && !call.startsSubagent
        }
    }

    /// After a cancel, calls that never finished will not finish; show them as cancelled.
    public mutating func markUnfinishedToolCallsCancelled() {
        markUnfinishedToolCallsCancelled(sparing: [])
    }

    mutating func markUnfinishedToolCallsCancelled(sparing spared: Set<String>) {
        for (id, index) in toolCallIndices where !spared.contains(id) {
            items[index].modifyToolCall { call in
                if !call.status.isFinished { call.status = .cancelled }
            }
        }
    }

    /// Shows one call as cancelled, unless it has finished already: the user refused it, and
    /// not every agent reports what became of it. A later update from the agent still counts.
    public mutating func markToolCallCancelled(id: String) {
        guard let index = toolCallIndices[id] else { return }
        items[index].modifyToolCall { call in
            if !call.status.isFinished { call.status = .cancelled }
        }
    }

    // MARK: Folding

    private mutating func append(_ chunk: ContentChunk, as role: Role) {
        if !startsNewMessage, let last = items.indices.last, items[last].role == role,
           Self.continues(items[last].message?.messageId, with: chunk.messageId)
        {
            items[last].modifyMessage { message in
                message.append(chunk.content)
                if message.messageId == nil { message.messageId = chunk.messageId }
            }
            return
        }
        var message = makeMessage(messageId: chunk.messageId)
        message.append(chunk.content)
        switch role {
        case .user: appendItem(.userMessage(message))
        case .agent: appendItem(.agentMessage(message))
        case .thought: appendItem(.agentThought(message))
        }
    }

    /// Chunks belong together unless both carry a message id and the ids differ. Agents that send
    /// no ids rely on the role change alone.
    private static func continues(_ current: String?, with next: String?) -> Bool {
        guard let current, let next else { return true }
        return current == next
    }

    mutating func appendItem(_ item: ChatItem) {
        items.append(item)
        startsNewMessage = false
        if case .agentMessage = item { lastAgentMessageIndex = items.count - 1 }
    }

    /// Items are found by their index, so what points at one moves along.
    mutating func removeFirstItems(_ count: Int) {
        guard count > 0 else { return }
        items.removeFirst(count)
        func moved(_ indices: [String: Int]) -> [String: Int] { indices.compactMapValues { $0 < count ? nil : $0 - count } }
        (toolCallIndices, compactionIndices, questionIndices) = (moved(toolCallIndices), moved(compactionIndices), moved(questionIndices))
        lastAgentMessageIndex = lastAgentMessageIndex.flatMap { $0 < count ? nil : $0 - count }
    }

    private mutating func makeMessage(messageId: String?) -> ChatMessage {
        defer { nextMessageNumber += 1 }
        return ChatMessage(id: Self.scoped("message-\(nextMessageNumber)", in: itemScope), messageId: messageId)
    }

    /// `id` with the scope of a subagent's transcript in front, when it has one.
    static func scoped(_ id: String, in scope: String?) -> String {
        guard let scope else { return id }
        return "\(scope)/\(id)"
    }
}
