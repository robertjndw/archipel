import Foundation
import RemoteFolderKit
import Synchronization

/// Runs the relay's scripts on a machine.
enum GitRelayMachine {
    /// As `GitProcess` has it for a machine: nobody sits there to answer, and nothing is this Mac's.
    private static let environment: [String: String?] = [
        "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "", "SSH_ASKPASS_REQUIRE": "never", "GCM_INTERACTIVE": "never",
        "LC_ALL": nil, "LANGUAGE": nil, "LC_MESSAGES": "C", "GIT_OPTIONAL_LOCKS": "0",
        // A partial clone would go and ask the server for what it lacks, which it can't sign in to.
        "GIT_NO_LAZY_FETCH": "1",
    ]

    /// `waitsForPATH` for scripts that can run a hook, which needs what the user's shell puts there.
    static func run(
        _ script: String, _ arguments: [String], in place: RemotePath, stdin: Data = Data(), waitsForPATH: Bool, timeout: Duration?,
        outputLimit: Int = 1 << 20, onStdout: (@Sendable (Data) async throws -> Void)? = nil
    ) async throws -> RemoteCommandOutput {
        var command = RemoteCommand(
            ["/bin/sh", "-c", script, "archipel"] + arguments, in: place.absolutePath, environment: environment, stdin: stdin,
            timeout: timeout, outputLimit: outputLimit
        )
        // Only the history that comes over is streamed.
        if onStdout != nil { command.outputWindow = RemoteCommand.downloadWindow }
        if let path = await RemoteCommandRunners.searchPATH(on: place.machine, waiting: waitsForPATH) { command.environment["PATH"] = path }
        var output = try await RemoteCommandRunners.run(command, on: place.machine, onStdout: onStdout)
        if isMissingGit(output), command.environment["PATH"] == nil, let path = await RemoteCommandRunners.searchPATH(on: place.machine, waiting: true) {
            command.environment["PATH"] = path
            output = try await RemoteCommandRunners.run(command, on: place.machine, onStdout: onStdout)
        }
        if isMissingGit(output) { throw RemoteCommandError.programNotFound("git") }
        return output
    }

    private static func isMissingGit(_ output: RemoteCommandOutput) -> Bool {
        // A Mac without the developer tools has a git that only says so.
        output.status == 127 || (output.status != 0 && output.stderr.starts(with: "xcode-select:".utf8))
    }

    static func readable(_ output: RemoteCommandOutput) -> GitProcess.Output {
        GitProcess.Output(status: output.status, stdout: "", stderr: readable(String(decoding: output.stderr.suffix(16 << 10), as: UTF8.self)))
    }

    /// Text for the user from someone else's program. Line breaks and tabs stay.
    static func readable(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar == "\n" || scalar == "\t": result.append(scalar)
            // What git ends each update of a progress line with.
            case .control where scalar == "\r": result.append("\n")
            case .control, .format, .lineSeparator, .paragraphSeparator: break
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}

/// Lets one caller at a time through for each key, in the order they came.
final class KeyedLock<Key: Hashable & Sendable>: Sendable {
    private struct Waiter {
        var id: UUID
        var continuation: CheckedContinuation<Bool, Never>
    }

    /// A key that is here is taken.
    private let waiters = Mutex<[Key: [Waiter]]>([:])

    /// Throws when the task is cancelled while it waits, and `release` must not be called then.
    func acquire(_ key: Key) async throws {
        let id = UUID()
        let isFree = waiters.withLock { waiters in
            guard waiters[key] == nil else { return false }
            waiters[key] = []
            return true
        }
        if isFree { return }
        let isGranted = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer: Bool? = waiters.withLock { waiters in
                    if Task.isCancelled { return false }
                    guard waiters[key] != nil else {
                        waiters[key] = []
                        return true
                    }
                    waiters[key]?.append(Waiter(id: id, continuation: continuation))
                    return nil
                }
                if let answer { continuation.resume(returning: answer) }
            }
        } onCancel: {
            let waiter: Waiter? = waiters.withLock { waiters in
                guard let index = waiters[key]?.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters[key]?.remove(at: index)
            }
            waiter?.continuation.resume(returning: false)
        }
        guard isGranted else { throw CancellationError() }
    }

    /// All that are taken.
    var keys: [Key] { waiters.withLock { Array($0.keys) } }

    /// How many are in line behind whoever has it. Nil when nobody has.
    func waiting(for key: Key) -> Int? { waiters.withLock { $0[key]?.count } }

    func release(_ key: Key) {
        let next: Waiter? = waiters.withLock { waiters in
            guard waiters[key]?.isEmpty == false else {
                waiters[key] = nil
                return nil
            }
            return waiters[key]?.removeFirst()
        }
        next?.continuation.resume(returning: true)
    }
}
