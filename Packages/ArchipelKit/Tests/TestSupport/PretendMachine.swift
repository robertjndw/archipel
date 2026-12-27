import Foundation
import RemoteFolderKit
import Synchronization

/// Another machine, as far as `RemoteCommandRunners` can tell. Its commands really run, on this Mac,
/// but with nothing of the caller's environment and a throwaway home folder.
///
/// With `ARCHIPEL_TEST_CONTAINER` set to the name of a running container they run in there, which
/// is how the same tests check other systems by hand.
public final class PretendMachine: Sendable {
    public static let container = ProcessInfo.processInfo.environment["ARCHIPEL_TEST_CONTAINER"]

    public let id = UUID()
    /// With symlinks resolved.
    public let home: String
    private let runner: Runner

    /// `shell` is the user's login shell there. `path` is what a command over ssh gets.
    public init(shell: String = "/bin/sh", path: String = "/usr/bin:/bin:/usr/sbin:/sbin") async throws {
        let made = try await Runner(variables: ["PATH": path], container: Self.container)
            .run(RemoteCommand(["/bin/sh", "-c", #"d=$(mktemp -d /tmp/archipel-machine.XXXXXX) && cd -P "$d" && pwd -P"#], timeout: .seconds(60)), onStdout: nil)
        home = String(decoding: made.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        guard home.contains("archipel-machine.") else { throw CocoaError(.fileWriteUnknown) }
        runner = Runner(variables: ["HOME": home, "SHELL": shell, "PATH": path, "USER": "me", "LOGNAME": "me"], container: Self.container)
        RemoteCommandRunners.register(runner, for: id)
    }

    deinit {
        RemoteCommandRunners.register(nil, for: id)
        // A container is thrown away as a whole.
        if Self.container == nil { try? FileManager.default.removeItem(atPath: home) }
    }

    /// The commands run so far, in order.
    public var commands: [RemoteCommand] { runner.log.commands.withLock { $0 } }

    public func disconnect() { RemoteCommandRunners.register(nil, for: id) }
    public func connect() { RemoteCommandRunners.register(runner, for: id) }

    /// A folder below the home folder, or the home folder itself.
    public func url(_ path: String = "") throws -> URL {
        guard let place = RemotePath(machine: id, absolutePath: path.isEmpty ? home : home + "/" + path) else { throw CocoaError(.fileReadInvalidFileName) }
        return place.url(isDirectory: true)
    }

    /// Runs a script in the home folder to set something up or look at it. Not among `commands`.
    @discardableResult
    public func sh(_ script: String) async throws -> String {
        let output = try await Runner(variables: runner.variables, container: runner.container)
            .run(RemoteCommand(["/bin/sh", "-ec", script], timeout: nil), onStdout: nil)
        guard output.status == 0 else {
            throw NSError(domain: "PretendMachine", code: Int(output.status), userInfo: [NSLocalizedDescriptionKey: String(decoding: output.stderr, as: UTF8.self)])
        }
        return String(decoding: output.stdout, as: UTF8.self)
    }

    private final class Log: Sendable {
        let commands = Mutex<[RemoteCommand]>([])
    }

    private struct Runner: RemoteCommandRunner {
        let variables: [String: String]
        let container: String?
        let log = Log()

        func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
            log.commands.withLock { $0.append(command) }
            var environment = variables
            for (name, value) in command.environment { environment[name] = value }
            let folder = command.folder ?? variables["HOME"] ?? "/"
            // Reports a missing folder or program the way the helper does, before the command runs.
            let check = #"cd "$1" 2>/dev/null || exit 91; command -v "$2" >/dev/null 2>&1 || exit 92; shift; exec "$@""#
            var argv = ["/usr/bin/env", "-i"] + environment.map { "\($0)=\($1)" } + ["/bin/sh", "-c", check, "check", folder] + command.argv
            if let container { argv = ["/usr/bin/env", "docker", "exec", "-i", container] + argv }
            let output = try await runProcess(URL(filePath: argv[0]), Array(argv.dropFirst()), stdin: command.stdin)
            switch output.status {
            case 91: throw RemoteCommandError.folderNotFound(folder)
            case 92: throw RemoteCommandError.programNotFound(command.argv[0])
            default: break
            }
            guard output.stdout.count + output.stderr.count <= command.outputLimit else { throw RemoteCommandError.outputTooLarge }
            guard let onStdout else { return RemoteCommandOutput(status: output.status, stdout: output.stdout, stderr: output.stderr) }
            // In pieces, like over a connection.
            for start in stride(from: 0, to: output.stdout.count, by: 32 << 10) { try await onStdout(Data(output.stdout.dropFirst(start).prefix(32 << 10))) }
            return RemoteCommandOutput(status: output.status, stdout: Data(), stderr: output.stderr)
        }
    }
}

/// A machine that says whatever the test wants.
public struct ScriptedMachine: RemoteCommandRunner {
    private let answer: @Sendable (RemoteCommand) async throws -> RemoteCommandOutput

    /// Registers itself, and stays so.
    public static func register(_ answer: @escaping @Sendable (RemoteCommand) async throws -> RemoteCommandOutput) -> UUID {
        let id = UUID()
        RemoteCommandRunners.register(ScriptedMachine(answer: answer), for: id)
        return id
    }

    public func run(_ command: RemoteCommand, onStdout: (@Sendable (Data) async throws -> Void)?) async throws -> RemoteCommandOutput {
        var output = try await answer(command)
        guard let onStdout else { return output }
        try await onStdout(output.stdout)
        output.stdout = Data()
        return output
    }
}

extension RemoteCommandOutput {
    public static func printed(_ text: String, status: Int32 = 0, stderr: String = "") -> RemoteCommandOutput {
        RemoteCommandOutput(status: status, stdout: Data(text.utf8), stderr: Data(stderr.utf8))
    }
}
