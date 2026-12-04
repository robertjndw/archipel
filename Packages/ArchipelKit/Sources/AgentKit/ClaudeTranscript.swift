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

    /// Claude runs no hook when the user stops a turn, but it does write a line of its own to the
    /// transcript. Its `uuid` is the interruption's id.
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
