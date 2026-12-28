import ACPKit
import Foundation
import Synchronization

/// The input and output of a program on another machine that keeps running without us, such as an
/// agent. Across reconnects no byte is lost and none comes twice, in either direction.
///
/// Attached until `detach()`, the end of the session, or another window attaching to it.
public final class RemoteStdio: Sendable, Identifiable {
    /// A prompt can carry images, and has to fit as a whole.
    static let inputLimit = 32 << 20

    public var id: String { channel.id }
    let channel: SessionChannel

    init(id: String, from start: UInt64, window: Int, knownInput: (at: UInt64, bytes: Data)? = nil) {
        channel = SessionChannel(id: id, kind: .stdio, window: window, inputLimit: Self.inputLimit, from: start, knownInput: knownInput)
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

    /// Waits until the session has all that was sent so far. False when it ends before that.
    public func delivered() async -> Bool { await channel.delivered() }

    /// Ends the program's standard input after what is queued.
    public func closeInput() { channel.closeInput() }

    /// To the program and everything it started.
    public func signal(_ number: UInt8) throws(RemoteError) { try channel.signal(number) }

    /// The last 32 KB of the program's standard error, for telling the user why it failed. Also
    /// after its exit, until the session is ended or the connection is gone.
    public func stderrTail() async throws -> String {
        String(decoding: try await channel.stderrTail(), as: UTF8.self)
    }

    /// Lets go of the session, which keeps running.
    public func detach() { channel.detach() }
}

/// Lets a chat talk to an agent on another machine the way it talks to a local one.
public final class RemoteStdioTransport: ACPTransport {
    private struct State {
        var stderr = ""
        var closing: Task<Void, Never>?
    }

    public let stdio: RemoteStdio
    public let incoming: AsyncStream<Data>
    /// How much the agent had said when this attached that comes through `incoming` first.
    public let backlog: Int
    private let journal: ACPJournal?
    private let endSession: @Sendable (_ now: Bool) async -> Void
    private let state = Mutex(State())
    private let closed = Promise<Void>()

    init(_ stdio: RemoteStdio, journal: ACPJournal? = nil, backlog: Int = 0, endSession: @escaping @Sendable (_ now: Bool) async -> Void) {
        self.stdio = stdio
        self.journal = journal
        self.backlog = backlog
        self.endSession = endSession
        // Pulls, so the agent is slowed down by a chat that cannot keep up, as with a local pipe.
        // Asking for the next piece confirms the last one, which therefore has to be in the
        // journal by then. Once the journal is closed the last one is left unconfirmed.
        incoming = AsyncStream {
            guard let piece = await stdio.next(), journal?.received(piece) != false else { return nil }
            return piece
        }
    }

    public func send(_ line: Data) async throws { try await send(line, note: nil) }

    /// In the journal first. The other way round, a crash in between would leave an agent working on
    /// something the next run knows nothing of. A line that is only in the journal is sent then.
    public func send(_ line: Data, note: ACPNote?) async throws {
        let framed = line + Data("\n".utf8)
        guard journal?.sent(framed, note: note) != false else { throw ACPTransportClosed() }
        try await stdio.send(framed)
    }

    public func delivered() async -> Bool { await stdio.delivered() }

    public func closeReason() async -> ACPCloseReason {
        switch stdio.end {
        case let .exited(exit):
            // Now or never: closing ends the session, and its error output goes with it.
            await readStderr()
            return switch exit {
            case let .exited(code): .exited(code: code)
            case let .signaled(signal): .signaled(signal)
            }
        case .takenOver, .none: return .endOfStream
        case .detached: return .closedByClient
        case let .lost(error): return .transportError(error.localizedDescription)
        }
    }

    /// Ends the agent, unless this has let go of it or another window took it over.
    public func close() async { await close(now: false) }

    /// The same without the time an agent gets to end by itself, also when `close()` is already
    /// waiting for that.
    public func terminate() async { await close(now: true) }

    private func close(now: Bool) async {
        switch stdio.end {
        case .detached, .takenOver:
            journal?.close()
            closed.settle()
        case .exited, .lost, .none:
            await end(now: now)
        }
    }

    /// Lets go of the agent, which keeps running, and leaves the journal for whoever goes on with it.
    /// Does not wait, for when the app quits. Nothing that comes in after this counts as received.
    public func detach() {
        journal?.close()
        stdio.detach()
    }

    /// Returns when that is done, or right away without a
    /// connection; it then happens on the next one.
    private func end(now: Bool) async {
        let (task, isFirst) = state.withLock { state in
            if let closing = state.closing { return (closing, false) }
            let task = Task { [journal, endSession, closed] in
                journal?.remove()
                await endSession(now)
                closed.settle()
            }
            state.closing = task
            return (task, true)
        }
        if now, !isFirst, !isOver { await endSession(true) }
        await task.value
    }

    /// Whether there is nothing left to end: the agent is gone, or not this Mac's to end any more.
    public var isOver: Bool { stdio.end != nil }

    /// Waits until the agent was ended, for up to `limit`. False when it wasn't by then.
    public func waitUntilClosed(for limit: Duration) async -> Bool {
        (try? await within(limit) { [closed] in try await closed.value() }) != nil
    }

    // MARK: Error output

    /// What the agent's standard error said when `readStderr()` last asked, or when it exited.
    public var stderrText: String { state.withLock { $0.stderr } }

    /// Asks for the error output, for a moment. What was known stays when there is no answer.
    public func readStderr() async {
        guard let text = try? await within(.seconds(2), { [stdio] in try await stdio.stderrTail() }) else { return }
        state.withLock { $0.stderr = text }
    }
}
