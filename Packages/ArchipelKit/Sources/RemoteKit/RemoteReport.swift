import Foundation

/// What a hook of an agent in the session said, as `archipel-hook` sends it on this Mac.
public struct RemoteReport: Sendable, Equatable {
    /// Which agent, and in which form, such as `claude` or `codex`.
    public let source: String
    /// A JSON object. Anyone with access to the session can write one, so it is only good for
    /// saying something about this session.
    public let payload: Data

    /// Nil for anything but a source and exactly one JSON object. The app may put the payload into
    /// a larger message, which text that only looks like an object could break out of.
    init?(_ blob: Data) {
        guard let length = blob.first.map(Int.init), (1...64).contains(length), blob.count > 1 + length,
              let source = String(data: blob.dropFirst().prefix(length), encoding: .utf8)
        else { return nil }
        let payload = Data(blob.dropFirst(1 + length))
        // Foundation also reads UTF-16 and UTF-32, which nobody after us expects.
        guard String(data: payload, encoding: .utf8) != nil, (try? JSONSerialization.jsonObject(with: payload)) is [String: Any] else { return nil }
        self.source = source
        self.payload = payload
    }
}

/// Reports from the session, in the form they arrive: numbered, in pieces, and again after a
/// reconnect until the session knows that we have them.
struct ReportInbox: Sendable {
    /// The helper refuses larger ones, and keeps no more than this many and this much. It sends each
    /// once per connection, so only a consumer that has stopped reading, or a hostile machine, gets
    /// this full. Then the oldest go, as they do over there.
    static let reportLimit = 1 << 20
    static let countLimit = 1000
    static let byteLimit = 4 << 20

    private var waiting = FIFO<(number: UInt64, blob: Data)>()
    private var bytes = 0
    /// Number of the last one that arrived whole.
    private var seen: UInt64 = 0
    private var piece = Data()
    private var pieceNumber: UInt64?
    /// Everything up to this was handed to the consumer.
    private(set) var taken: UInt64 = 0

    var isEmpty: Bool { waiting.isEmpty }
    var count: Int { waiting.count }

    /// On a new connection a report starts from its beginning again.
    mutating func restart() {
        piece = Data()
        pieceNumber = nil
    }

    mutating func receive(_ payload: Data, hasMore: Bool) throws(RemoteError) {
        guard let number = payload.littleEndian(UInt64.self) else { throw .brokenProtocol("report") }
        guard number > seen else { return }
        if number != pieceNumber { piece = Data() }
        pieceNumber = number
        piece.append(payload.dropFirst(8))
        guard piece.count <= Self.reportLimit else { throw .brokenProtocol("report too large") }
        guard !hasMore else { return }
        seen = number
        waiting.append((number, piece))
        bytes += piece.count
        restart()
        while waiting.count > Self.countLimit || bytes > Self.byteLimit { _ = pop() }
    }

    mutating func next() -> Data? {
        guard let next = pop() else { return nil }
        taken = next.number
        return next.blob
    }

    /// For when the session goes on without us: what was not taken goes to whoever attaches next.
    mutating func drop() {
        waiting.removeAll()
        bytes = 0
        restart()
    }

    private mutating func pop() -> (number: UInt64, blob: Data)? {
        guard let first = waiting.popFirst() else { return nil }
        bytes -= first.blob.count
        return first
    }
}
