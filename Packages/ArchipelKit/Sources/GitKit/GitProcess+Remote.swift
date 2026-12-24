import Foundation
import RemoteFolderKit
import Synchronization

extension GitProcess {
    /// One machine must not use up the slots of another, nor those of this Mac.
    private static let machineLimiters = Mutex<[UUID: ProcessLimiter]>([:])

    /// Git on a machine reads that machine's config and environment, and nothing of this Mac's.
    private static func machineEnvironment(readOnly: Bool, extra: [String: String]) -> [String: String?] {
        var environment: [String: String?] = [
            // Nobody sits there to answer. An empty askpass counts as one and keeps the others out.
            "GIT_TERMINAL_PROMPT": "0", "GIT_ASKPASS": "", "SSH_ASKPASS_REQUIRE": "never", "GCM_INTERACTIVE": "never",
            // English messages, which some callers look into, with file names and hooks left in the
            // user's own encoding.
            "LC_ALL": nil, "LANGUAGE": nil, "LC_MESSAGES": "C",
        ]
        if readOnly { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        return environment.merging(extra) { $1 }
    }

    /// More than the status of any repository worth showing. Past the second limit each entry would
    /// still be small, and showing them would bring this Mac to a halt.
    private static let machineOutputLimit = 16 << 20
    private static let machineEntryLimit = 200_000

    static func runRemotely(
        _ arguments: [String], in folder: RemotePath, readOnly: Bool, environment extra: [String: String], timeout: Duration?
    ) async throws -> Output {
        let translated = try arguments.map { argument throws(RemoteFolderError) in try RemotePath.argument(argument, on: folder.machine) }
        var command = RemoteCommand(
            ["git", "-c", "core.quotepath=false"] + translated, in: folder.absolutePath,
            environment: machineEnvironment(readOnly: readOnly, extra: extra), timeout: timeout, outputLimit: machineOutputLimit
        )
        let limiter = machineLimiters.withLock { limiters in
            let limiter = limiters[folder.machine] ?? ProcessLimiter(limit: 8)
            limiters[folder.machine] = limiter
            return limiter
        }
        // A task of its own, because cancelling the caller must not stop git halfway, as with a
        // local command.
        return try await Task {
            await limiter.acquire()
            defer { limiter.release() }
            // As on this Mac: a write can run hooks and filters, which need the user's PATH.
            if let path = await RemoteCommandRunners.searchPATH(on: folder.machine, waiting: !readOnly) { command.environment["PATH"] = path }
            do {
                return try await output(of: command, on: folder.machine)
            } catch RemoteCommandError.programNotFound {
                // It can be one that only the user's PATH leads to.
                guard command.environment["PATH"] == nil, let path = await RemoteCommandRunners.searchPATH(on: folder.machine, waiting: true) else { throw RemoteCommandError.programNotFound("git") }
                command.environment["PATH"] = path
                return try await output(of: command, on: folder.machine)
            }
        }.value
    }

    private static func output(of command: RemoteCommand, on machine: UUID) async throws -> Output {
        let output = try await RemoteCommandRunners.run(command, on: machine)
        guard output.stdout.lazy.filter({ $0 == 0 || $0 == UInt8(ascii: "\n") }).count <= machineEntryLimit else { throw RemoteCommandError.outputTooLarge }
        let stderr = readable(output.stderr)
        // A Mac without the developer tools has a git that only says so.
        if output.status != 0, stderr.hasPrefix("xcode-select:") { throw RemoteCommandError.programNotFound("git") }
        return Output(status: output.status, stdout: String(decoding: output.stdout, as: UTF8.self), stderr: stderr)
    }

    /// Error messages end up in front of the user. Line breaks and tabs stay, which the messages of
    /// `switch` and `worktree add` are taken apart by.
    private static func readable(_ stderr: Data) -> String {
        var result = String.UnicodeScalarView()
        for scalar in String(decoding: stderr.prefix(16 << 10), as: UTF8.self).unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control where scalar == "\n" || scalar == "\t": result.append(scalar)
            case .control, .format, .lineSeparator, .paragraphSeparator: break
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}
