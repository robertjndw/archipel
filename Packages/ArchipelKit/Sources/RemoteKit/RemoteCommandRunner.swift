import Foundation
import RemoteFolderKit
import Synchronization

extension RemoteMachine {
    /// This machine for `RemoteCommandRunners`. Holds on to it, so it has to be taken out of there
    /// when the machine is removed.
    public nonisolated var commandRunner: any RemoteCommandRunner { MachineCommandRunner(remote: self) }
}

private struct MachineCommandRunner: RemoteCommandRunner {
    let remote: RemoteMachine
    private static let stderrLimit = 1 << 20

    func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
        do {
            return try await limited(to: command.timeout) {
                guard let onStdout else {
                    let output = try await remote.run(
                        command.argv, in: command.folder, environment: command.environment, stdin: command.stdin, window: command.outputWindow,
                        outputLimit: command.outputLimit
                    )
                    return RemoteCommandOutput(status: output.status, stdout: output.stdout, stderr: output.stderr)
                }
                return try await stream(command, to: onStdout)
            }
        } catch let error as RemoteError {
            throw Self.translated(error, for: command)
        }
    }

    private func stream(_ command: RemoteCommand, to onStdout: @escaping @Sendable (Data) async throws -> Void) async throws -> RemoteCommandOutput {
        let progress = Mutex<(count: Int, stderr: Data, failure: (any Error)?)>((0, Data(), nil))
        let work = Task {
            try await remote.run(
                command.argv, in: command.folder, environment: command.environment, stdin: command.stdin, window: command.outputWindow
            ) { stream, data in
                let isFine = progress.withLock { progress in
                    guard progress.failure == nil else { return false }
                    progress.count += data.count
                    if progress.count > command.outputLimit { progress.failure = RemoteCommandError.outputTooLarge }
                    // The limit can be gigabytes when the output only passes through.
                    if stream == .stderr { progress.stderr += data.prefix(max(0, Self.stderrLimit - progress.stderr.count)) }
                    return progress.failure == nil
                }
                if isFine, stream == .stdout {
                    do { try await onStdout(data) } catch { progress.withLock { $0.failure = $0.failure ?? error } }
                }
                // Nothing here can throw into the command, so it is stopped by cancelling it.
                if progress.withLock({ $0.failure }) != nil { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
        let (_, stderr, failure) = progress.withLock { $0 }
        if let failure { throw failure }
        return RemoteCommandOutput(status: try result.get().status, stdout: Data(), stderr: stderr)
    }

    /// Whichever ends first cancels the other, and a cancelled command is stopped over there.
    private func limited(
        to timeout: Duration?, _ work: @escaping @Sendable () async throws -> RemoteCommandOutput
    ) async throws -> RemoteCommandOutput {
        guard let timeout else { return try await work() }
        return try await withThrowingTaskGroup(of: RemoteCommandOutput.self) { group in
            group.addTask(operation: work)
            group.addTask {
                // Doesn't count while the Mac sleeps, so waking up does not read as a slow answer.
                try await Task.sleep(for: timeout, clock: .suspending)
                throw RemoteCommandError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// The helper names the step that failed and the system's error: `chdir: NOENT`, `exec: ACCES`.
    static func translated(_ error: RemoteError, for command: RemoteCommand) -> any Error {
        switch error {
        case .notConnected: RemoteCommandError.notConnected
        case .outputTooLarge: RemoteCommandError.outputTooLarge
        case .refused(code: "SpawnFailed", message: "exec: NOENT"): RemoteCommandError.programNotFound(command.argv.first ?? "")
        case .refused(code: "SpawnFailed", message: "chdir: NOENT"), .refused(code: "SpawnFailed", message: "chdir: NOTDIR"):
            RemoteCommandError.folderNotFound(command.folder ?? "~")
        default: error
        }
    }
}
