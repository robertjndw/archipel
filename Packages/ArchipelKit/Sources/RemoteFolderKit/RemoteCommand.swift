import Foundation
import Synchronization

/// A program to run on another machine. No shell takes part, so nothing in an argument can turn
/// into a command.
public struct RemoteCommand: Sendable {
    /// The first word is looked up on the machine's PATH, or on the one in `environment`.
    public var argv: [String]
    /// As the machine spells it. Nil is the home folder there.
    public var folder: String?
    /// Set on top of the machine's own; nil removes a variable. Nothing of this Mac's goes along.
    public var environment: [String: String?]
    /// What the program reads. It sees the end after this.
    public var stdin: Data
    /// Nil waits for as long as the connection lasts.
    public var timeout: Duration?
    /// For stdout and stderr together, in bytes.
    public var outputLimit: Int
    /// How much output may be on its way at once, 4 MB at most. A long distance makes this the speed
    /// limit: one window per round trip. On a slow line it is what a key pressed in a terminal has to
    /// wait behind, so only a large download asks for more.
    public var outputWindow = Self.usualWindow

    public static let usualWindow = 256 << 10
    public static let downloadWindow = 1 << 20

    public init(
        _ argv: [String], in folder: String? = nil, environment: [String: String?] = [:], stdin: Data = Data(), timeout: Duration?,
        outputLimit: Int = 1 << 20
    ) {
        self.argv = argv
        self.stdin = stdin
        self.folder = folder
        self.environment = environment
        self.timeout = timeout
        self.outputLimit = outputLimit
    }
}

/// What a command printed and how it ended. All of it is the machine's word, which may be a lie.
public struct RemoteCommandOutput: Sendable {
    /// The way a shell reports it: 128 and the signal for a program that was killed.
    public var status: Int32
    public var stdout: Data
    public var stderr: Data

    public init(status: Int32, stdout: Data, stderr: Data) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Runs commands on one machine.
///
/// A runner stops the command and throws `timedOut` or `outputTooLarge` when it exceeds what the
/// `RemoteCommand` allows, and when the calling task is cancelled. For what `RemoteCommandError` has
/// no case for, a runner throws an error of its own.
public protocol RemoteCommandRunner: Sendable {
    /// With `onStdout` that output goes there piece by piece and in order, for what is too large to
    /// hold, and `stdout` in the result is empty. The program waits while a piece is handled, and
    /// what that throws stops it. `outputLimit` counts all the same.
    func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput
}

public enum RemoteCommandError: Error, Equatable, Sendable, LocalizedError {
    case notConnected
    case programNotFound(String)
    case folderNotFound(String)
    case timedOut
    case outputTooLarge
    /// The machine answered with something other than what was asked for.
    case unexpectedAnswer

    public var errorDescription: String? {
        switch self {
        case .notConnected: String(localized: "The machine isn't connected.")
        case .programNotFound("git"): String(localized: "Git isn't installed on the machine.")
        case let .programNotFound(name): String(localized: "\(name) isn't installed on the machine.")
        case let .folderNotFound(path): String(localized: "The folder \(path) doesn't exist on the machine.")
        case .timedOut: String(localized: "The machine didn't answer in time.")
        case .outputTooLarge: String(localized: "The machine sent more than Archipel can work with.")
        case .unexpectedAnswer: String(localized: "The machine sent an answer Archipel doesn't understand.")
        }
    }
}

/// How the packages reach the machines the app is connected to. The app registers a runner for
/// each. Without one every command fails, and never runs on this Mac instead.
public enum RemoteCommandRunners {
    private struct Entry {
        var runner: any RemoteCommandRunner
        var searchPATH = SearchPATH.unknown
        /// Tells an answer for this registration from one for an earlier one.
        let id = UUID()
    }

    private enum SearchPATH {
        case unknown
        case resolving(Task<String?, Never>)
        /// Nil when the machine's login shell gives no answer.
        case known(String?)
    }

    private static let entries = Mutex<[UUID: Entry]>([:])

    /// Nil forgets the machine. Registering again also asks its login shell for the PATH again, so
    /// doing it with every new connection picks up what was installed in between.
    public static func register(_ runner: (any RemoteCommandRunner)?, for machine: UUID) {
        entries.withLock { $0[machine] = runner.map { Entry(runner: $0) } }
    }

    /// Changes with every `register`, so with every connection. Nil for a machine that has no runner.
    /// For telling whether something learned about a machine is from this connection.
    public static func registration(of machine: UUID) -> UUID? {
        entries.withLock { $0[machine]?.id }
    }

    public static func run(
        _ command: RemoteCommand, on machine: UUID, onStdout: (@Sendable (Data) async throws -> Void)? = nil
    ) async throws -> RemoteCommandOutput {
        guard let runner = entries.withLock({ $0[machine]?.runner }) else { throw RemoteCommandError.notConnected }
        return try await runner.run(command, onStdout: onStdout)
    }

    /// The PATH the user's login shell has over there. A command started over ssh gets a bare one,
    /// without what Homebrew, nix or a version manager add.
    ///
    /// Asking can take seconds, so it happens once. `waiting: false` returns what is known now and
    /// has it looked up for the next time.
    public static func searchPATH(on machine: UUID, waiting: Bool) async -> String? {
        let task: Task<String?, Never>? = entries.withLock { entries in
            guard let entry = entries[machine] else { return nil }
            switch entry.searchPATH {
            case let .known(path): return Task { path }
            case let .resolving(task): return waiting ? task : nil
            case .unknown:
                let task = Task.detached { await resolveSearchPATH(on: machine, for: entry.id) }
                entries[machine]?.searchPATH = .resolving(task)
                return waiting ? task : nil
            }
        }
        return await task?.value
    }

    private static func resolveSearchPATH(on machine: UUID, for id: UUID) async -> String? {
        let answer: SearchPATH
        do {
            answer = .known(try await RemoteLoginShell.locate([], on: machine).searchPATH)
        } catch RemoteCommandError.timedOut, RemoteCommandError.unexpectedAnswer {
            // A profile that hangs or leads elsewhere will do so again. Every write would wait for it.
            answer = .known(nil)
        } catch {
            answer = .unknown
        }
        entries.withLock { entries in
            if entries[machine]?.id == id { entries[machine]?.searchPATH = answer }
        }
        guard case let .known(path) = answer else { return nil }
        return path
    }
}
