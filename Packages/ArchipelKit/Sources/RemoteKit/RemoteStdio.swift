import ACPKit
import Foundation

/// The input and output of a program on another machine that keeps running without us, such as an
/// agent. Across reconnects no byte is lost and none comes twice, in either direction.
///
/// Attached until `detach()`, the end of the session, or another window attaching to it.
public final class RemoteStdio: Sendable, Identifiable {
    /// A prompt can carry images, and has to fit as a whole.
    static let inputLimit = 32 << 20

    public var id: String { channel.id }
    let channel: SessionChannel

    init(id: String, from start: UInt64, window: Int) {
        channel = SessionChannel(id: id, kind: .stdio, window: window, inputLimit: Self.inputLimit, from: start)
    }

    /// The next piece of the program's standard output, or nil when nothing more will come (see
    /// `end`) or the task is cancelled. Asking for it says that the previous one is processed:
    /// the session forgets that one and lets the program write more. For one reader at a time.
    public func next() async -> Data? {
        await channel.next()?.bytes
    }

    /// The next thing an agent's hook reported, or nil when nothing more will come or the task is
    /// cancelled. Reports from while there was no connection come after it is back, each once and in
    /// order, and the ones from before the end are still handed out after it. Only the newest 1000
    /// or 4 MB are kept. For one reader at a time, independent of `next()`.
    public func nextReport() async -> RemoteReport? { await channel.nextReport() }

    /// Set once nothing more will come.
    public var end: RemoteSessionEnd? { channel.end }

    /// Queues input and returns, connected or not. Waits only while too much is queued already.
    public func send(_ bytes: Data) async throws { try await channel.sendWhenPossible(bytes) }

    /// Ends the program's standard input after what is queued.
    public func closeInput() { channel.closeInput() }

    /// To the program and everything it started.
    public func signal(_ number: UInt8) throws(RemoteError) { try channel.signal(number) }

    /// The last 32 KB of the program's standard error, for telling the user why it failed.
    public func stderrTail() async throws -> String {
        String(decoding: try await channel.stderrTail(), as: UTF8.self)
    }

    /// Lets go of the session, which keeps running.
    public func detach() { channel.detach() }
}

/// Lets a chat talk to an agent on another machine the way it talks to a local one.
public final class RemoteStdioTransport: ACPTransport {
    public let stdio: RemoteStdio
    public let incoming: AsyncStream<Data>
    private let endSession: @Sendable () async -> Void

    init(_ stdio: RemoteStdio, endSession: @escaping @Sendable () async -> Void) {
        self.stdio = stdio
        self.endSession = endSession
        // Pulls, so the agent is slowed down by a chat that cannot keep up, as with a local pipe.
        incoming = AsyncStream { await stdio.next() }
    }

    public func send(_ line: Data) async throws {
        try await stdio.send(line + Data("\n".utf8))
    }

    public func closeReason() async -> ACPCloseReason {
        switch stdio.end {
        case let .exited(.exited(code)): .exited(code: code)
        case let .exited(.signaled(signal)): .signaled(signal)
        case .takenOver, .none: .endOfStream
        case .detached: .closedByClient
        case let .lost(error): .transportError(error.localizedDescription)
        }
    }

    /// Ends the agent. To leave it running, for when the app quits, use `stdio.detach()`.
    public func close() async {
        await endSession()
    }
}
