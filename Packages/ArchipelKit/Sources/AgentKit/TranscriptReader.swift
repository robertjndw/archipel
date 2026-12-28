import ArchipelCore
import Foundation

/// Reads what an agent writes to its conversation file that its hooks never report. The file only
/// ever grows at the end: `lookForInterruption(at:since:)` relies on that.
public protocol TranscriptReader: Sendable {
    /// When the session's prompt cache goes cold, or nil when the transcript does not say.
    func promptCache(at url: URL) -> PromptCacheState?
    /// The interruption the conversation ends on, or nil when its newest message is anything else:
    /// then the turn was not interrupted, or the conversation has moved on since.
    func interruption(at url: URL) -> TranscriptInterruption?
    /// The background tasks and subagents that ended or were stopped after `date`.
    func endedTasks(at url: URL, since date: Date) -> [TaskEnd]
    /// Tasks that ended but that the agent, or the subagent that started them, hasn't handled yet.
    func unhandledTaskEnds(at url: URL) -> [TaskEnd]
}

extension TranscriptReader {
    /// `interruption(at:)`, without reading a transcript that has not changed since `last`. A
    /// working session is looked at every few seconds, and most looks find the file as it was.
    public func lookForInterruption(at url: URL, since last: TranscriptStamp?) -> TranscriptLook {
        // Taken before reading: a line written in between then shows as a change next time.
        let stamp = TranscriptStamp(of: url)
        if let stamp, stamp == last { return .unchanged }
        return .read(interruption(at: url), stamp: stamp)
    }
}

/// Where a turn ended without a result, as the transcript records it: the user stopped it, or an
/// error did.
public struct TranscriptInterruption: Equatable, Sendable {
    /// The transcript entry's id, so the same interruption is not acted on twice.
    public var id: String
    public var date: Date
    /// The error's text, nil when the user stopped the turn. Only from an agent that has no hook for
    /// errors.
    public var error: String?

    public init(id: String, date: Date, error: String? = nil) {
        self.id = id
        self.date = date
        self.error = error
    }

    public var event: AgentEvent { error.map { .turnFailed(message: $0) } ?? .turnInterrupted }
}

/// What a transcript file looked like from outside at one look. Transcripts are only appended to,
/// so a file with the same stamp has the same end.
public struct TranscriptStamp: Equatable, Sendable {
    public var size: UInt64
    public var modified: Date

    public init(size: UInt64, modified: Date) {
        self.size = size
        self.modified = modified
    }

    /// Nil when the file cannot be examined, as before the agent has written its first line.
    public init?(of url: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? UInt64,
              let modified = attributes[.modificationDate] as? Date
        else { return nil }
        self.init(size: size, modified: modified)
    }
}

public enum TranscriptLook: Equatable, Sendable {
    /// Nothing was written since the look that gave the stamp, so what it found still holds.
    case unchanged
    /// The stamp is nil when the file could not be examined; the next look reads again then.
    case read(TranscriptInterruption?, stamp: TranscriptStamp?)
}
