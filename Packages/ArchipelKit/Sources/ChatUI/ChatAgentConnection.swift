import ACPKit
import Foundation
import RemoteFolderKit

/// A started agent: the pipe to it, plus what a chat needs from the process behind it.
public struct ChatAgentConnection: Sendable {
    public var transport: any ACPTransport
    /// The end of the agent's stderr, for failure messages.
    public var stderrText: @Sendable () -> String
    /// Stops the process without waiting, for app quit.
    public var terminateNow: @Sendable () -> Void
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
        terminateNow: @escaping @Sendable () -> Void = {},
        waitForExit: @escaping @Sendable (Duration) async -> Bool = { _ in true },
        hasExited: @escaping @Sendable () -> Bool = { false },
        processID: Int32? = nil
    ) {
        self.transport = transport
        self.stderrText = stderrText
        self.terminateNow = terminateNow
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

    private var entries: [(owner: UUID, connection: ChatAgentConnection)] = []

    func register(_ connection: ChatAgentConnection, owner: UUID) {
        pruneExited()
        entries.append((owner, connection))
    }

    /// Signals every process `owner` started that may still be running.
    func terminate(owner: UUID) {
        pruneExited()
        for entry in entries where entry.owner == owner { entry.connection.terminateNow() }
    }

    func terminateAll() {
        pruneExited()
        for entry in entries { entry.connection.terminateNow() }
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
