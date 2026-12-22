import ACPKit
import Foundation
import Synchronization

/// Carries bytes to and from the helper.
protocol Wire: Sendable {
    /// `onBytes` is called in order and nothing more is read until it returns, so a machine that
    /// sends without end waits for us instead of filling memory. `onEnd` comes once, after it.
    func start(onBytes: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (WireEnd) -> Void) throws
    /// Queues and returns at once. `done` is called when the bytes left this process, or never will.
    func send(_ data: Data, done: @escaping @Sendable () -> Void)
    func stop()
}

/// How a wire ended. `status` is nil when the process was signaled or is not known to have exited.
struct WireEnd: Sendable {
    var status: Int32?
    var stderr = ""

    /// The last line, which is where programs put the reason.
    var reason: String {
        stderr.split(whereSeparator: \.isNewline).last.map { String($0).plain } ?? ""
    }
}

/// A program to start, with everything it gets to see.
struct Launch: Sendable, Equatable {
    var executable: String
    var arguments: [String]
    var environment: [String: String]
}

/// The helper at the other end of a child process, normally ssh.
final class ProcessWire: Wire {
    private let launch: Launch
    private let child = Mutex<ChildProcess?>(nil)

    init(_ launch: Launch) {
        self.launch = launch
    }

    /// The child's pid, for tests that kill it.
    var pid: pid_t? { child.withLock { $0?.pid } }

    func start(onBytes: @escaping @Sendable (Data) -> Void, onEnd: @escaping @Sendable (WireEnd) -> Void) throws {
        let child = try ChildProcess(
            executable: launch.executable, arguments: launch.arguments, environment: launch.environment, onOutput: onBytes
        )
        self.child.withLock { $0 = child }
        Task {
            for await _ in child.output {}
            // A killed process closes its pipes a moment before it can be reaped.
            let termination = await child.waitForExit(timeout: .seconds(2))
            var end = WireEnd(stderr: child.stderrText)
            if case let .exited(code) = termination { end.status = code }
            onEnd(end)
        }
    }

    func send(_ data: Data, done: @escaping @Sendable () -> Void) {
        guard let child = child.withLock({ $0 }) else { return done() }
        // A failed write means the process is going away, which `onEnd` reports with the reason.
        child.enqueue(data) { _ in done() }
    }

    func stop() {
        guard let child = child.withLock({ $0 }) else { return }
        // Closing its input lets the helper end the commands it still runs. The signals after that
        // are for an ssh that waits for a network that is gone.
        Task { await child.shutdown(gracePeriod: .seconds(1), terminateTimeout: .seconds(1)) }
    }
}
