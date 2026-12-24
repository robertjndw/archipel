import Foundation
import RemoteFolderKit

extension RemoteMachine {
    /// This machine for `RemoteCommandRunners`. Holds on to it, so it has to be taken out of there
    /// when the machine is removed.
    public nonisolated var commandRunner: any RemoteCommandRunner { MachineCommandRunner(remote: self) }
}

private struct MachineCommandRunner: RemoteCommandRunner {
    let remote: RemoteMachine

    func run(_ command: RemoteCommand) async throws -> RemoteCommandOutput {
        do {
            return try await limited(to: command.timeout) {
                let output = try await remote.run(
                    command.argv, in: command.folder, environment: command.environment, outputLimit: command.outputLimit
                )
                return RemoteCommandOutput(status: output.status, stdout: output.stdout, stderr: output.stderr)
            }
        } catch let error as RemoteError {
            throw Self.translated(error, for: command)
        }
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
