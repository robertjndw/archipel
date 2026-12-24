import Foundation

/// The sending side of a channel: how much the peer still allows.
struct Credit: Sendable {
    /// The same bound as in the helper. Above it a grant means nothing we could use.
    static let limit = 4 << 20

    private(set) var available = 0

    mutating func grant(_ n: UInt32) {
        available = min(available + Int(n), Self.limit)
    }

    mutating func spend(_ n: Int) {
        available -= n
    }
}

/// The receiving side: catches a peer that ignores its window, and decides when to open it again.
/// `open + owed` plus what is still in our hands is always `size`.
struct ReceiveWindow: Sendable {
    let size: Int
    private(set) var open: Int
    private var owed = 0

    /// `held` is what the consumer has not taken yet from an earlier connection. It counts against
    /// the new one, or every reconnect would let the peer fill another window.
    init(size: Int, held: Int = 0) {
        self.size = size
        open = max(size - held, 0)
    }

    mutating func receive(_ n: Int) throws(RemoteError) {
        guard n <= open else { throw .brokenProtocol("window exceeded") }
        open -= n
    }

    /// Records that the consumer is done with `n` bytes. Returns the grant to send, or nil while it
    /// is not yet worth a frame of its own.
    mutating func consume(_ n: Int) -> UInt32? {
        owed += n
        guard owed > 0, owed >= size / 2 else { return nil }
        defer { owed = 0 }
        open += owed
        return UInt32(clamping: owed)
    }
}

/// Input on its way to a session: kept until the session has it, and sent again after a reconnect.
/// Every byte has a number, which is how the session tells what it already got.
struct Outbox: Sendable {
    let limit: Int
    private var held = FIFO<UInt8>()
    /// Number of the oldest byte held. Nil until the first attach says where to count from.
    private var base: UInt64?
    /// How many of the held bytes went out on the current connection, and on any.
    private var sent = 0
    private var everSent = 0
    /// Counts all input, for whoever wants to know when it has arrived.
    private(set) var appended: UInt64 = 0

    /// `known` is input an earlier run of the app has for the session, which may have got any part
    /// of it, and its first number.
    init(limit: Int, known: (at: UInt64, bytes: Data)? = nil) {
        self.limit = limit
        guard let known else { return }
        base = known.at
        held.append(contentsOf: known.bytes)
        appended = UInt64(known.bytes.count)
        everSent = known.bytes.count
    }

    /// Whether a session that has everything below `next` can be given the rest without a gap.
    func reaches(_ next: UInt64) -> Bool {
        guard let base else { return true }
        return next >= base && next - base <= UInt64(held.count)
    }

    /// How much of it the session has.
    var confirmed: UInt64 { appended - UInt64(held.count) }

    var room: Int { limit - held.count }
    var isAllSent: Bool { base != nil && sent == held.count }

    mutating func append(_ bytes: Data) {
        held.append(contentsOf: bytes)
        appended += UInt64(bytes.count)
    }

    /// Starts over on a new connection, whose session has everything below `next`.
    mutating func resume(at next: UInt64) throws(RemoteError) {
        sent = 0
        guard let base else {
            self.base = next
            return
        }
        guard next >= base else { throw .brokenProtocol("session went back in its input") }
        if next - base <= UInt64(everSent) {
            drop(Int(next - base))
        } else {
            // Another window typed here in between. Whether what we sent last arrived before that is
            // unknowable, and typing it twice is worse than losing it. What never left is still good.
            drop(everSent)
            self.base = next
        }
    }

    mutating func acknowledge(_ next: UInt64) throws(RemoteError) {
        guard let base, next > base else { return }
        guard next - base <= UInt64(sent) else { throw .brokenProtocol("input confirmed that was never sent") }
        drop(Int(next - base))
    }

    /// The next piece to send, with its number.
    mutating func next(atMost limit: Int) -> (at: UInt64, bytes: Data)? {
        guard let base, limit > 0, sent < held.count else { return nil }
        let bytes = Data(held.slice(from: sent, count: limit))
        defer {
            sent += bytes.count
            everSent = max(everSent, sent)
        }
        return (base &+ UInt64(sent), bytes)
    }

    private mutating func drop(_ n: Int) {
        held.dropFirst(n)
        base = base.map { $0 &+ UInt64(n) }
        sent = max(sent - n, 0)
        everSent = max(everSent - n, 0)
    }
}
