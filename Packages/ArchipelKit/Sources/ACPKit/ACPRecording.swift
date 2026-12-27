import Foundation

/// Something the owner of a connection keeps with a line it sends, for its own use after a restart.
/// The agent never sees it.
public struct ACPNote: Sendable, Hashable, Codable {
    public var data: Data?
    /// The key of a note this line settles, see `ACPJournal.setNote(_:for:)`. Both are recorded in
    /// one step, so no crash can leave a prompt both waiting and sent.
    public var clears: String?

    public init(data: Data? = nil, clears: String? = nil) {
        self.data = data
        self.clears = clears
    }
}

/// What went over the pipe of one agent process since it started, as `ACPJournal` kept it.
/// `ACPClient(continuing:)` goes on from its end.
public struct ACPRecording: Sendable, Equatable {
    enum Entry: Sendable, Equatable {
        case received(Data)
        /// A line with its newline.
        case sent(Data, ACPNote?)
        case note(key: String, Data?)
        /// A line from before the part that is complete, kept because the connection makes no sense
        /// without it. Its bytes don't count for the positions below.
        case earlierReceived(Data)
        case earlierSent(Data, ACPNote?)
    }

    var entries: [Entry] = []
    /// The numbers of the first byte that is still here, in each direction.
    var receivedStart: UInt64 = 0
    /// Input before this one is gone, so an agent that never got it cannot be given it any more.
    public internal(set) var sentStart: UInt64 = 0
    /// False once old messages were dropped to keep the journal small.
    public internal(set) var isComplete = true

    public init() {}

    /// Number of the next byte to get from the agent: everything before it is on disk.
    public var receivedEnd: UInt64 {
        entries.reduce(receivedStart) { end, entry in
            if case let .received(bytes) = entry { end + UInt64(bytes.count) } else { end }
        }
    }

    /// Everything sent from `sentStart` on. The agent may not have the end of it: a line is
    /// recorded before it is sent.
    public var sentBytes: Data {
        entries.reduce(into: Data()) { bytes, entry in
            if case let .sent(line, _) = entry { bytes.append(line) }
        }
    }

    /// The notes not settled at the end, oldest first.
    public var notes: [(key: String, data: Data)] {
        var notes = NoteBook()
        for entry in entries { notes.apply(entry) }
        return notes.items
    }
}

/// Notes in the order their keys first came.
struct NoteBook {
    private(set) var items: [(key: String, data: Data)] = []

    mutating func set(_ data: Data?, for key: String) {
        let index = items.firstIndex { $0.key == key }
        switch (index, data) {
        case let (index?, data?): items[index].data = data
        case let (nil, data?): items.append((key, data))
        case let (index?, nil): items.remove(at: index)
        case (nil, nil): break
        }
    }

    mutating func apply(_ entry: ACPRecording.Entry) {
        switch entry {
        case let .note(key, data): set(data, for: key)
        case let .sent(_, note), let .earlierSent(_, note): if let key = note?.clears { set(nil, for: key) }
        case .received, .earlierReceived: break
        }
    }
}

// MARK: - Dropping old messages

extension ACPRecording {
    private struct Line {
        var entry: Entry
        var size = 0
        /// Number of its first byte, for one that counts.
        var start: UInt64 = 0
    }

    /// The recording without its old messages: about the last `limit` bytes, and before them only
    /// what the connection cannot go on without. That is how it was set up, what is still
    /// unanswered on either side, and the last word on things like the title or the model.
    func trimmed(to limit: Int) -> ACPRecording {
        let (lines, partial) = lines()
        var cut = lines.count
        var size = partial.count
        while cut > 0, size + lines[cut - 1].size <= limit || cut == lines.count {
            cut -= 1
            size += lines[cut].size
        }

        var trimmed = ACPRecording()
        trimmed.isComplete = isComplete && cut == 0
        trimmed.receivedStart = receivedEnd - UInt64(partial.count)
        trimmed.sentStart = sentStart + UInt64(sentBytes.count)
        for line in lines[cut...].reversed() {
            switch line.entry {
            case .received: trimmed.receivedStart = line.start
            case .sent: trimmed.sentStart = line.start
            default: break
            }
        }
        let needed = Self.needed(in: lines)
        var notes = NoteBook()
        for (index, line) in lines[..<cut].enumerated() {
            notes.apply(line.entry)
            guard needed.contains(index) else { continue }
            switch line.entry {
            case let .received(bytes), let .earlierReceived(bytes): trimmed.entries.append(.earlierReceived(bytes))
            // What it settled is settled in the notes that follow.
            case let .sent(bytes, note), let .earlierSent(bytes, note): trimmed.entries.append(.earlierSent(bytes, note))
            case .note: break
            }
        }
        trimmed.entries += notes.items.map { .note(key: $0.key, $0.data) }
        trimmed.entries += lines[cut...].map(\.entry)
        if !partial.isEmpty { trimmed.entries.append(.received(partial)) }
        return trimmed
    }

    /// The entries cut at the ends of lines, and the start of a line whose end has not come yet. A
    /// line that came in pieces is put where it was complete, which is when it had its effect.
    private func lines() -> ([Line], partial: Data) {
        var lines: [Line] = []
        var partial = Data()
        var (received, sent) = (receivedStart, sentStart)
        for entry in entries {
            switch entry {
            case let .received(bytes):
                var rest = bytes[...]
                while let newline = rest.firstIndex(of: 0x0A) {
                    partial.append(rest[...newline])
                    lines.append(Line(entry: .received(partial), size: partial.count, start: received))
                    received += UInt64(partial.count)
                    partial = Data()
                    rest = rest[(newline + 1)...]
                }
                partial.append(rest)
            case let .sent(bytes, note):
                lines.append(Line(entry: entry, size: bytes.count + (note?.data?.count ?? 0), start: sent))
                sent += UInt64(bytes.count)
            case let .note(_, data):
                lines.append(Line(entry: entry, size: data?.count ?? 0))
            case let .earlierReceived(bytes), let .earlierSent(bytes, _):
                lines.append(Line(entry: entry, size: bytes.count))
            }
        }
        return (lines, partial)
    }

    private struct UpdateHead: Decodable {
        struct Params: Decodable {
            struct Update: Decodable {
                var sessionUpdate: String?
                var sessionId: String?
            }
            var sessionId: String?
            var update: Update?
            var configId: String?
        }
        var params: Params?
    }

    /// Updates that replace what an earlier one of their kind said.
    private static let replacingUpdates: Set<String> = [
        "available_commands_update", "current_mode_update", "config_option_update", "session_info_update", "usage_update", "plan",
        // Without it, everything else a subagent sends would count as someone else's.
        "subagent_update",
    ]

    private static func needed(in lines: [Line]) -> Set<Int> {
        var ours: [JSONRPCID: (index: Int, method: String, detail: String)] = [:]
        var theirs: [JSONRPCID: Int] = [:]
        var last: [String: [Int]] = [:]
        for (index, line) in lines.enumerated() {
            let bytes: Data, isReceived: Bool
            switch line.entry {
            case let .received(data), let .earlierReceived(data): (bytes, isReceived) = (data, true)
            case let .sent(data, _), let .earlierSent(data, _): (bytes, isReceived) = (data, false)
            case .note: continue
            }
            guard let header = try? ACPCoding.decode(JSONRPCHeader.self, from: bytes) else { continue }
            switch (header.kind, isReceived) {
            case let (.request(id, method), false):
                let head = method == ACPMethod.sessionSetConfigOption ? try? ACPCoding.decode(UpdateHead.self, from: bytes) : nil
                ours[id] = (index, method, head?.params?.configId ?? "")
            case let (.request(id, _), true):
                theirs[id] = index
            case let (.response(id?, _), false):
                theirs[id] = nil
            case let (.response(id?, error), true):
                guard let request = ours.removeValue(forKey: id), error == nil else { continue }
                switch request.method {
                case ACPMethod.initialize: last["initialize"] = [request.index, index]
                case ACPMethod.sessionNew, ACPMethod.sessionLoad, ACPMethod.sessionResume: last["session"] = [request.index, index]
                case ACPMethod.sessionSetMode, ACPMethod.sessionSetConfigOption: last["\(request.method) \(request.detail)"] = [request.index, index]
                default: break
                }
            case (.notification(ACPMethod.sessionUpdate), true):
                guard let params = (try? ACPCoding.decode(UpdateHead.self, from: bytes))?.params, let kind = params.update?.sessionUpdate,
                      replacingUpdates.contains(kind)
                else { continue }
                last["\(kind) \(params.sessionId ?? "") \(params.update?.sessionId ?? "")"] = [index]
            default:
                continue
            }
        }
        return Set(ours.values.map(\.index)).union(theirs.values).union(last.values.joined())
    }
}
