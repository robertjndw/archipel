import ArchipelCore
import Foundation
import GitKit
import RemoteFolderKit
import RemoteKit

/// The worktree an orchestrator run works in, as far as the run needs to know it: where it is,
/// which branch it is on, and how to mark a point it can come back to.
///
/// On another machine every question waits for as long as that is offline. A connection that breaks
/// in the middle is nothing the run should hear of either: all of them can be asked again.
public struct GitRunWorkspace: RunWorkspace {
    public let root: URL
    private let git: GitClient
    /// Reads something observable. Nil for a worktree on this Mac.
    private let isReachable: (@MainActor @Sendable () -> Bool)?
    private let settling: Duration

    /// `isReachable` is about the machine `root` is on. For how long after an outage a failure of git
    /// may still be about that is `settling`; see `reachingMachine`.
    public init(root: URL, git: GitClient, isReachable: (@MainActor @Sendable () -> Bool)? = nil, settling: Duration = .seconds(30)) {
        self.root = root
        self.git = git
        self.isReachable = isReachable
        self.settling = settling
    }

    public func reachability() -> AsyncStream<Bool>? {
        guard let isReachable else { return nil }
        let (states, sink) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .unbounded)
        let task = Task { @MainActor in
            for await state in Observations({ isReachable() }) { sink.yield(state) }
        }
        sink.onTermination = { _ in task.cancel() }
        return states
    }

    public func branch() async throws -> String? {
        try await reachingMachine { try await git.checkedOutBranch(in: root) }
    }

    public func changedFiles(from: String, to: String) async -> [String]? {
        try? await reachingMachine { try await git.changedFiles(from: from, to: to, in: root) }
    }

    public func checkpoint(mode: CheckpointMode, runID: UUID, index: Int, message: String) async throws -> String {
        // The first checkpoint is where the run starts from, taken before any task ran. Whatever is
        // uncommitted then is the user's own work, which a run must not commit under its name, so
        // the starting point is a snapshot in either mode.
        if mode == .commits, index == 0, let obstacle = try await reachingMachine({ try await git.obstacleToCommitting(in: root) }) {
            // Committing stages everything, so whatever is uncommitted now would land in the
            // run's first commit under the run's name. The run waits until that is sorted out.
            throw GitError(message: String(localized: "\(obstacle) Commit or stash first, or let this run use snapshots instead of commits."))
        }
        return try await reachingMachine {
            if mode == .snapshots || index == 0 {
                return try await git.snapshotCheckpoint(ref: GitClient.checkpointRef(runID: runID, index: index), message: message, in: root)
            }
            return try await git.commitCheckpoint(message: message, in: root)
        }
    }

    public func places(of paths: [String]) async -> [[String]?] {
        guard let place = RemotePath(root) else { return [] }
        return (try? await reachingMachine { try await RemoteRealPaths.resolve([place.absolutePath] + paths, on: place.machine) }) ?? []
    }

    // MARK: Waiting for the machine

    /// Runs `work` once the machine can be reached, and again when the connection breaks in the middle.
    private func reachingMachine<Value: Sendable>(_ work: () async throws -> Value) async throws -> Value {
        guard let isReachable else { return try await work() }
        var broke: ContinuousClock.Instant?
        var timeouts = 0
        while true {
            await Self.wait(until: isReachable)
            // Also what keeps a run that was stopped meanwhile from committing now.
            try Task.checkCancellation()
            do {
                return try await work()
            } catch where Self.isAboutConnection(error) {
                // On a dead connection a command also just takes too long. One that does so again and
                // again is slow by itself, and the run should say so.
                if case RemoteCommandError.timedOut = error {
                    timeouts += 1
                    if timeouts == 3 { throw error }
                }
                broke = .now
                // It can take a moment until the machine counts as unreachable.
                try await Task.sleep(for: .milliseconds(100))
            } catch let error as GitError {
                // The command that was cut off may not know it yet and still hold git's lock, or have
                // just moved the branch.
                guard let broke, ContinuousClock.now - broke < settling else { throw error }
                try await Task.sleep(for: min(.seconds(1), settling / 10))
            }
        }
    }

    @MainActor private static func wait(until isReachable: @escaping @MainActor @Sendable () -> Bool) async {
        for await isUp in Observations({ isReachable() }) where isUp { return }
    }

    static func isAboutConnection(_ error: any Error) -> Bool {
        switch error {
        case RemoteCommandError.notConnected, RemoteCommandError.timedOut: true
        case let error as RemoteError: error == .notConnected || error.isWorthRetrying
        default: false
        }
    }
}
