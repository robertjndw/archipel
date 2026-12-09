import Foundation

/// A session's last message as one short line for a notification or a sidebar row. Messages that
/// are already short need no model, only their light markdown taken out.
public enum AttentionLine {
    /// Matches what the model is asked for, so a message that fits reads like a written line would.
    public static let maxLength = 120

    /// `message` as its own line, or nil when it is too long or too structured to read as one and a
    /// model has to write the line. Expects a `SessionActivity.lastMessage`, which is already on one
    /// line and ends in "…" when it was cut.
    public static func withoutModel(_ message: String) -> String? {
        // Cut at the activity's limit, so far longer than a line, and the cut may sit inside markup.
        guard !message.hasSuffix("…"), !isStructured(message) else { return nil }
        let plain = plainText(message)
        guard !plain.isEmpty, plain.count <= maxLength else { return nil }
        return plain
    }

    /// Code blocks, tables, headings and lists lose their meaning once flattened onto one line, and
    /// stripping their markers would leave a run-on sentence. Those go to the model.
    static func isStructured(_ message: String) -> Bool {
        if message.contains("```") { return true }
        if message.range(of: #"\|\s*:?-{3,}:?\s*\|"#, options: .regularExpression) != nil { return true }
        if message.range(of: #"(^|\s)#{1,6}\s"#, options: .regularExpression) != nil { return true }
        // One marker is often a hyphen in prose ("Done - tests pass"); two make a list.
        let listMarkers = try? NSRegularExpression(pattern: #"(^|\s)([-*+•]|\d+[.)])\s+(?=\S)"#)
        let range = NSRange(message.startIndex..., in: message)
        return (listMarkers?.numberOfMatches(in: message, range: range) ?? 0) >= 2
    }

    /// Inline markdown taken out: emphasis, inline code, links (which keep their text) and a leading
    /// quote or bullet.
    static func plainText(_ message: String) -> String {
        var text = message
        text = text.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*(>\s*|[-*+•]\s+)"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(\*\*|__|~~|`)"#, with: "", options: .regularExpression)
        // Single `*` or `_` only count as emphasis next to a word, so snake_case and `a * b` survive.
        text = text.replacingOccurrences(
            of: #"(?<![\w*])[*_](?=\S)([^*_]+?)(?<=\S)[*_](?![\w*])"#, with: "$1", options: .regularExpression
        )
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

/// The condensed lines of sessions' last messages, in memory only. A line belongs to the exact message
/// it was made from: once the session says something else, the line no longer describes it.
public struct AttentionLines: Sendable {
    public enum Display: Equatable, Sendable {
        /// Show the message as it is: there is no line for it, or its making failed.
        case raw
        case line(String)
        /// A line for exactly this message is being written.
        case pending
    }

    private enum State: Equatable, Sendable {
        case pending(generation: Int)
        case ready(String)
        case failed
    }

    private struct Entry: Equatable, Sendable {
        var source: String
        var state: State
    }

    private var entries: [UUID: Entry] = [:]
    private var lastGeneration = 0

    public init() {}

    /// Marks a line for `source` as being written, replacing whatever `id` had. The result only
    /// counts when settled with the returned generation, so a slow reply about an older message
    /// cannot overwrite the line of a newer one.
    public mutating func begin(_ id: UUID, source: String) -> Int {
        lastGeneration += 1
        entries[id] = Entry(source: source, state: .pending(generation: lastGeneration))
        return lastGeneration
    }

    /// A line that needed no writing.
    public mutating func set(_ id: UUID, source: String, line: String) {
        entries[id] = Entry(source: source, state: .ready(line))
    }

    /// False when `generation` was superseded or forgotten in the meantime, and nothing changed.
    @discardableResult
    public mutating func settle(_ id: UUID, generation: Int, line: String?) -> Bool {
        guard let entry = entries[id], entry.state == .pending(generation: generation) else { return false }
        entries[id]?.state = line.map(State.ready) ?? .failed
        return true
    }

    public mutating func forget(_ id: UUID) {
        entries[id] = nil
    }

    public func isPending(_ id: UUID, source: String) -> Bool {
        guard let entry = entries[id], entry.source == source, case .pending = entry.state else { return false }
        return true
    }

    /// What to show for the message of `activity`. A request's own text is never replaced: what an
    /// agent asks permission for must read exactly as it asked.
    public func display(for id: UUID, activity: SessionActivity) -> Display {
        guard let message = activity.lastMessage, activity.pendingRequest?.summary == nil,
              let entry = entries[id], entry.source == message
        else { return .raw }
        switch entry.state {
        case .pending: return .pending
        case .ready(let line): return .line(line)
        case .failed: return .raw
        }
    }

    public func line(for id: UUID, activity: SessionActivity) -> String? {
        if case .line(let line) = display(for: id, activity: activity) { return line }
        return nil
    }
}

/// Notifications that wait a moment for their text, kept in the order they were asked for: a banner
/// that is ready must not overtake an older one still waiting, or two sessions finishing together
/// would show up swapped.
public struct BannerQueue<Item> {
    private struct Entry {
        var id: UUID
        var item: Item
        var deadline: ContinuousClock.Instant
    }

    private var entries: [Entry] = []

    public init() {}

    public var isEmpty: Bool { entries.isEmpty }

    /// When the front entry has to go out whether ready or not.
    public var nextDeadline: ContinuousClock.Instant? { entries.first?.deadline }

    public func contains(_ id: UUID) -> Bool {
        entries.contains { $0.id == id }
    }

    /// Drops what `id` was waiting to say. A newer event of the same session replaces it.
    public mutating func remove(_ id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func append(_ item: Item, for id: UUID, deadline: ContinuousClock.Instant) {
        remove(id)
        entries.append(Entry(id: id, item: item, deadline: deadline))
    }

    /// Takes entries from the front, in order, while each is ready or out of time. Stops at the first
    /// that may still wait, holding back everything behind it.
    public mutating func takeDue(at now: ContinuousClock.Instant, isReady: (Item) -> Bool) -> [Item] {
        var due: [Item] = []
        while let first = entries.first, first.deadline <= now || isReady(first.item) {
            due.append(first.item)
            entries.removeFirst()
        }
        return due
    }
}
