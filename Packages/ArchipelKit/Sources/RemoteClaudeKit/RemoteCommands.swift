import Foundation

public enum RemoteCommandStream: Sendable { case stdout, stderr }

/// All this target needs from the connection to the machine: running a program there.
public protocol RemoteCommands: Sendable {
    /// Runs `argv` on the machine, no shell in between, and returns its exit status.
    ///
    /// Output arrives piece by piece and in order, and the program waits while a piece is handled.
    /// Cancelling the task has to stop the program and everything it started. Throws when the
    /// program could not be started or the connection was lost, in which case it may have run.
    func run(
        _ argv: [String], stdin: Data, onOutput: @escaping @Sendable (RemoteCommandStream, Data) async -> Void
    ) async throws -> Int32

    /// The PATH the user's terminals have on the machine, if that is known. May wait for the answer.
    func searchPATH() async -> String?
}
