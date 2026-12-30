import Foundation
import Synchronization

/// What an agent may put on this Mac. One on another machine isn't trusted by it, and could otherwise
/// fill its memory. Ordinary use stays far below all of this.
public struct ACPLimits: Sendable, Equatable {
    /// Bytes in one message. A longer one ends the connection.
    public var message = 256 << 20
    /// Bytes in one text of an update. The middle of a longer one is left out.
    public var text: Int?
    /// Bytes in one request to the user. A larger one is refused.
    public var request: Int?
    /// Requests that wait for the user at a time. More are refused.
    public var openRequests: Int?
    /// Bytes read and not taken by whoever reads the events. The agent has to wait beyond that.
    public var unhandled: Int?

    public init() {}

    /// For an agent on this Mac.
    public static let local = ACPLimits()

    /// A message can still be an image, and a request the change of a big file.
    public static let remote: ACPLimits = {
        var limits = ACPLimits()
        limits.message = 32 << 20
        limits.text = ChatTranscriptLimits.remote.text
        limits.request = 4 << 20
        limits.openRequests = 50
        limits.unhandled = 2 << 20
        return limits
    }()
}

/// Makes the reader of a connection wait for whoever takes its events.
///
/// The reader adds what it read, and says so in an `ACPEvent.read` behind the events that came of it.
/// Whoever gets that calls `take`.
final class ReadingPace: Sendable {
    private struct State {
        var held = 0
        var isOver = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let limit: Int
    private let state = Mutex(State())

    init(limit: Int) { self.limit = limit }

    /// Adds `bytes` and waits while there is too much. For one reader.
    func add(_ bytes: Int) async {
        state.withLock { $0.held += bytes }
        await withCheckedContinuation { continuation in
            let goesOn = state.withLock { state in
                guard state.held > limit, !state.isOver else { return true }
                state.waiter = continuation
                return false
            }
            if goesOn { continuation.resume() }
        }
    }

    func take(_ bytes: Int) {
        resume { $0.held -= bytes }
    }

    /// Nobody waits any more.
    func end() {
        resume { $0.isOver = true }
    }

    private func resume(_ change: @Sendable (inout State) -> Void) {
        let waiter: CheckedContinuation<Void, Never>? = state.withLock { state in
            change(&state)
            guard state.held <= limit || state.isOver else { return nil }
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }
}

// MARK: - Shortening

extension String {
    /// Goes where the middle of a text was.
    static var leftOutNote: String { String(localized: "[Part of this text was left out because it is too long.]") }

    /// The start and the end when there are more than `limit` bytes.
    public func withoutMiddle(over limit: Int) -> String {
        guard utf8.count > limit else { return self }
        func boundary(_ offset: Int) -> Index {
            var index = utf8.index(utf8.startIndex, offsetBy: offset)
            while index > startIndex, index.samePosition(in: unicodeScalars) == nil { index = utf8.index(before: index) }
            return index
        }
        return "\(self[..<boundary(limit / 2)])\n\n\(Self.leftOutNote)\n\n\(self[boundary(utf8.count - limit / 2)...])"
    }
}

extension JSONValue {
    /// About how many bytes it takes.
    var weight: Int {
        switch self {
        case .null, .bool, .number: 32
        case let .string(text): text.utf8.count + 32
        case let .array(items): items.reduce(32) { $0 + $1.weight }
        case let .object(fields): fields.reduce(32) { $0 + $1.key.utf8.count + $1.value.weight }
        }
    }

    func shortened(to limit: Int) -> JSONValue {
        guard weight > limit else { return self }
        let short = shorteningTexts(to: limit)
        return short.weight > 4 * limit ? .string(.leftOutNote) : short
    }

    private func shorteningTexts(to limit: Int) -> JSONValue {
        switch self {
        case .null, .bool, .number: self
        case let .string(text): .string(text.withoutMiddle(over: limit))
        case let .array(items): .array(items.map { $0.shorteningTexts(to: limit) })
        case let .object(fields): .object(fields.mapValues { $0.shorteningTexts(to: limit) })
        }
    }
}

extension ContentBlock {
    var weight: Int {
        switch self {
        case let .text(text): text.utf8.count + 64
        case let .image(data, _, uri): data.utf8.count + (uri?.utf8.count ?? 0) + 64
        case let .audio(data, _): data.utf8.count + 64
        case let .resourceLink(link): link.uri.utf8.count + link.name.utf8.count + (link.title?.utf8.count ?? 0) + (link.description?.utf8.count ?? 0) + 128
        case let .resource(resource):
            switch resource.contents {
            case let .text(text), let .blob(text): resource.uri.utf8.count + text.utf8.count + 64
            }
        case let .unknown(raw): raw.weight
        }
    }

    /// Pictures and the like stay whole: part of one is nothing.
    func shortened(to limit: Int) -> ContentBlock {
        switch self {
        case let .text(text):
            return .text(text.withoutMiddle(over: limit))
        case var .resource(resource):
            guard case let .text(text) = resource.contents else { return self }
            resource.contents = .text(text.withoutMiddle(over: limit))
            return .resource(resource)
        case let .unknown(raw):
            return .unknown(raw.shortened(to: limit))
        case .image, .audio, .resourceLink:
            return self
        }
    }
}

extension ToolCallContent {
    var weight: Int {
        switch self {
        case let .content(block): block.weight
        case let .diff(path, old, new): path.utf8.count + (old?.utf8.count ?? 0) + new.utf8.count + 64
        case let .terminal(id), let .session(id): id.utf8.count + 64
        case .stored: 256
        case let .unknown(raw): raw.weight
        }
    }

    func shortened(to limit: Int) -> ToolCallContent {
        switch self {
        case let .content(block): .content(block.shortened(to: limit))
        // Comparing two halves would show changes nobody made.
        case let .diff(path, _, _): weight > 4 * limit ? .content(.text("\(path)\n\(String.leftOutNote)")) : self
        case .terminal, .session, .stored: self
        case let .unknown(raw): .unknown(raw.shortened(to: limit))
        }
    }

    static func shortened(_ content: [ToolCallContent], to limit: Int) -> [ToolCallContent] {
        var kept: [ToolCallContent] = []
        var weight = 0
        for piece in content {
            let short = piece.shortened(to: limit)
            if case .content(.image) = short {} else { weight += short.weight }
            guard weight <= 4 * limit else { return kept + [.content(.text(.leftOutNote))] }
            kept.append(short)
        }
        return kept
    }
}

extension ToolCallUpdate {
    mutating func shorten(to limit: Int) {
        title = title?.withoutMiddle(over: limit)
        content = content.map { ToolCallContent.shortened($0, to: limit) }
        rawInput = rawInput?.shortened(to: limit)
        rawOutput = rawOutput?.shortened(to: limit)
        meta = meta?.shortened(to: limit)
        if let all = locations, let short = ToolCallLocation.shortened(all, to: limit) { (locations, hasUnreadableLocations) = (short, true) }
    }
}

extension ToolCall {
    mutating func shorten(to limit: Int) {
        title = title.withoutMiddle(over: limit)
        content = ToolCallContent.shortened(content, to: limit)
        rawInput = rawInput?.shortened(to: limit)
        rawOutput = rawOutput?.shortened(to: limit)
        meta = meta?.shortened(to: limit)
        terminalOutput = terminalOutput?.withoutMiddle(over: limit)
        if let short = ToolCallLocation.shortened(locations, to: limit) { (locations, hasUnreadableLocations) = (short, true) }
    }

    var weight: Int {
        var weight = toolCallId.utf8.count * 3 + title.utf8.count + 1024
        weight += content.reduce(0) { $0 + $1.weight } + locations.reduce(0) { $0 + $1.path.utf8.count + 32 }
        weight += (rawInput?.weight ?? 0) + (rawOutput?.weight ?? 0) + (meta?.weight ?? 0) + (terminalOutput?.utf8.count ?? 0)
        return weight
    }
}

extension ToolCallLocation {
    /// The first ones, or nil when all fit.
    static func shortened(_ locations: [ToolCallLocation], to limit: Int) -> [ToolCallLocation]? {
        var weight = 0
        let kept = locations.prefix { location in
            weight += location.path.utf8.count + 32
            return weight <= limit
        }
        return kept.count < locations.count ? Array(kept) : nil
    }
}

extension SessionUpdate {
    /// For an update that came in more than `limit` bytes. Nil for one that has no reason to be that
    /// long, such as a title.
    func shortened(to limit: Int) -> SessionUpdate? {
        func short(_ chunk: ContentChunk) -> ContentChunk {
            ContentChunk(content: chunk.content.shortened(to: limit), messageId: chunk.messageId, meta: nil)
        }
        func short(_ blocks: Patch<[ContentBlock]>) -> Patch<[ContentBlock]> {
            guard case let .set(blocks) = blocks else { return blocks }
            return .set(blocks.map { $0.shortened(to: limit) })
        }
        guard identifiers.allSatisfy({ $0.utf8.count <= Self.identifierLimit }) else { return nil }
        switch self {
        case let .userMessageChunk(chunk): return .userMessageChunk(short(chunk))
        case let .agentMessageChunk(chunk): return .agentMessageChunk(short(chunk))
        case let .agentThoughtChunk(chunk): return .agentThoughtChunk(short(chunk))
        case var .toolCall(call):
            call.shorten(to: limit)
            return .toolCall(call)
        case var .toolCallUpdate(update):
            update.shorten(to: limit)
            return .toolCallUpdate(update)
        case let .planUpdate(.markdown(id, content, path)):
            return .planUpdate(.markdown(planId: id, content: content.withoutMiddle(over: limit), path: path))
        case var .compaction(update):
            (update.summary, update.meta) = (short(update.summary), nil)
            return .compaction(update)
        case let .compactionSummaryChunk(chunk):
            return .compactionSummaryChunk(CompactionSummaryChunk(compactionId: chunk.compactionId, content: chunk.content.shortened(to: limit)))
        case var .sessionMessage(message):
            (message.content, message.meta) = (short(message.content), nil)
            return .sessionMessage(message)
        case let .sessionMessageChunk(chunk):
            return .sessionMessageChunk(SessionMessageChunk(messageId: chunk.messageId, content: chunk.content.shortened(to: limit)))
        case .plan, .planUpdate, .planRemoved, .availableCommands, .currentMode, .configOptions, .sessionInfo, .usage, .notice, .subagent, .unknown:
            return nil
        }
    }

    private static let identifierLimit = 1024

    private var identifiers: [String] {
        switch self {
        case let .userMessageChunk(chunk), let .agentMessageChunk(chunk), let .agentThoughtChunk(chunk): chunk.messageId.map { [$0] } ?? []
        case let .toolCall(call): [call.toolCallId]
        case let .toolCallUpdate(update): [update.toolCallId]
        case let .planUpdate(content): content.planId.map { [$0] } ?? []
        case let .compaction(update): [update.compactionId]
        case let .compactionSummaryChunk(chunk): [chunk.compactionId]
        case let .sessionMessage(message): [message.messageId]
        case let .sessionMessageChunk(chunk): [chunk.messageId]
        default: []
        }
    }

    /// About how much more a transcript holds after it.
    var weight: Int {
        switch self {
        case let .userMessageChunk(chunk), let .agentMessageChunk(chunk), let .agentThoughtChunk(chunk): chunk.content.weight + (chunk.messageId?.utf8.count ?? 0)
        case let .toolCall(call): call.weight
        case let .toolCallUpdate(update): update.asToolCall.weight
        case let .planUpdate(.markdown(_, content, _)): content.utf8.count + 256
        case let .planUpdate(.items(_, entries)): entries.reduce(256) { $0 + $1.content.utf8.count + 64 }
        case let .compaction(update):
            if case let .set(blocks) = update.summary { blocks.reduce(256) { $0 + $1.weight } } else { 256 }
        case let .compactionSummaryChunk(chunk): chunk.content.weight
        case let .subagent(update): update.weight
        case let .sessionMessage(message):
            if case let .set(blocks) = message.content { blocks.reduce(1024) { $0 + $1.weight } } else { 1024 }
        case let .sessionMessageChunk(chunk): chunk.content.weight + 1024
        // Each replaces the last of its kind.
        case .plan, .planUpdate, .planRemoved, .availableCommands, .currentMode, .configOptions, .sessionInfo, .usage, .notice, .unknown: 0
        }
    }
}

extension SubagentUpdate {
    var weight: Int {
        func size(_ text: Patch<String>) -> Int { if case let .set(text) = text { text.utf8.count } else { 0 } }
        let folders = if case let .set(folders) = additionalDirectories { folders.reduce(0) { $0 + $1.utf8.count + 32 } } else { 0 }
        return size(title) + size(description) + size(cwd) + folders + sessionId.utf8.count * 3 + 1024
    }
}

extension SessionUpdate {
    /// Titles and the like are drawn in one line or a few, whatever is in them. Nil for an update that is
    /// nothing but far too long names.
    func withShortLabels() -> SessionUpdate? {
        let limit = 4000
        func short(_ text: Patch<String>) -> Patch<String> {
            if case let .set(text) = text { .set(text.withoutMiddle(over: limit)) } else { text }
        }
        func short(_ entries: [PlanEntry]) -> [PlanEntry] {
            entries.prefix(1000).map { PlanEntry(content: $0.content.withoutMiddle(over: limit), priority: $0.priority, status: $0.status) }
        }
        switch self {
        case let .plan(entries):
            return .plan(short(entries))
        case let .planUpdate(.items(id, entries)):
            return .planUpdate(.items(planId: id, entries: short(entries)))
        case var .sessionInfo(info):
            info.title = info.title?.withoutMiddle(over: limit)
            return .sessionInfo(info)
        case var .notice(notice):
            (notice.title, notice.description) = (notice.title.withoutMiddle(over: limit), notice.description?.withoutMiddle(over: limit))
            return .notice(notice)
        case var .subagent(update):
            (update.title, update.description) = (short(update.title), short(update.description))
            return update.weight > 64 << 10 ? nil : .subagent(update)
        default:
            return self
        }
    }
}
