import ArchipelCore
import Foundation

/// Reads how the last turn ended out of a Codex session log (JSONL). Codex has no hook for a turn
/// that ends in an error, and one for an interruption would be one more for the user to trust.
struct CodexTranscript: TranscriptReader {
    /// Codex marks the start and the end of every turn with an event of its own.
    static func interruption(inTail data: Data) -> TranscriptInterruption? {
        // Newest first. A read can start mid-line; that line fails to parse and is skipped.
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            // Cheap check first: some lines are huge.
            guard marks.contains(where: { line.range(of: $0) != nil }),
                  let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  object["type"] as? String == "event_msg",
                  let event = object["payload"] as? [String: Any], let type = event["type"] as? String, turnEvents.contains(type)
            else { continue }
            let error = (event["error"] as? [String: Any]).map { HookDecoder.nonEmptyString($0["message"]) ?? "" }
            // A finished turn reported its result through a hook, and one that made way for another
            // is followed by that one.
            guard type == "turn_aborted" ? event["reason"] as? String != "replaced" : type.hasSuffix("_complete") && error != nil,
                  let turn = event["turn_id"] as? String,
                  let date = (object["timestamp"] as? String).flatMap({
                      try? Date($0, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
                  })
            else { return nil }
            return TranscriptInterruption(id: turn, date: date, error: error)
        }
        return nil
    }

    /// Codex renamed the first two and reads both.
    private static let turnEvents: Set<String> = ["task_started", "task_complete", "turn_started", "turn_complete", "turn_aborted"]
    private static let marks = turnEvents.map { Data("\"\($0)\"".utf8) }

    func interruption(at url: URL) -> TranscriptInterruption? {
        FileTail.read(of: url, maxBytes: 256 << 10).flatMap { Self.interruption(inTail: $0) }
    }

    /// Codex lists no background tasks, and its log says nothing about when the cache goes cold.
    func promptCache(at url: URL) -> PromptCacheState? { nil }
    func endedTasks(at url: URL, since date: Date) -> [TaskEnd] { [] }
    func unhandledTaskEnds(at url: URL) -> [TaskEnd] { [] }
}
