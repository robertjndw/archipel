import CryptoKit
import Foundation

/// The agents whose skills folder `archipel skill install` knows.
public enum SkillAgent: String, CaseIterable, Codable, Sendable {
    case claude
    case codex
    case opencode
}

/// What happened at one skills folder. Codex and OpenCode read the same one, so a single result
/// can stand for both.
public struct SkillInstallResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case installed
        case updated
        case upToDate = "up-to-date"
        case leftAlone = "left-alone"
        case failed
    }

    public var agents: [SkillAgent]
    public var path: String
    public var status: Status
    public var detail: String?

    public init(agents: [SkillAgent], path: String, status: Status, detail: String? = nil) {
        self.agents = agents
        self.path = path
        self.status = status
        self.detail = detail
    }

    public var isProblem: Bool { status == .leftAlone || status == .failed }
}

public struct SkillInstallReport: Codable, Equatable, Sendable {
    public var results: [SkillInstallResult]
    /// Set when there was nothing to install into.
    public var problem: String?

    public init(results: [SkillInstallResult], problem: String? = nil) {
        self.results = results
        self.problem = problem
    }

    public var succeeded: Bool { problem == nil && !results.isEmpty && !results.contains { $0.isProblem } }
}

/// Writes the short `archipel-cli` skill that points an agent at `archipel guide`. The guide
/// itself stays in the binary, so it cannot drift from the app a session talks to.
///
/// Claude Code reads `~/.claude/skills` (or `$CLAUDE_CONFIG_DIR/skills`). Codex documents
/// `$HOME/.agents/skills` as its user skills location, and OpenCode lists `~/.agents/skills` among
/// its global compatibility folders, so both get the one copy.
public enum SkillInstaller {
    public static let folderName = "archipel-cli"
    public static let fileName = "SKILL.md"

    public static let stub = """
    ---
    name: archipel-cli
    description: Drive the Archipel app from the terminal with the archipel command. Use it to create a git worktree, hand a task to another agent, start claude or codex in a new worktree, list worktrees and sessions, or open a file in Archipel.
    ---

    # Archipel command line

    Use `"$ARCHIPEL_CLI"` if it is set (quoted, its path has a space in it), otherwise `archipel`.

    Run `archipel guide` first and follow it. It matches the installed app, and `archipel <command> --help` lists each command's flags. Do not invent commands or flags.

    If `archipel` reports that Archipel is not reachable, tell the user so and stop. Do not work around it with raw `git worktree`.

    """

    /// SHA-256 of every SKILL.md this command has shipped, hex encoded. A file that matches one of
    /// them was written by us and may be replaced; anything else is the user's. Add the digest of a
    /// new stub here and keep the old ones.
    public static let releasedDigests: Set<String> = [
        "4ce197f76af7d49fbe0d9d6c761410354901cd5420f8101630651d3796c97af4",
    ]

    public static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static var currentDigest: String { digest(of: Data(stub.utf8)) }

    /// The folders holding the agent's own configuration, which tell that it is installed.
    public static func configFolder(for agent: SkillAgent, home: URL, environment: [String: String]) -> URL {
        switch agent {
        case .claude:
            return nonEmpty(environment["CLAUDE_CONFIG_DIR"]).map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? home.appending(path: ".claude", directoryHint: .isDirectory)
        case .codex:
            return nonEmpty(environment["CODEX_HOME"]).map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? home.appending(path: ".codex", directoryHint: .isDirectory)
        case .opencode:
            let base = nonEmpty(environment["XDG_CONFIG_HOME"]).map { URL(fileURLWithPath: $0, isDirectory: true) }
                ?? home.appending(path: ".config", directoryHint: .isDirectory)
            return base.appending(path: "opencode", directoryHint: .isDirectory)
        }
    }

    /// The skills folder the agent reads.
    public static func skillsFolder(for agent: SkillAgent, home: URL, environment: [String: String]) -> URL {
        switch agent {
        case .claude:
            configFolder(for: .claude, home: home, environment: environment).appending(path: "skills", directoryHint: .isDirectory)
        case .codex, .opencode:
            home.appending(path: ".agents/skills", directoryHint: .isDirectory)
        }
    }

    /// The agents whose configuration folder exists.
    public static func detectedAgents(home: URL, environment: [String: String]) -> [SkillAgent] {
        SkillAgent.allCases.filter { agent in
            var isDirectory: ObjCBool = false
            let path = configFolder(for: agent, home: home, environment: environment).path
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// Installs for the given agents, or for the ones found on this Mac when none are given.
    public static func install(agents requested: [SkillAgent]?, home: URL, environment: [String: String]) -> SkillInstallReport {
        let agents = requested ?? detectedAgents(home: home, environment: environment)
        guard !agents.isEmpty else {
            return SkillInstallReport(
                results: [],
                problem: "no supported agent found (looked for the configuration folders of claude, codex and opencode). Name one with --agent."
            )
        }

        var order: [URL] = []
        var byFolder: [URL: [SkillAgent]] = [:]
        for agent in agents {
            let folder = skillsFolder(for: agent, home: home, environment: environment).standardizedFileURL
            if byFolder[folder] == nil { order.append(folder) }
            if !(byFolder[folder] ?? []).contains(agent) { byFolder[folder, default: []].append(agent) }
        }
        return SkillInstallReport(results: order.map { write(into: $0, agents: byFolder[$0] ?? []) })
    }

    private static func write(into skillsFolder: URL, agents: [SkillAgent]) -> SkillInstallResult {
        let folder = skillsFolder.appending(path: folderName, directoryHint: .isDirectory)
        let file = folder.appending(path: fileName)
        func result(_ status: SkillInstallResult.Status, _ detail: String? = nil) -> SkillInstallResult {
            SkillInstallResult(agents: agents, path: file.path, status: status, detail: detail)
        }

        let manager = FileManager.default
        switch kind(of: folder) {
        case .symlink: return result(.leftAlone, "\(folder.path) is a symbolic link")
        case .file, .other: return result(.leftAlone, "\(folder.path) exists and is not a folder")
        case .directory, .missing: break
        }

        var previous: Data?
        switch kind(of: file) {
        case .symlink: return result(.leftAlone, "\(file.path) is a symbolic link")
        case .directory, .other: return result(.leftAlone, "\(file.path) exists and is not a regular file")
        case .missing: break
        case .file:
            guard let data = manager.contents(atPath: file.path) else { return result(.failed, "could not read \(file.path)") }
            previous = data
        }

        if let previous {
            let existing = digest(of: previous)
            if existing == currentDigest { return result(.upToDate) }
            guard releasedDigests.contains(existing) else {
                return result(.leftAlone, "\(file.path) was not written by Archipel or has been edited")
            }
        }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(stub.utf8).write(to: file, options: .atomic)
        } catch {
            return result(.failed, error.localizedDescription)
        }
        return result(previous == nil ? .installed : .updated)
    }

    private enum EntryKind {
        case missing, file, directory, symlink, other
    }

    /// Looks at the entry itself and not at what a link points to.
    private static func kind(of url: URL) -> EntryKind {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFDIR: return .directory
        case S_IFLNK: return .symlink
        default: return .other
        }
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}
