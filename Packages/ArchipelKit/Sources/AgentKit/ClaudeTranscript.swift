import ArchipelCore
import Foundation

/// Reads cache activity and interruptions out of a Claude Code transcript (JSONL).
struct ClaudeTranscript: TranscriptReader {
    /// Every request that reads or writes the cache restarts its TTL, and a request that wrote cache
    /// says which TTL it asked for. One that only read it does not, so that falls back to the TTL of
    /// the newest earlier request that wrote. Nil when none is known.
    static func cacheState(inTail data: Data) -> PromptCacheState? {
        var newestID: String?
        var earliest: Date?
        var ttl: TimeInterval?

        // Newest first. A read can start mid-line; that line fails to parse and is skipped.
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let request = request(from: line) else { continue }
            if newestID == nil { newestID = request.id }
            if request.id == newestID {
                // One API response is written as a line per content block. The timestamp is written
                // once the response is complete, so the earliest line is the closest to the request.
                if let date = request.date { earliest = min(earliest ?? date, date) }
                if ttl == nil { ttl = request.ttl }
                continue
            }
            if ttl == nil { ttl = request.ttl }
            if ttl != nil { break }
        }
        guard let earliest, let ttl else { return nil }
        return PromptCacheState(lastRequestAt: earliest, ttl: ttl)
    }

    func promptCache(at url: URL) -> PromptCacheState? {
        FileTail.read(of: url, maxBytes: 1 << 20).flatMap { Self.cacheState(inTail: $0) }
    }

    /// What Claude writes as the user's message when a turn is interrupted with Esc, and when a
    /// permission prompt is dismissed. Matched whole: text that merely starts like one can come
    /// from anywhere, such as a prompt quoting it.
    static let interruptionMarkers: Set<String> = [
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
    ]

    /// Claude only has a hook for a stopped turn in newer versions, but every version writes a line of
    /// its own to the transcript. Its `uuid` is the interruption's id.
    static func interruption(inTail data: Data) -> TranscriptInterruption? {
        // Newest first. A read can start mid-line; that line fails to parse and is skipped.
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = object["type"] as? String, type == "user" || type == "assistant",
                  // Subagents write their own messages, and those say nothing about the main turn.
                  object["isSidechain"] as? Bool != true,
                  // Claude writes the body of a slash command or a skill as a user message of its
                  // own, flagged as meta. That text comes from the repository, not from the user
                  // stopping anything, and it is not where the conversation stands either.
                  object["isMeta"] as? Bool != true
            else { continue }
            guard type == "user",
                  let message = object["message"] as? [String: Any],
                  isInterruption(message["content"]),
                  let id = object["uuid"] as? String,
                  let date = (object["timestamp"] as? String).flatMap({
                      try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                  })
            else { return nil }
            return TranscriptInterruption(id: id, date: date)
        }
        return nil
    }

    /// Only the last few lines matter, and the interruption is a short one.
    func interruption(at url: URL) -> TranscriptInterruption? {
        FileTail.read(of: url, maxBytes: 256 << 10).flatMap { Self.interruption(inTail: $0) }
    }

    private static func isInterruption(_ content: Any?) -> Bool {
        if let text = content as? String { return interruptionMarkers.contains(text) }
        // The rejected tool's result can sit in the same message. Only the message's own text
        // counts: what a tool printed is in a result block, whatever it says.
        guard let blocks = content as? [[String: Any]] else { return false }
        return blocks.contains { block in
            block["type"] as? String == "text" && (block["text"] as? String).map(interruptionMarkers.contains) == true
        }
    }

    /// Claude queues a notification for itself whenever a task ends. When the user stops a task no
    /// hook runs, so this is the only trace of it.
    static func endedTasks(inTail data: Data, since date: Date) -> [TaskEnd] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { line in
            // Cheap check first: some lines are huge.
            let isNotice = line.range(of: Data("<task-notification>".utf8)) != nil
            guard isNotice || (line.range(of: Data("\"toolUseResult\"".utf8)) != nil && line.range(of: Data("\"task_id\"".utf8)) != nil),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let end = object["type"] as? String == "queue-operation"
                      ? (object["operation"] as? String == "enqueue" ? noticedEnd(object) : nil)
                      : stoppedByClaude(object),
                  end.date >= date
            else { return nil }
            return end
        }
    }

    /// Only looks at queue entries, since the same text can be quoted in any message.
    private static func noticedEnd(_ object: [String: Any]) -> TaskEnd? {
        guard let text = object["content"] as? String, text.hasPrefix("<task-notification>"),
              let id = element("task-id", in: text), let date = timestamp(object)
        else { return nil }
        if let status = element("status", in: text) {
            return TaskEnd(id: id, date: date, wasStopped: status == "killed" || status == "stopped")
        }
        // Monitor events have no status. That includes the last one, sent when it expires.
        guard let event = element("event", in: text), event.contains("[Monitor expired after") || event.contains("[Monitor timed out") else { return nil }
        return TaskEnd(id: id, date: date, wasStopped: false)
    }

    /// A task Claude stops with its TaskStop tool gets no notification, only the tool's result.
    private static func stoppedByClaude(_ object: [String: Any]) -> TaskEnd? {
        guard object["type"] as? String == "user", let result = object["toolUseResult"] as? [String: Any],
              result["task_type"] != nil, let id = result["task_id"] as? String, let date = timestamp(object)
        else { return nil }
        return TaskEnd(id: id, date: date, wasStopped: true)
    }

    /// Notifications still waiting in Claude's queue. Claude starts another turn for them once the
    /// current one ends.
    ///
    /// The queue isn't first in, first out, because it also holds notifications for subagents. An
    /// entry is gone once it was removed or showed up as a prompt.
    static func unhandledTaskEnds(inTail data: Data) -> [TaskEnd] {
        var queue: [(content: String, end: TaskEnd)] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.range(of: Data("<task-notification>".utf8)) != nil,
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
            else { continue }
            switch (object["type"] as? String, object["operation"] as? String) {
            case ("queue-operation", "enqueue"):
                if let content = object["content"] as? String, let end = noticedEnd(object) { queue.append((content, end)) }
            case ("queue-operation", "remove"):
                if let index = queue.firstIndex(where: { $0.content == object["content"] as? String }) { queue.remove(at: index) }
            case ("user", _):
                guard let text = promptText(object), text.hasPrefix("<task-notification>"), let id = element("task-id", in: text),
                      let index = queue.firstIndex(where: { $0.end.id == id })
                else { continue }
                queue.remove(at: index)
            default:
                continue
            }
        }
        // No turn follows for a task the user stopped.
        return queue.map(\.end).filter { !$0.wasStopped }
    }

    private static func promptText(_ object: [String: Any]) -> String? {
        let content = (object["message"] as? [String: Any])?["content"]
        return content as? String ?? (content as? [[String: Any]])?.lazy.compactMap { $0["text"] as? String }.first
    }

    func unhandledTaskEnds(at url: URL) -> [TaskEnd] {
        FileTail.read(of: url, maxBytes: 256 << 10).map { Self.unhandledTaskEnds(inTail: $0) } ?? []
    }

    private static func timestamp(_ object: [String: Any]) -> Date? {
        (object["timestamp"] as? String).flatMap { try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
    }

    /// The first `name` element. Claude's own come before anything the task printed.
    private static func element(_ name: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return String(text[open.upperBound..<close.lowerBound])
    }

    /// Little is written between turns, so the end of the file is enough.
    func endedTasks(at url: URL, since date: Date) -> [TaskEnd] {
        FileTail.read(of: url, maxBytes: 1 << 20).map { Self.endedTasks(inTail: $0, since: date) } ?? []
    }

    private struct Request {
        var id: String
        var date: Date?
        var ttl: TimeInterval?
    }

    private static func request(from line: Data.SubSequence) -> Request? {
        // Cheap check first: most lines are not assistant messages and some are huge.
        guard line.range(of: Data(#""usage""#.utf8)) != nil,
              let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              object["type"] as? String == "assistant",
              object["isSidechain"] as? Bool != true,
              let message = object["message"] as? [String: Any],
              let id = message["id"] as? String,
              message["model"] as? String != "<synthetic>",
              let usage = message["usage"] as? [String: Any]
        else { return nil }
        let creation = usage["cache_creation"] as? [String: Any]
        let ttl: TimeInterval? = if hasTokens(creation?["ephemeral_1h_input_tokens"]) {
            3600
        } else if hasTokens(creation?["ephemeral_5m_input_tokens"]) {
            300
        } else {
            nil
        }
        let date = (object["timestamp"] as? String).flatMap {
            try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        return Request(id: id, date: date, ttl: ttl)
    }

    private static func hasTokens(_ value: Any?) -> Bool {
        UsageDecoder.number(value).map { $0.isFinite && $0 > 0 } ?? false
    }
}
