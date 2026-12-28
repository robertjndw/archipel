import Foundation
import Synchronization

/// Holds large texts of a conversation on disk, so a chat that is open for days doesn't keep every
/// screenshot and every edited file in memory.
///
/// The file has no name any more once it is open, so nothing of it is left when the chat is closed or
/// the app dies. It only grows: what is in it goes with the chat.
public final class ContentStore: Sendable {
    private let file: Int32
    private let end = Mutex(0)

    /// Nil when no file can be made, and then things stay in memory.
    public init?() {
        var path = Array(FileManager.default.temporaryDirectory.appending(path: "ChatContents.XXXXXX").path(percentEncoded: false).utf8CString)
        // Agents and shells the app starts must not inherit it.
        file = mkostemp(&path, O_CLOEXEC)
        guard file >= 0 else { return nil }
        unlink(path)
    }

    deinit { if file >= 0 { close(file) } }

    /// Writes `text` to the disk, so call it off the main actor. Nil when it can't be written.
    func store(_ text: String) -> StoredText? {
        var text = text
        return text.withUTF8 { bytes in
            let start = end.withLock { end in
                defer { end += bytes.count }
                return end
            }
            var written = 0
            while written < bytes.count {
                let count = pwrite(file, bytes.baseAddress! + written, bytes.count - written, off_t(start + written))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return nil }
                written += count
            }
            return StoredText(store: self, offset: start, count: bytes.count)
        }
    }

    fileprivate func read(_ count: Int, at offset: Int) -> String? {
        var read = 0
        let text = String(unsafeUninitializedCapacity: count) { buffer in
            while read < count {
                let length = pread(file, buffer.baseAddress! + read, count - read, off_t(offset + read))
                if length < 0, errno == EINTR { continue }
                guard length > 0 else { break }
                read += length
            }
            return read
        }
        return read == count ? text : nil
    }
}

/// A text in a `ContentStore`.
public struct StoredText: Sendable, Hashable {
    let store: ContentStore
    let offset: Int
    let count: Int

    /// Reads it from the disk.
    public func load() -> String? { store.read(count, at: offset) }

    public static func == (lhs: StoredText, rhs: StoredText) -> Bool {
        lhs.store === rhs.store && lhs.offset == rhs.offset && lhs.count == rhs.count
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(store))
        hasher.combine(offset)
    }
}

/// A text that is in memory, or on disk since nobody needed it for a while.
public enum HeldText: Sendable, Hashable, ExpressibleByStringLiteral {
    case whole(String)
    case stored(StoredText)

    public init(stringLiteral text: String) { self = .whole(text) }

    /// Reads one on disk each time, which takes a moment for an image.
    public func load() -> String? {
        switch self {
        case let .whole(text): text
        case let .stored(text): text.load()
        }
    }
}

/// What a tool call produced, with its large part on disk.
public struct StoredContent: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        case text
        case image(mimeType: String, uri: String?)
        case diff(path: String, oldText: StoredText?)
    }

    public let kind: Kind
    /// The text, the image's base64 or the new text of the diff.
    public let text: StoredText

    /// The content as the agent sent it.
    public func load() -> ToolCallContent? {
        guard let text = text.load() else { return nil }
        switch kind {
        case .text: return .content(.text(text))
        case let .image(mimeType, uri): return .content(.image(data: text, mimeType: mimeType, uri: uri))
        case let .diff(path, old): return .diff(path: path, oldText: old?.load(), newText: text)
        }
    }
}

extension ToolCallContent {
    /// Smaller ones aren't worth a trip to the disk.
    private static let storedSize = 16 << 10

    var isWorthStoring: Bool {
        switch self {
        case .content(.text), .content(.image), .diff: weight >= Self.storedSize
        default: false
        }
    }

    func stored(in store: ContentStore) -> ToolCallContent? {
        switch self {
        case let .content(.text(text)):
            return store.store(text).map { .stored(StoredContent(kind: .text, text: $0)) }
        case let .content(.image(data, mimeType, uri)):
            return store.store(data).map { .stored(StoredContent(kind: .image(mimeType: mimeType, uri: uri), text: $0)) }
        case let .diff(path, old, new):
            guard let new = store.store(new) else { return nil }
            var oldText: StoredText?
            if let old {
                oldText = store.store(old)
                if oldText == nil { return nil }
            }
            return .stored(StoredContent(kind: .diff(path: path, oldText: oldText), text: new))
        default:
            return nil
        }
    }
}

/// A piece of a finished tool call that can go to disk.
public struct StorableContent: Sendable {
    var subagent: String?
    var callID: String
    var index: Int
    public var content: ToolCallContent

    /// Writes it to `store`, so call it off the main actor. Nil when it can't be written.
    public func stored(in store: ContentStore) -> ToolCallContent? { content.stored(in: store) }
}

extension SessionUpdate {
    /// About how many bytes of tool calls it brings.
    public var toolCallWeight: Int {
        switch self {
        case .toolCall, .toolCallUpdate: weight
        default: 0
        }
    }
}

extension ChatTranscript {
    /// Goes through the finished tool calls, the newest first, and leaves the first `budget` bytes alone.
    /// Of the ones before that it returns what is large, and drops what nothing shows. `kept` is what
    /// all calls weigh once that is on disk.
    public mutating func takeOldContents(beyond budget: Int) -> (contents: [StorableContent], kept: Int) {
        var contents: [StorableContent] = []
        var kept = 0
        takeOldContents(of: nil, beyond: budget, into: &contents, kept: &kept)
        for id in subagents.map(\.id) {
            modifySubagentTranscript(id) { $0.takeOldContents(of: id, beyond: budget, into: &contents, kept: &kept) }
        }
        return (contents, kept)
    }

    private mutating func takeOldContents(of subagent: String?, beyond budget: Int, into contents: inout [StorableContent], kept: inout Int) {
        for index in items.indices.reversed() {
            guard let call = items[index].toolCallValue else { continue }
            var weight = call.weight
            if kept + weight > budget, call.status.isFinished {
                items[index].modifyToolCall { $0.dropUnshownInput() }
                weight = items[index].toolCallValue?.weight ?? 0
                for (place, content) in call.content.enumerated() where content.isWorthStoring {
                    contents.append(StorableContent(subagent: subagent, callID: call.toolCallId, index: place, content: content))
                    weight -= content.weight
                }
            }
            kept += weight
        }
    }

    /// Puts `stored` in the place of contents that are still what they were.
    public mutating func replace(_ stored: [(old: StorableContent, new: ToolCallContent)]) {
        for (old, new) in stored {
            if let subagent = old.subagent {
                modifySubagentTranscript(subagent) { $0.replace(old, with: new) }
            } else {
                replace(old, with: new)
            }
        }
    }

    private mutating func replace(_ old: StorableContent, with new: ToolCallContent) {
        guard let index = toolCallIndices[old.callID] else { return }
        items[index].modifyToolCall { call in
            guard call.content.indices.contains(old.index), call.content[old.index] == old.content else { return }
            call.content[old.index] = new
        }
    }
}

private extension ToolCall {
    /// An edit has both texts in its raw input and output once more. Of those only the command is
    /// ever shown.
    mutating func dropUnshownInput() {
        let limit = 1 << 10
        if case let .object(fields)? = rawInput {
            rawInput = .object(fields.reduce(into: [:]) { $0[$1.key] = $1.key == "command" ? $1.value : $1.value.shortened(to: limit) })
        }
        rawOutput = rawOutput?.shortened(to: limit)
        meta = meta?.shortened(to: limit)
    }
}
