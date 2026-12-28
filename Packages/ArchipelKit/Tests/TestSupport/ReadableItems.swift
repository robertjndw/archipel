import ACPKit

extension ChatTranscript {
    /// Items reduced to what a reader sees, so live and replayed transcripts can be compared.
    public var readableItems: [String] {
        items.map { item in
            switch item {
            case let .userMessage(message): "user: \(message.text)"
            case let .agentMessage(message): "agent: \(message.text)"
            case let .agentThought(message): "thought: \(message.text)"
            case let .toolCall(call): "tool \(call.toolCallId) \(call.kind.rawValue) \(call.status.rawValue): \(call.title)"
            case let .turnStop(stop): "stopped: \(stop.reason.rawString)"
            case let .compaction(compaction): "compaction \(compaction.compactionId) \(compaction.status.rawString): \(compaction.summary.text)"
            case let .question(question): "question \(question.outcome): \(question.message)"
            }
        }
    }
}
