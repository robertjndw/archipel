import Foundation

/// How much of a conversation is kept in memory. An agent on another machine decides how much it says,
/// and says it into chats nobody looks at as well.
public struct ChatTranscriptLimits: Sendable, Equatable {
    /// Bytes in one message, or in one text of a tool call. The middle of a longer one is left out.
    public var text: Int
    /// Bytes in all. Beyond it the oldest tool output goes first, as it does in the journal, and the
    /// oldest messages only when that isn't enough.
    public var total: Int
    /// Subagents beyond these are not taken in.
    public var subagents: Int

    public init(text: Int, total: Int, subagents: Int) {
        (self.text, self.total, self.subagents) = (text, total, subagents)
    }

    public static let remote = ChatTranscriptLimits(text: 1 << 20, total: 64 << 20, subagents: 500)
}

extension ChatTranscript {
    /// What is left of a tool call's output once it had to go.
    private static let shortOutput = 2 << 10

    /// How deep subagents may nest. They are gone through by recursion, and none go anywhere near it.
    static let subagentDepth = 16

    // MARK: Keeping to the limits

    /// Call after `update` was applied to the transcript of `session`, nil for the chat's own.
    mutating func keepToLimits(after update: SessionUpdate, in session: String?) {
        guard let limits else { return }
        if let session {
            modifySubagentTranscript(session) { $0.cutLongTexts(changedBy: update, to: limits.text) }
        } else {
            cutLongTexts(changedBy: update, to: limits.text)
        }
        noteGrowth(update.weight + 1024)
    }

    /// Weighing everything takes a moment, so it is only done when all that came could be too much.
    mutating func noteGrowth(_ bytes: Int) {
        guard let limits else { return }
        possibleWeight += bytes
        guard possibleWeight > limits.total else { return }
        possibleWeight = weight
        // With hardly anything left to grow into, the next update would weigh it all again.
        guard possibleWeight > limits.total / 8 * 7 else { return }
        drop(possibleWeight - limits.total / 4 * 3)
        possibleWeight = weight
    }

    /// Chunks add up. Not at every one of them: beyond the limit each cut moves half of it.
    private mutating func cutLongTexts(changedBy update: SessionUpdate, to limit: Int) {
        func cut(_ text: inout String) {
            if text.utf8.count > limit / 4 * 5 { text = text.withoutMiddle(over: limit) }
        }
        switch update {
        case .userMessageChunk, .agentMessageChunk, .agentThoughtChunk:
            guard let last = items.indices.last, let length = items[last].message?.text.utf8.count, length > limit / 4 * 5 else { return }
            items[last].modifyMessage { cut(&$0.text) }
        case let .toolCall(call):
            cutOutput(ofToolCall: call.toolCallId, cut)
        case let .toolCallUpdate(update):
            cutOutput(ofToolCall: update.toolCallId, cut)
        case let .compactionSummaryChunk(chunk):
            modifyCompaction(chunk.compactionId) { cut(&$0.summary.text) }
        case let .sessionMessageChunk(chunk):
            modifySessionMessage(chunk.messageId) { cut(&$0.content.text) }
        default:
            break
        }
    }

    private mutating func cutOutput(ofToolCall id: String, _ cut: (inout String) -> Void) {
        guard let index = toolCallIndices[id] else { return }
        items[index].modifyToolCall { call in
            guard var output = call.terminalOutput else { return }
            call.terminalOutput = nil
            cut(&output)
            call.terminalOutput = output
        }
    }

    // MARK: Dropping the oldest

    /// About how many bytes all of it takes.
    var weight: Int {
        var weight = items.reduce(0) { $0 + $1.weight } + sessionMessages.reduce(0) { $0 + $1.weight }
        weight += plans.reduce(0) { $0 + $1.weight }
        weight += subagents.reduce(0) { $0 + $1.weight } + subagentTranscripts.values.reduce(0) { $0 + $1.weight }
        return weight
    }

    /// Drops at least `bytes`, as far as there is something to drop. What a subagent did goes before
    /// what the chat's own agent did.
    private mutating func drop(_ bytes: Int) {
        var left = bytes
        let children = subagents.map(\.id)
        for id in children where left > 0 { modifySubagentTranscript(id) { left -= $0.shortenOldOutput(by: left) } }
        if left > 0 { left -= shortenOldOutput(by: left) }
        for id in children where left > 0 {
            var count = 0
            modifySubagentTranscript(id) { left -= $0.removeOldestItems(weighing: left, count: &count) }
            moveAnchors(of: id, by: count)
        }
        if left > 0 {
            var count = 0
            left -= removeOldestItems(weighing: left, count: &count)
            moveAnchors(of: nil, by: count)
            if count > 0 { isMissingBeginning = true }
        }
        for id in children where left > 0 { modifySubagentTranscript(id) { left -= $0.removeOldestExtras(weighing: left) } }
        if left > 0 { _ = removeOldestExtras(weighing: left) }
    }

    /// Leaves the start and the end of each. Returns how much that freed, as the ones below do.
    private mutating func shortenOldOutput(by bytes: Int) -> Int {
        var freed = 0
        for index in items.indices.dropLast() where freed < bytes {
            let before = items[index].weight
            guard before > 4 * Self.shortOutput else { continue }
            items[index].modifyToolCall { call in
                call.shorten(to: Self.shortOutput)
                call.content = call.content.map { $0.withoutMedia }
            }
            items[index].modifyMessage { $0.attachments.removeAll { $0.isMedia } }
            freed += before - items[index].weight
        }
        return freed
    }

    private mutating func removeOldestItems(weighing bytes: Int, count: inout Int) -> Int {
        var freed = 0
        while freed < bytes, count < items.count - 1 {
            freed += items[count].weight
            count += 1
        }
        removeFirstItems(count)
        return freed
    }

    private mutating func moveAnchors(of parent: String?, by count: Int) {
        guard count > 0 else { return }
        for index in subagents.indices where subagents[index].parentSessionId == parent {
            subagents[index].anchorIndex = max(0, subagents[index].anchorIndex - count)
        }
    }

    private mutating func removeOldestExtras(weighing bytes: Int) -> Int {
        var freed = 0
        let messages = sessionMessages.prefix { message in
            guard freed < bytes else { return false }
            freed += message.weight
            return true
        }.count
        removeFirstSessionMessages(messages)
        while freed < bytes, plans.count > 1, let plan = oldestPlan {
            freed += plan.weight
            removePlan(plan.id)
        }
        return freed
    }
}

private extension ChatMessage {
    var weight: Int { text.utf8.count + attachments.reduce(0) { $0 + $1.weight } + (messageId?.utf8.count ?? 0) }
}

private extension ChatItem {
    /// Every item also costs what the app keeps about it.
    var weight: Int {
        1024 + (message?.weight ?? {
            switch self {
            case let .toolCall(call): call.weight
            case let .compaction(compaction): compaction.summary.weight + (compaction.error?.utf8.count ?? 0) + compaction.compactionId.utf8.count
            case let .question(question):
                question.message.utf8.count + {
                    if case let .answered(answers) = question.outcome { answers.reduce(0) { $0 + $1.label.utf8.count + $1.value.utf8.count } } else { 0 }
                }()
            default: 0
            }
        }())
    }
}

private extension ChatSessionMessage {
    var weight: Int { content.weight + 1024 }
}

private extension ChatSubagent {
    var weight: Int { (title?.utf8.count ?? 0) + (description?.utf8.count ?? 0) + (additionalDirectories ?? []).reduce(0) { $0 + $1.utf8.count } + id.utf8.count * 3 + 4096 }
}

private extension ChatPlan {
    var weight: Int {
        switch content {
        case let .entries(entries): entries.reduce(256) { $0 + $1.content.utf8.count + 64 }
        case let .markdown(text, _): text.utf8.count + 256
        }
    }
}

private extension ContentBlock {
    /// Something that is no use in part.
    var isMedia: Bool {
        switch self {
        case .image, .audio: true
        case let .resource(resource): if case .blob = resource.contents { true } else { false }
        case .text, .resourceLink, .unknown: false
        }
    }
}

private extension ToolCallContent {
    var withoutMedia: ToolCallContent {
        if case let .content(block) = self, block.isMedia { .content(.text(.leftOutNote)) } else { self }
    }
}
