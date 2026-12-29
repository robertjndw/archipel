import Foundation
import Synchronization
import zlib

/// Everything said between a chat and one agent process, on disk, so that the chat can go on with the
/// same process after the app was closed.
///
/// Nothing is asked of the disk beyond taking the bytes. A line is recorded before it is sent and
/// output before it is confirmed, so after a crash the journal has all that this side ever gave
/// away. After a power cut its end can be missing. The positions then don't fit the agent's any more,
/// which attaching notices.
///
/// Thread safe. The file is only this account's to read: it holds the whole conversation.
public final class ACPJournal: Sendable {
    /// When the file grows past `size`, old messages are dropped until about `kept` is left.
    public struct Limits: Sendable {
        public var size: Int
        public var kept: Int

        public init(size: Int = 64 << 20, kept: Int = 32 << 20) {
            self.size = size
            self.kept = kept
        }
    }

    /// The first record. A file whose first record doesn't say how to read the others is no use.
    private struct Head: Codable {
        var agent: String
        var receivedStart: UInt64 = 0
        var sentStart: UInt64 = 0
        var isComplete = true
        var isUsable = true
    }

    private enum Kind: UInt8 {
        case head = 1, received, sent, sentWithNote, note, earlierReceived, earlierSent, earlierSentWithNote
    }

    private struct NoteRecord: Codable {
        var key: String
        var data: Data?
    }

    private struct State {
        /// -1 once nothing more is recorded.
        var file: Int32
        var size: Int
        var isClosed = false
        var isTrimming = false
    }

    /// The agent this is about, as its owner named it.
    public let agent: String
    private let url: URL
    private let limits: Limits
    private let state: Mutex<State>

    private init(agent: String, url: URL, limits: Limits, file: Int32, size: Int) {
        self.agent = agent
        self.url = url
        self.limits = limits
        state = Mutex(State(file: file, size: size))
    }

    deinit { state.withLock { Self.close(&$0) } }

    // MARK: Opening

    /// Starts a journal for an agent that has not said or heard anything yet, in place of any other
    /// at `url`.
    public static func create(at url: URL, agent: String, limits: Limits = Limits()) throws -> ACPJournal {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let content = record(.head, try JSONEncoder().encode(Head(agent: agent)))
        let file = try replace(url, with: content)
        return ACPJournal(agent: agent, url: url, limits: limits, file: file, size: content.count)
    }

    /// Opens a journal from an earlier run and reads it. Nil when there is none to go on from.
    public static func open(at url: URL, limits: Limits = Limits()) -> (journal: ACPJournal, recording: ACPRecording)? {
        let file = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard file >= 0 else { return nil }
        guard let content = try? Data(contentsOf: url, options: .mappedIfSafe), let (head, recording, length) = read(content), head.isUsable,
              // The rest is a record that was being written when the app died. What it says never
              // happened: it was neither sent nor confirmed.
              length == content.count || ftruncate(file, off_t(length)) == 0
        else {
            Darwin.close(file)
            return nil
        }
        return (ACPJournal(agent: head.agent, url: url, limits: limits, file: file, size: length), recording)
    }

    // MARK: Recording

    /// Call before saying that `bytes` are dealt with. False when the journal was closed: they were
    /// not recorded then, and nothing may confirm them.
    public func received(_ bytes: Data) -> Bool {
        append { Self.record(.received, bytes) }
    }

    /// Call before sending `bytes`, one line with its newline. False when the journal was closed, and
    /// the line may not be sent then.
    public func sent(_ bytes: Data, note: ACPNote? = nil) -> Bool {
        let line = Self.withoutServers(bytes)
        return append { Self.record(sent: line, note, .sent, .sentWithNote) }
    }

    /// The requests that open a session carry the user's MCP servers, and with them tokens that are
    /// kept in the keychain otherwise. They are left out here, with spaces in their place so that the
    /// bytes still count right. The line is never sent from here: a chat whose session was not open
    /// yet is started again.
    private static func withoutServers(_ line: Data) -> Data {
        guard line.range(of: Data("mcpServers".utf8)) != nil, case let .request(id, method, .object(params)?)? = try? JSONRPCMessage.decode(line),
              [ACPMethod.sessionNew, ACPMethod.sessionLoad, ACPMethod.sessionResume].contains(method),
              params["mcpServers"] != .array([])
        else { return line }
        var kept = params
        kept["mcpServers"] = .array([])
        guard let short = try? JSONRPCMessage.request(id: id, method: method, params: .object(kept)).encoded(), short.count < line.count else {
            return Data(repeating: UInt8(ascii: " "), count: line.count - 1) + Data([0x0A])
        }
        return short + Data(repeating: UInt8(ascii: " "), count: line.count - 1 - short.count) + Data([0x0A])
    }

    /// Keeps `data` under `key` until it is set to nil or a line that is sent settles it.
    public func setNote(_ data: Data?, for key: String) {
        _ = append { (try? JSONEncoder().encode(NoteRecord(key: key, data: data))).map { Self.record(.note, $0) } ?? Data() }
    }

    /// Nothing is recorded from here on. The file stays for the next run.
    public func close() {
        state.withLock { Self.close(&$0) }
    }

    /// For when the agent is ended: there is nothing to go on with.
    public func remove() {
        state.withLock { state in
            if isInPlace(state) { unlink(url.path(percentEncoded: false)) }
            Self.close(&state)
        }
    }

    /// Whether the next run would find this one.
    public var isInPlace: Bool { state.withLock { isInPlace($0) } }

    /// Whether the file at `url` is still ours. The next agent of the same chat may have started its
    /// journal there while this one was being ended.
    private func isInPlace(_ state: State) -> Bool {
        var (ours, there) = (stat(), stat())
        guard state.file >= 0, fstat(state.file, &ours) == 0, lstat(url.path(percentEncoded: false), &there) == 0 else { return false }
        return ours.st_ino == there.st_ino && ours.st_dev == there.st_dev
    }

    private static func close(_ state: inout State) {
        if state.file >= 0 { Darwin.close(state.file) }
        state.file = -1
        state.isClosed = true
    }

    /// Trimming reads and checks the whole file, which can take seconds.
    static let trimming = DispatchQueue(label: "ACPJournal.trimming", qos: .utility, attributes: .concurrent)

    private func append(_ make: () -> Data) -> Bool {
        let result: (isOpen: Bool, trimmedSize: Int?) = state.withLock { state in
            guard !state.isClosed else { return (false, nil) }
            guard state.file >= 0 else { return (true, nil) }
            let record = make()
            guard Self.write(record, to: state.file) else {
                spoil(&state)
                return (true, nil)
            }
            state.size += record.count
            guard state.size > limits.size, !state.isTrimming else { return (true, nil) }
            state.isTrimming = true
            return (true, state.size)
        }
        // Never by the caller, which is the main thread or what the agent's output comes through.
        if let size = result.trimmedSize { Self.trimming.async { [self] in
            var next: Int? = size
            while let size = next { next = trim(upTo: size) }
        } }
        return result.isOpen
    }

    /// The chat goes on without a journal. A file with a hole in it must never be taken for a whole
    /// one, and the disk is most likely full, so its space is given back first.
    private func spoil(_ state: inout State) {
        let mark = (try? JSONEncoder().encode(Head(agent: agent, isUsable: false))).map { Self.record(.head, $0) }
        if ftruncate(state.file, 0) != 0 || mark.map({ Self.write($0, to: state.file) }) != true, isInPlace(state) {
            unlink(url.path(percentEncoded: false))
        }
        Darwin.close(state.file)
        state.file = -1
    }

    /// Reads and writes without the lock, as this takes a moment for a big file and the main thread
    /// records notes. What is recorded meanwhile is moved over as it is. A journal that is closed or
    /// removed before this is done stays as it is, and the next run trims it.
    ///
    /// Returns the size to go on with when so much came in the meantime that it is too large again.
    private func trim(upTo size: Int) -> Int? {
        let path = url.path(percentEncoded: false)
        var content: Data?
        if let whole = try? Data(contentsOf: url), whole.count >= size, let (_, recording, length) = Self.read(whole.prefix(size)), length == size {
            let trimmed = recording.trimmed(to: limits.kept)
            let head = Head(agent: agent, receivedStart: trimmed.receivedStart, sentStart: trimmed.sentStart, isComplete: trimmed.isComplete)
            content = (try? JSONEncoder().encode(head)).map { Self.record(.head, $0) }
            for entry in trimmed.entries { content?.append(Self.record(entry)) }
        }
        // One endless line, or thousands of open requests, don't get smaller. Trying again with every
        // record would take all the time there is.
        if let size = content?.count, size > limits.size / 4 * 3 { content = nil }
        // Not for one that was closed or replaced: its successor may be writing a file of that name.
        let isWanted = state.withLock { isInPlace($0) }
        let new = isWanted ? content.flatMap { try? Self.write($0, toNewFileAt: path + Self.trimmedSuffix) } : nil
        return state.withLock { state -> Int? in
            state.isTrimming = false
            var isMoved = false
            defer {
                if !isMoved, let new {
                    Darwin.close(new)
                    unlink(path + Self.trimmedSuffix)
                }
            }
            guard state.file >= 0 else { return nil }
            guard isInPlace(state) else {
                Self.close(&state)
                return nil
            }
            func giveUp() -> Int? {
                spoil(&state)
                return nil
            }
            guard let new, let content else { return giveUp() }
            let reader = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard reader >= 0 else { return giveUp() }
            let handle = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
            guard (try? handle.seek(toOffset: UInt64(size))) != nil, let tail = try? handle.readToEnd() ?? Data(), tail.count == state.size - size else {
                return giveUp()
            }
            guard Self.write(tail, to: new), rename(path + Self.trimmedSuffix, path) == 0 else { return giveUp() }
            isMoved = true
            Darwin.close(state.file)
            state.file = new
            state.size = content.count + tail.count
            state.isTrimming = state.size > limits.size
            return state.isTrimming ? state.size : nil
        }
    }

    // MARK: The file

    // A record is its kind, the length and checksum of its content, and the content. The checksum is
    // for a power cut, after which a file can have its length and not yet its bytes.
    private static let headerSize = 9

    private static func record(_ kind: Kind, _ content: Data) -> Data {
        var record = Data(capacity: headerSize + content.count)
        record.append(kind.rawValue)
        for number in [UInt32(content.count), checksum(content)] {
            withUnsafeBytes(of: number.littleEndian) { record.append(contentsOf: $0) }
        }
        record.append(content)
        return record
    }

    private static func record(sent line: Data, _ note: ACPNote?, _ plain: Kind, _ noted: Kind) -> Data {
        guard let note, let data = try? JSONEncoder().encode(note) else { return record(plain, line) }
        var content = Data()
        withUnsafeBytes(of: UInt32(data.count).littleEndian) { content.append(contentsOf: $0) }
        content.append(data)
        content.append(line)
        return record(noted, content)
    }

    private static func record(_ entry: ACPRecording.Entry) -> Data {
        switch entry {
        case let .received(bytes): record(.received, bytes)
        case let .earlierReceived(bytes): record(.earlierReceived, bytes)
        case let .sent(line, note): record(sent: line, note, .sent, .sentWithNote)
        case let .earlierSent(line, note): record(sent: line, note, .earlierSent, .earlierSentWithNote)
        case let .note(key, data): (try? JSONEncoder().encode(NoteRecord(key: key, data: data))).map { record(.note, $0) } ?? Data()
        }
    }

    private static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { UInt32(truncatingIfNeeded: crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count))) }
    }

    private static func number(_ data: Data, at index: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(data[index + $1]) << (8 * $1) }
    }

    /// The name of a trimmed file until it takes the journal's place. Not the one `create` uses, as the
    /// next agent's journal may be started in the meantime.
    private static let trimmedSuffix = ".trimmed"
    /// What files next to a journal can be called when the app died while it wrote one.
    public static let leftoverSuffixes = [".new", trimmedSuffix]

    /// For tests that look at the file.
    var isTrimming: Bool { state.withLock { $0.isTrimming } }

    /// What a file holds right now, for tests that look at one that is in use.
    static func peek(at url: URL) -> ACPRecording? {
        (try? Data(contentsOf: url)).flatMap { read($0)?.1 }
    }

    /// Everything up to the first record that isn't whole, and how long that is.
    private static func read(_ content: Data) -> (Head, ACPRecording, length: Int)? {
        var head: Head?
        var recording = ACPRecording()
        var index = content.startIndex
        while content.endIndex - index >= headerSize, let kind = Kind(rawValue: content[index]) {
            let start = index + headerSize
            let length = Int(number(content, at: index + 1))
            guard content.endIndex - start >= length else { break }
            let body = content[start..<start + length]
            guard checksum(body) == number(content, at: index + 5) else { break }
            if kind == .head {
                guard head == nil, let first = try? JSONDecoder().decode(Head.self, from: body) else { break }
                head = first
                (recording.receivedStart, recording.sentStart, recording.isComplete) = (first.receivedStart, first.sentStart, first.isComplete)
            } else {
                guard head != nil, let entry = entry(kind, body) else { break }
                recording.entries.append(entry)
            }
            index = start + length
        }
        return head.map { ($0, recording, index - content.startIndex) }
    }

    private static func entry(_ kind: Kind, _ body: Data) -> ACPRecording.Entry? {
        switch kind {
        case .head: return nil
        case .received: return .received(Data(body))
        case .earlierReceived: return .earlierReceived(Data(body))
        case .sent: return .sent(Data(body), nil)
        case .earlierSent: return .earlierSent(Data(body), nil)
        case .note:
            return (try? JSONDecoder().decode(NoteRecord.self, from: body)).map { .note(key: $0.key, $0.data) }
        case .sentWithNote, .earlierSentWithNote:
            guard body.count >= 4 else { return nil }
            let line = body.startIndex + 4 + Int(number(body, at: body.startIndex))
            guard line <= body.endIndex, let note = try? JSONDecoder().decode(ACPNote.self, from: body[(body.startIndex + 4)..<line]) else { return nil }
            return kind == .sentWithNote ? .sent(Data(body[line...]), note) : .earlierSent(Data(body[line...]), note)
        }
    }

    private static func write(_ data: Data, to file: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let count = Darwin.write(file, bytes.baseAddress! + done, bytes.count - done)
                if count > 0 { done += count } else if count == 0 || errno != EINTR { return false }
            }
            return true
        }
    }

    /// The old file stays whole until the new one is.
    private static func replace(_ url: URL, with content: Data) throws -> Int32 {
        let path = url.path(percentEncoded: false)
        let new = path + ".new"
        let file = try write(content, toNewFileAt: new)
        guard rename(new, path) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(file)
            unlink(new)
            throw error
        }
        return file
    }

    /// In place of whatever is there.
    private static func write(_ content: Data, toNewFileAt path: String) throws -> Int32 {
        unlink(path)
        let file = Darwin.open(path, O_RDWR | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard write(content, to: file) else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(file)
            unlink(path)
            throw error
        }
        return file
    }
}
