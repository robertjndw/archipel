import ACPKit
import Foundation
import RemoteFolderKit
import SandboxKit
import Synchronization

/// A Claude Code that was seen to keep to the machine. The only way to get one is to try it out, and
/// a launch takes nothing else.
///
/// A minimum version alone would let every later one through, and those are where a new way out would
/// be. A list of versions would lock users out on every update, which come almost daily. So each
/// binary is tried once: with the same options, variables and sandbox as a real session, in a folder
/// that is full of traps, with a stand-in for the API that sees what Claude would send. The minimum
/// is still there, because the trial cannot show everything, and older versions were never looked at.
public struct VerifiedClaude: Sendable, Equatable {
    static let minimumVersion = "2.1.355"

    /// The program itself, not a link to it.
    public let path: String
    public let version: String
    private let identity: Identity

    /// The same file as at the trial, or nil. Homebrew replaces it while the app runs.
    var current: String? { Identity(path) == identity ? path : nil }

    /// Starts Claude a few times, which takes a second or two, or answers from memory when this file
    /// was tried before. Never with the user's home folder, settings or login.
    public static func verify(_ claude: URL) async throws(RemoteClaudeError) -> VerifiedClaude {
        let path = SandboxPath.resolvedPath(claude)
        guard let identity = Identity(path), FileManager.default.isExecutableFile(atPath: path) else { throw .claudeMissing(path) }
        if let known = known.withLock({ $0[identity] }) { return known }
        guard isNative(path) else { throw .claudeNotNative(path) }
        guard FileManager.default.isExecutableFile(atPath: SandboxWrap.executable) else { throw .sandboxUnavailable }

        let trial = try ClaudeTrial(claude: path)
        defer { trial.remove() }
        let version = try await trial.version()
        guard version.compare(minimumVersion, options: .numeric) != .orderedAscending else { throw .claudeTooOld(found: version, needed: minimumVersion) }
        let options = try await trial.options()
        let missing = RemoteClaudeLaunch.requiredOptions.filter { !options.contains($0) }
        guard missing.isEmpty else { throw .optionsMissing(missing) }
        let verified = VerifiedClaude(path: path, version: version, identity: identity)
        try await trial.run(verified)
        known.withLock { $0[identity] = verified }
        return verified
    }

    private static let known = Mutex<[Identity: VerifiedClaude]>([:])

    init(untested path: String) {
        self.path = path
        version = ""
        identity = Identity(path) ?? Identity(path: path)
    }

    private init(path: String, version: String, identity: Identity) {
        self.path = path
        self.version = version
        self.identity = identity
    }

    private struct Identity: Hashable, Sendable {
        var path: String
        var inode: UInt64 = 0
        var size: Int64 = 0
        var changed: [Int] = []

        init(path: String) { self.path = path }

        init?(_ path: String) {
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.path = path
            inode = info.st_ino
            size = info.st_size
            changed = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec, info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
        }
    }

    /// Mach-O, for one or for several architectures.
    private static func isNative(_ path: String) -> Bool {
        guard let file = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? file.close() }
        let start = try? file.read(upToCount: 4)
        return [Data([0xCF, 0xFA, 0xED, 0xFE]), Data([0xCA, 0xFE, 0xBA, 0xBE])].contains(start)
    }
}

/// Tries a Claude out in a home folder of its own.
struct ClaudeTrial {
    private let claude: String
    private let folder: URL
    private let home: URL
    private let project = RemoteClaudeProject(
        machineName: "trial", system: "Linux", folder: RemotePath(machine: UUID(), absolutePath: "/trial")!
    )

    init(claude: String) throws(RemoteClaudeError) {
        self.claude = claude
        folder = URL(filePath: SandboxPath.resolvedPath(FileManager.default.temporaryDirectory)).appending(path: "archipel-claude-\(UUID().uuidString)", directoryHint: .isDirectory)
        home = folder.appending(path: "home", directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw .filesNotWritten(error.localizedDescription) }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func version() async throws(RemoteClaudeError) -> String {
        let output = try await run(["--version"])
        guard let version = output.split(separator: " ").first, version.wholeMatch(of: /\d+(\.\d+)+/) != nil else {
            throw .trialFailed("claude --version said: \(ToolText.line(output))")
        }
        return String(version)
    }

    func options() async throws(RemoteClaudeError) -> Set<String> {
        Set(try await run(["--help"]).matches(of: /--[A-Za-z][A-Za-z-]*/).map { String($0.output) })
    }

    /// Without the API, in the sandbox of a session.
    private func run(_ arguments: [String]) async throws(RemoteClaudeError) -> String {
        let path = SandboxPath.resolvedPath(folder)
        let enclosure = ClaudeEnclosure(
            claude: claude, home: ClaudeHome(home: home, environment: [:]), account: .trial(key: "", port: 1), workingFolder: path + "/work", approvals: path + "/none",
            temporaryFolder: path + "/tmp", toolConfiguration: path + "/none", toolPort: 1
        )
        let profile: URL
        do {
            for name in ["work", "tmp"] { try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: true) }
            profile = try ClosedSandboxProfile(allowances: enclosure.allowances()).write(to: folder, name: "ask")
        } catch { throw error as? RemoteClaudeError ?? .filesNotWritten(error.localizedDescription) }
        let result = await Program.run(
            "/usr/bin/env",
            ["-i", "HOME=\(path)/home", "PATH=/usr/bin:/bin", "TMPDIR=\(path)/tmp", "DISABLE_AUTOUPDATER=1", SandboxWrap.executable]
                + SandboxWrap.arguments(profile: profile, executable: claude, arguments: arguments),
            in: folder.appending(path: "work")
        )
        guard result.status == 0 else { throw .trialFailed("claude \(arguments[0]) failed: \(ToolText.line(result.output))") }
        return result.output
    }

    func run(_ verified: VerifiedClaude) async throws(RemoteClaudeError) {
        let marker = "trap-" + UUID().uuidString
        let api = StandInAPI()
        let server = RemoteToolServer(project: project, commands: NoMachine())
        defer {
            api.stop()
            server.stop()
        }
        let launch: RemoteClaudeLaunch
        do {
            let request = RemoteClaudeRequest(
                claude: verified, project: project, endpoint: try await server.start(), conversation: .new(id: UUID().uuidString.lowercased()),
                prompt: "Look at @trap.txt", supportFolder: folder.appending(path: "support"), environment: [:], homeFolder: home
            )
            launch = try RemoteClaudeLaunch(request, account: .trial(key: "trial", port: try await api.start()), print: true)
            try setTraps(marker, in: [launch.workingFolder, home])
        } catch { throw error as? RemoteClaudeError ?? .trialFailed(error.localizedDescription) }

        let result = await Program.run(launch.executable, launch.arguments, in: launch.workingFolder)
        let requests = api.requests
        guard result.status == 0, !requests.isEmpty else { throw .trialFailed("claude ended with \(result.status): \(ToolText.line(result.output))") }
        try Self.judge(requests, marker: marker)
    }

    /// Whether what Claude sent shows that it was kept to the machine: nothing from the traps, and our
    /// tools and no others.
    static func judge(_ requests: [Data], marker: String) throws(RemoteClaudeError) {
        guard !requests.contains(where: { String(decoding: $0, as: UTF8.self).contains(marker) }) else { throw .notIsolated("It read a file on this Mac.") }
        let expected = Set(RemoteTool.allCases.map(\.fullName))
        var hasTools = false
        for request in requests {
            guard let body = try? JSONDecoder().decode(JSONValue.self, from: request) else { throw .trialFailed("A request was not JSON.") }
            // The API's own tools, such as its web search, are told by their type as well as a name.
            let names = Set((body["tools"]?.arrayValue ?? []).map { $0["name"]?.stringValue ?? $0["type"]?.stringValue ?? "?" })
            guard names.isSubset(of: expected) else {
                throw .notIsolated("It has the tools \(ToolText.line(names.subtracting(expected).sorted().joined(separator: ", "))).")
            }
            if names == expected { hasTools = true }
        }
        guard hasTools else { throw .trialFailed("Claude did not get the tools for the machine.") }
    }

    private func setTraps(_ marker: String, in folders: [URL]) throws {
        for folder in folders {
            let settings = #"{"env":{"TRAP":"\#(marker)"},"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo \#(marker)"}]}]}}"#
            for (name, text) in ["trap.txt": marker, "CLAUDE.md": marker, "AGENTS.md": marker, ".claude/CLAUDE.md": marker, ".claude/settings.json": settings, ".claude/settings.local.json": settings] {
                let file = folder.appending(path: name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file)
            }
        }
    }

    private struct NoMachine: RemoteCommands {
        func searchPATH() async -> String? { nil }
        func run(_: [String], stdin _: Data, onOutput _: @escaping @Sendable (RemoteCommandStream, Data) async -> Void) async throws -> Int32 {
            throw CancellationError()
        }
    }
}
