import ACPKit
import Foundation
import RemoteFolderKit

/// Starts an agent. Runs on the caller's actor, so starting one on this Mac happens in a single step
/// that quitting can't get in the middle of. Has to notice cancellation: it can wait for a machine for
/// as long as that is offline. Ends any other agent this chat still has before it starts one.
public typealias ChatAgentConnector = nonisolated(nonsending) @Sendable (ChatLaunch, _ workingDirectory: String) async throws -> ChatAgentConnection

/// A started agent: the pipe to it, plus what a chat needs from the process behind it.
public struct ChatAgentConnection: Sendable {
    let id = UUID()
    public var transport: any ACPTransport
    /// The end of the agent's stderr, for failure messages, as far as it is known here.
    public var stderrText: @Sendable () -> String
    /// Brings `stderrText` up to date, within a moment. Nil for an agent on this Mac, whose stderr is
    /// always known.
    public var readStderr: (@Sendable () async -> Void)?
    /// Ends the agent without waiting.
    public var terminateNow: @Sendable () -> Void
    /// Lets go of an agent that goes on without the app, without waiting. Nil for one that has to
    /// end with it.
    public var letGo: (@Sendable () -> Void)?
    /// Where the chat keeps what the next run needs to go on with this agent.
    public var journal: ACPJournal?
    /// Waits up to the given time for the process to exit; false when it is still running then.
    public var waitForExit: @Sendable (Duration) async -> Bool
    /// Whether the process is known to have exited, after which `terminateNow` has nothing left
    /// to stop.
    public var hasExited: @Sendable () -> Bool
    /// Used to find the commands the agent has running.
    public var processID: Int32?

    public init(
        transport: any ACPTransport,
        stderrText: @escaping @Sendable () -> String = { "" },
        readStderr: (@Sendable () async -> Void)? = nil,
        terminateNow: @escaping @Sendable () -> Void = {},
        letGo: (@Sendable () -> Void)? = nil,
        journal: ACPJournal? = nil,
        waitForExit: @escaping @Sendable (Duration) async -> Bool = { _ in true },
        hasExited: @escaping @Sendable () -> Bool = { false },
        processID: Int32? = nil
    ) {
        self.transport = transport
        self.stderrText = stderrText
        self.readStderr = readStderr
        self.terminateNow = terminateNow
        self.letGo = letGo
        self.journal = journal
        self.waitForExit = waitForExit
        self.hasExited = hasExited
        self.processID = processID
    }

    /// Starts `launch` as a child process in `workingDirectory`, with the app's environment plus
    /// the launch's variables.
    public static func spawn(_ launch: ChatLaunch, workingDirectory: String) throws -> ChatAgentConnection {
        try RemotePath.requireLocal(path: workingDirectory)
        var environment = inheritedEnvironment(ProcessInfo.processInfo.environment)
        environment.merge(launch.environment) { _, launch in launch }
        let transport = try StdioTransport(
            executable: launch.executable.path,
            arguments: launch.arguments,
            environment: environment,
            currentDirectory: workingDirectory
        )
        let process = transport.process
        return ChatAgentConnection(
            transport: transport,
            stderrText: { process.stderrText },
            terminateNow: { process.terminateNow() },
            waitForExit: { await process.waitForExit(timeout: $0) != nil },
            hasExited: { process.termination != nil },
            processID: process.pid
        )
    }

    /// The app's environment without `ARCHIPEL_` variables. An Archipel started from one of its own
    /// tabs has that tab's session id and socket, and the Claude hooks in the user's settings would
    /// then report the chat's every step to that other tab. A chat reports through the protocol.
    static func inheritedEnvironment(_ environment: [String: String]) -> [String: String] {
        environment.filter { name, _ in !name.hasPrefix("ARCHIPEL_") }
    }
}

/// An agent from an earlier run of the app that may still be at work.
public struct ChatContinuation: Sendable {
    /// Everything said with it so far.
    public var recording: ACPRecording
    /// Where `recording` came from and goes on.
    public var journal: ACPJournal
    /// Takes the agent up again where the recording ends. `backlog` is how much it has said since.
    /// Waits while its machine is offline, and while the agent is there and doesn't answer, which it
    /// tells `onSilence` each time. Throws when it is gone or can't be gone on with.
    public var attach: @Sendable (_ onSilence: @escaping @MainActor @Sendable (any Error) -> Void) async throws -> (connection: ChatAgentConnection, backlog: Int)
    /// Ends the agent instead, without waiting.
    public var end: @Sendable () -> Void

    public init(
        recording: ACPRecording,
        journal: ACPJournal,
        attach: @escaping @Sendable (_ onSilence: @escaping @MainActor @Sendable (any Error) -> Void) async throws -> (connection: ChatAgentConnection, backlog: Int),
        end: @escaping @Sendable () -> Void
    ) {
        self.recording = recording
        self.journal = journal
        self.attach = attach
        self.end = end
    }
}

extension ChatAgentConnection {
    /// The last lines of the agent's stderr, or nil when it printed nothing.
    func stderrTail(maxLines: Int = 12, maxCharacters: Int = 2000) -> String? {
        let lines = stderrText().split(whereSeparator: \.isNewline).suffix(maxLines)
        let tail = String(lines.joined(separator: "\n").suffix(maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.isEmpty ? nil : tail
    }

    /// Ends the connection through `client`, which closes the agent's input, and gives the agent
    /// `limit` to exit before stopping it. Returns once it is gone or was told to go.
    func stop(_ client: ACPClient, exitWithin limit: Duration) async {
        // Goes on after this returns, escalating to SIGKILL if it has to.
        Task { await client.shutdown() }
        if await waitForExit(limit) { return }
        terminateNow()
        _ = await waitForExit(.seconds(1))
    }
}

/// The agent processes chats started that have not exited yet, by the chat that started them.
///
/// A chat lets go of its agent before the agent is gone: a stop gives it seconds to exit, a retry
/// or an abandoned start stops the old one in the background, and the chat itself may be released
/// by then. The agent leads a session of its own, so nothing ends it when the app quits unless it
/// is signalled; this is what still reaches it.
@MainActor
final class AgentProcessRegistry {
    static let shared = AgentProcessRegistry()

    /// `isEnding` once the chat decided that the agent goes, so that quitting in the middle of it
    /// doesn't leave one running.
    private var entries: [(owner: UUID, connection: ChatAgentConnection, isEnding: Bool)] = []

    func register(_ connection: ChatAgentConnection, owner: UUID) {
        pruneExited()
        entries.append((owner, connection, false))
    }

    func markEnding(_ connection: ChatAgentConnection?) {
        guard let index = entries.firstIndex(where: { $0.connection.id == connection?.id }) else { return }
        entries[index].isEnding = true
    }

    /// For app quit: signals every process `owner` started that may still be running, and lets go
    /// of those that go on without the app.
    func terminate(owner: UUID) {
        leave { $0 == owner }
    }

    func terminateAll() {
        leave { _ in true }
    }

    private func leave(_ isMeant: (UUID) -> Bool) {
        pruneExited()
        for entry in entries where isMeant(entry.owner) {
            if let letGo = entry.connection.letGo, !entry.isEnding { letGo() } else { entry.connection.terminateNow() }
        }
    }

    /// How many processes are held, for tests.
    var count: Int {
        pruneExited()
        return entries.count
    }

    private func pruneExited() {
        entries.removeAll { $0.connection.hasExited() }
    }
}

/// How `runBounded` ended.
enum BoundedOutcome<Value: Sendable>: Sendable {
    case finished(Result<Value, any Error>)
    case timedOut
    /// The task that called `runBounded` was cancelled.
    case cancelled
}

/// Runs `work` and returns when it finishes, when `limit` passes or when the calling task is
/// cancelled, whichever comes first. In the last two cases `work` is cancelled and left behind.
///
/// A cancelled ACP request does not end at once: it sends `$/cancel_request` and waits a grace
/// period for the agent's answer. Awaiting it would let a hung agent hold the caller for that
/// long too, so it is not awaited; it ends for good when the connection closes.
func runBounded<Value: Sendable>(
    _ limit: Duration,
    _ work: @escaping @Sendable () async throws -> Value
) async -> BoundedOutcome<Value> {
    let (outcomes, sink) = AsyncStream.makeStream(of: BoundedOutcome<Value>.self, bufferingPolicy: .unbounded)
    let worker = Task {
        do {
            sink.yield(.finished(.success(try await work())))
        } catch {
            sink.yield(.finished(.failure(error)))
        }
    }
    let timer = Task {
        do {
            try await Task.sleep(for: limit)
        } catch {
            return
        }
        sink.yield(.timedOut)
    }
    // The stream ends by itself when the calling task is cancelled, which reads as nil.
    var first: BoundedOutcome<Value> = .cancelled
    for await outcome in outcomes {
        first = outcome
        break
    }
    worker.cancel()
    timer.cancel()
    sink.finish()
    return first
}
