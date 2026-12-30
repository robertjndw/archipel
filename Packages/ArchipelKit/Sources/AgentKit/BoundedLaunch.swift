import Darwin
import Foundation
import RemoteFolderKit
import SandboxKit

/// What an adapter knows about a session when it says what the agent writes outside the worktree.
public struct SandboxContext: Sendable {
    public var worktree: URL
    public var homeDirectory: URL
    /// The session's environment, which is where overrides of the agent's folders such as
    /// `CLAUDE_CONFIG_DIR` live, so the rules name the folders the agent will really use.
    public var environment: [String: String]
    public var userID: uid_t

    public init(
        worktree: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String],
        userID: uid_t = getuid()
    ) {
        self.worktree = worktree
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.userID = userID
    }

    /// The folder `variable` names, or nil when it is unset, empty or relative. Agents fall back to
    /// their default for an empty value, and a relative one is read against the agent's working
    /// directory, the worktree, which is writable anyway; a rule for it would name a folder
    /// relative to nothing.
    func directory(_ variable: String) -> URL? {
        guard let value = environment[variable], value.hasPrefix("/") else { return nil }
        return URL(filePath: value, directoryHint: .isDirectory)
    }

    /// The folder `variable` names, else `relativePath` under the home folder.
    func directory(_ variable: String, orHome relativePath: String) -> URL {
        directory(variable) ?? homeDirectory.appending(path: relativePath, directoryHint: .isDirectory)
    }
}

/// Why a session bounded to its worktree cannot start. Every case reads as a sentence for the user.
public enum BoundedLaunchError: Error, Equatable, Sendable, LocalizedError {
    /// sandbox-exec looks a bare name up on the child's PATH, so what would run is not what the
    /// app found.
    case relativeExecutable(String)
    /// /usr/bin/sandbox-exec is missing or cannot be run.
    case sandboxUnavailable
    /// The profile would sit where the bounded process may write, so it could widen its own
    /// next launch.
    case profileWritable(String)
    /// Writing the profile failed; `reason` is already readable.
    case profileNotWritten(reason: String)
    /// The sandbox bounds processes on this Mac, and the worktree is on another machine.
    case remoteWorktree(RemoteFolderError)

    public var errorDescription: String? {
        switch self {
        case let .relativeExecutable(executable):
            String(localized: "\"\(executable)\" can't be limited to its worktree because its location isn't known.")
        case .sandboxUnavailable:
            String(localized: "This session can only write to its worktree, but the sandbox that enforces that isn't available on this Mac.")
        case let .profileWritable(path):
            String(localized: "This session can only write to its worktree, but its sandbox profile at \(path) would be writable from inside it.")
        case let .profileNotWritten(reason):
            String(localized: "This session can only write to its worktree, but its sandbox profile couldn't be written. \(reason)")
        case let .remoteWorktree(error):
            error.errorDescription
        }
    }
}

/// Runs a session's process inside a Seatbelt profile that lets it write only to its worktree and
/// what its agent declares. Pure apart from writing the profile, so the app's launch paths only
/// decide whether to call it.
public enum BoundedLaunch {
    /// Every bounded process's rules (`SandboxProfile.worktreeRules`), then the adapter's, then what
    /// package managers need (`PackageCaches`), then `extra`. Order only matters for reading the
    /// profile; any matching rule allows the write.
    /// `deniedSockets` are Unix sockets the process may not connect to, given by any spelling of
    /// their path.
    public static func rules(
        adapter: any AgentAdapter,
        context: SandboxContext,
        gitDirectory: URL?,
        deniedSockets: [URL] = [],
        extra: SandboxRules = SandboxRules()
    ) throws(BoundedLaunchError) -> SandboxRules {
        do {
            try context.worktree.requireLocal()
        } catch {
            throw .remoteWorktree(error)
        }
        return SandboxProfile.worktreeRules(worktree: context.worktree, gitDirectory: gitDirectory)
            .merging(adapter.sandboxRules(for: context))
            .merging(SandboxRules(deniedSockets: deniedSockets.map { .literal(resolving: $0) }))
            .merging(PackageCaches.rules(for: context))
            .merging(extra)
    }

    /// `command` run by sandbox-exec under `profile`, environment untouched. Throws instead of
    /// wrapping a relative executable, which sandbox-exec would look up on the child's PATH.
    public static func wrap(_ command: LaunchCommand, profile: URL) throws(BoundedLaunchError) -> LaunchCommand {
        guard command.executable.hasPrefix("/") else { throw .relativeExecutable(command.executable) }
        return LaunchCommand(
            executable: SandboxWrap.executable,
            arguments: SandboxWrap.arguments(profile: profile, executable: command.executable, arguments: command.arguments),
            environment: command.environment
        )
    }

    /// The real path of the user's temp folder, which every bounded profile lets the process
    /// write. For agents that keep their scratch files under /tmp unless told otherwise. Looked up
    /// once: it is the same for as long as the app runs, and the tab menus ask on every update.
    static let userTemporaryPath: String? = SandboxProfile.userTemporaryDirectories.first.map { SandboxPath.resolvedPath($0) }

    /// Whether sandbox-exec is there to run. macOS has shipped it for years, but it is deprecated,
    /// and a bounded session must not start when it is gone.
    public static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: SandboxWrap.executable)
    }

    /// Writes `rules` as `<name>.sb` into `directory` and returns the file. Throws
    /// `profileWritable` rather than write a profile that the process it bounds could rewrite,
    /// which happens when the support folder is moved into a worktree or a temp folder.
    public static func writeProfile(_ rules: SandboxRules, to directory: URL, name: String) throws(BoundedLaunchError) -> URL {
        let file = directory.appending(path: name + ".sb", directoryHint: .notDirectory)
        let paths = [directory, file].map { SandboxPath.resolvedPath($0) }
        if let exposed = paths.first(where: { allowsWrite(to: $0, under: rules) }) {
            throw .profileWritable(exposed)
        }
        do {
            return try SandboxProfile(rules: rules).write(to: directory, name: name)
        } catch {
            throw .profileNotWritten(reason: error.localizedDescription)
        }
    }

    /// Whether some rule allows writing to the real path `path`. A regex the system cannot read
    /// counts as allowing it, so the check errs on the side of refusing to launch.
    static func allowsWrite(to path: String, under rules: SandboxRules) -> Bool {
        rules.writable.contains { rule in
            switch rule {
            case let .subpath(folder):
                return folder == "/" || path == folder || path.hasPrefix(folder + "/")
            case let .literal(literal):
                return path == literal
            case let .regex(pattern):
                guard let regex = try? NSRegularExpression(pattern: pattern) else { return true }
                return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
            }
        }
    }
}
