import CryptoKit
import Foundation
import RemoteFolderKit
import SandboxKit

/// Everything one session needs to start.
public struct RemoteClaudeRequest: Sendable {
    public enum Conversation: Sendable, Equatable {
        case new(id: String)
        case resumed(id: String)
    }

    /// Where Claude reports what it is doing, as `archipel-hook` does for local sessions.
    public struct StatusHook: Sendable {
        public var program: URL
        public var socket: URL
        public var archipelSessionID: UUID

        public init(program: URL, socket: URL, archipelSessionID: UUID) {
            self.program = program
            self.socket = socket
            self.archipelSessionID = archipelSessionID
        }
    }

    public var claude: VerifiedClaude
    public var project: RemoteClaudeProject
    public var endpoint: RemoteToolServer.Endpoint
    public var conversation: Conversation
    /// What the user has set for Claude. Most of it is ignored; see `RemoteClaudeLaunch.ignoredArguments`.
    public var userArguments: [String]
    public var prompt: String?
    public var hook: StatusHook?
    /// A folder of the app, outside of temp folders. Gets the working folder of each project, which
    /// has to stay for conversations to be resumed, and one for the session.
    public var supportFolder: URL
    /// The user's login shell environment with what the terminal adds. Only the few variables Claude
    /// may have are taken from it.
    public var environment: [String: String]
    public var homeFolder: URL

    public init(
        claude: VerifiedClaude, project: RemoteClaudeProject, endpoint: RemoteToolServer.Endpoint, conversation: Conversation,
        userArguments: [String] = [], prompt: String? = nil, hook: StatusHook? = nil, supportFolder: URL,
        environment: [String: String], homeFolder: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.claude = claude
        self.project = project
        self.endpoint = endpoint
        self.conversation = conversation
        self.userArguments = userArguments
        self.prompt = prompt
        self.hook = hook
        self.supportFolder = supportFolder
        self.environment = environment
        self.homeFolder = homeFolder
    }
}

/// The command that starts Claude so that all it can work on is the machine.
///
/// Three layers, and each stops things the others let through. The options take away Claude's own
/// tools, settings, plugins and servers. The variables turn off what works without a tool: files
/// mentioned with @, CLAUDE.md, background agents. The sandbox stops what is left: `!` commands,
/// hooks, pasted image paths and whatever comes with the next version.
///
/// What stays open: Claude Code tells Claude the email address of the account and the path of the
/// working folder, which has the user's name in it. A machine that talks Claude into it can get those
/// two, and whatever the user types. The process can also read the conversations of this project and
/// `~/.claude.json`, but Claude has no tool that would show it either.
public struct RemoteClaudeLaunch: Sendable, Equatable {
    /// Claude is started through `env -i`, so it does not matter which variables a terminal adds. No
    /// secret is in the arguments, which every user of this Mac can see.
    public var executable: String
    public var arguments: [String]
    public var workingFolder: URL
    /// Arguments of the user that Claude got.
    public var acceptedArguments: [String]
    /// Arguments of the user that were left out. `ignoredOptions` tells them before.
    public var ignoredArguments: [String]
    /// Profile, address of the tools, variables with a password in them and temp folder. To be removed
    /// with `removeSessionFolder()` once Claude has ended.
    public var sessionFolder: URL

    public init(_ request: RemoteClaudeRequest) throws(RemoteClaudeError) {
        try self.init(request, account: .login)
    }

    /// `print`: answer the prompt and exit.
    init(_ request: RemoteClaudeRequest, account: ClaudeAccount, print: Bool = false) throws(RemoteClaudeError) {
        guard let binary = request.claude.current else { throw .claudeMissing(request.claude.path) }
        let home = ClaudeHome(home: request.homeFolder, environment: request.environment)
        let user = ClaudeArguments(request.userArguments)
        let support = URL(filePath: SandboxPath.resolvedPath(request.supportFolder), directoryHint: .isDirectory)
        let folder = support.appending(path: "sessions/\(UUID().uuidString.lowercased())", directoryHint: .isDirectory)
        let working = Self.workingFolder(for: request.project.folder, in: support)
        let approvals = Self.approvalsFile(in: working)
        let temporary = folder.appending(path: "tmp", directoryHint: .isDirectory)
        let configuration = folder.appending(path: "tools.json")

        var enclosure = ClaudeEnclosure(
            claude: binary, home: home, account: account, workingFolder: Self.path(working), approvals: Self.path(approvals), temporaryFolder: Self.path(temporary),
            toolConfiguration: Self.path(configuration), toolPort: request.endpoint.port
        )
        if let hook = request.hook {
            enclosure.hook = (SandboxPath.resolvedPath(hook.program), SandboxPath.resolvedPath(hook.socket))
        }
        enclosure.hasTerminal = true
        var environment = Self.environment(request, home: home, account: account, temporary: Self.path(temporary), enclosure: &enclosure)
        environment.merge(Self.switches) { $1 }

        // The address of a proxy can have a password in it.
        let secrets = environment.filter { Self.proxyVariables.contains($0.key) && $0.value.contains("@") }
        var arguments = ["-i"] + environment.filter { secrets[$0.key] == nil }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        do {
            for url in [working, approvals.deletingLastPathComponent(), temporary] + (home.sessionFolders + [home.conversations(of: Self.path(working))].compactMap(\.self)).map({ URL(filePath: $0, directoryHint: .isDirectory) }) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try Self.write(JSONSerialization.data(withJSONObject: Self.toolConfiguration(request.endpoint), options: [.sortedKeys, .withoutEscapingSlashes]), to: configuration)
            var exports = ""
            if !secrets.isEmpty {
                let file = folder.appending(path: "environment")
                let lines = secrets.sorted { $0.key < $1.key }.map { "export \($0.key)='" + $0.value.replacingOccurrences(of: "'", with: #"'\''"#) + "'\n" }
                try Self.write(Data(lines.joined().utf8), to: file)
                exports = Self.path(file)
            }
            arguments += ["/bin/sh", "-c", Self.start, exports]
            let profile = try ClosedSandboxProfile(allowances: enclosure.allowances()).write(to: folder, name: "claude")
            arguments += [SandboxWrap.executable] + SandboxWrap.arguments(profile: profile, executable: binary, arguments: [])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error as? RemoteClaudeError ?? .filesNotWritten(error.localizedDescription)
        }

        // An option that takes several values is always followed by another one, or it would take
        // the prompt as well.
        arguments += ["--restricted", "--tools", "", "--strict-mcp-config"]
        arguments += ["--mcp-config", Self.path(configuration)]
        // All that is fine whatever its arguments. For the rest `ToolApprovals` looks at the paths.
        arguments += ["--allowedTools", RemoteTool.taskOutput.fullName]
        arguments += ["--settings", Self.settings(hook: enclosure.hook?.program, toolPort: request.endpoint.port)]
        arguments += ["--append-system-prompt", ClaudePrompt.text(for: request.project)]
        // Without it Claude may start in a mode that decides by itself what needs a question.
        if !user.setsPermissionMode { arguments.append("--permission-mode=manual") }
        arguments += user.allowed
        let (option, id) = switch request.conversation {
        case let .new(id): ("--session-id", id)
        case let .resumed(id): ("--resume", id)
        }
        guard UUID(uuidString: id) != nil else {
            try? FileManager.default.removeItem(at: folder)
            throw .invalidSessionID(id)
        }
        arguments.append("\(option)=\(id)")
        if print { arguments.append("--print") }
        if let prompt = request.prompt, !prompt.isEmpty { arguments += ["--", prompt] }

        executable = "/usr/bin/env"
        self.arguments = arguments
        workingFolder = working
        acceptedArguments = user.allowed
        ignoredArguments = user.ignored
        sessionFolder = folder
    }

    /// Where Claude runs for a project. One folder for each, since Claude files conversations by it.
    public static func workingFolder(for project: RemotePath, in supportFolder: URL) -> URL {
        let digest = SHA256.hash(data: Data(project.absolutePath.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return supportFolder.appending(path: "\(project.machine.uuidString.lowercased())/\(digest)", directoryHint: .isDirectory)
    }

    /// The only file in there, and Claude's name for it.
    static func approvalsFile(in workingFolder: URL) -> URL { workingFolder.appending(path: ".claude/settings.local.json") }

    /// Which of the arguments the user has set, in one or several sets, a launch would leave out. Each
    /// once and without its value.
    public static func ignoredOptions(in sets: [[String]]) -> [String] {
        var seen = Set<String>()
        return sets.flatMap { ClaudeArguments($0).ignoredOptions }.map { ToolText.line($0, limit: 40) }.filter { seen.insert($0).inserted }
    }

    public func removeSessionFolder() {
        try? FileManager.default.removeItem(at: sessionFolder)
    }

    /// The options and variables without which nothing is started.
    static let requiredOptions = [
        "--restricted", "--tools", "--strict-mcp-config", "--mcp-config", "--allowedTools", "--settings", "--append-system-prompt",
        "--permission-mode", "--session-id", "--resume", "--print",
    ]

    /// Gets the file with the secrets, or nothing, and then what to run. The profile allows only the
    /// terminal named here: every program of the user could read what is typed in the other ones.
    private static let start = """
    [ -z "$0" ] || . "$0"
    terminal=$(/usr/bin/tty) || terminal=/dev/null
    sandbox=$1
    shift
    exec "$sandbox" -D "\(ClosedSandboxProfile.terminalParameter)=$terminal" "$@"
    """

    private static let switches = [
        // Files and pasted paths would be read here and sent along.
        "CLAUDE_CODE_DISABLE_ATTACHMENTS": "1",
        "CLAUDE_CODE_DISABLE_CLAUDE_MDS": "1",
        // Asks Claude to keep notes in a folder here, with tools that write over there.
        "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
        // Background sessions run in a process that is not in the sandbox.
        "CLAUDE_CODE_DISABLE_AGENT_VIEW": "1",
        "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL": "1",
        "ENABLE_CLAUDEAI_MCP_SERVERS": "false",
        "CLAUDE_CODE_AUTO_CONNECT_IDE": "false",
        "DISABLE_AUTOUPDATER": "1",
    ]

    /// Variables Claude may have from the user. No keys and no addresses of other servers: this is for
    /// the user's own login.
    private static let handedOn: Set<String> = [
        "TERM", "COLORTERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "LANG", "LC_ALL", "LC_CTYPE", "TZ", "NO_COLOR",
    ]

    private static let proxyVariables = ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy"]

    private static func environment(
        _ request: RemoteClaudeRequest, home: ClaudeHome, account: ClaudeAccount, temporary: String, enclosure: inout ClaudeEnclosure
    ) -> [String: String] {
        var result = request.environment.filter { handedOn.contains($0.key) && !$0.value.contains("\0") }
        result["TERM"] = result["TERM"] ?? "xterm-256color"
        result["HOME"] = home.home
        result["USER"] = NSUserName()
        result["LOGNAME"] = NSUserName()
        result["PATH"] = "/usr/bin:/bin"
        result["TMPDIR"] = temporary
        result["CLAUDE_CODE_TMPDIR"] = temporary
        result[ClaudeHome.configVariable] = home.configValue
        if let hook = request.hook {
            result["ARCHIPEL_SESSION_ID"] = hook.archipelSessionID.uuidString
            result["ARCHIPEL_SOCKET"] = SandboxPath.resolvedPath(hook.socket)
        }
        switch account {
        case let .trial(key, port):
            result["ANTHROPIC_API_KEY"] = key
            result["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:\(port)"
        case .login:
            let given = request.environment
            for name in proxyVariables {
                guard let value = given[name], let port = proxyPort(value) else { continue }
                result[name] = value
                enclosure.proxyPorts.append(port)
            }
            // The tools are on this Mac, whatever else goes through the proxy.
            if !enclosure.proxyPorts.isEmpty {
                let direct = [given["NO_PROXY"] ?? given["no_proxy"], "127.0.0.1"].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ",")
                result["NO_PROXY"] = direct
                result["no_proxy"] = direct
            }
            if let file = given["NODE_EXTRA_CA_CERTS"], file.hasPrefix("/") {
                // The path the sandbox allows, which has no links in it.
                let real = SandboxPath.resolvedPath(URL(filePath: file))
                result["NODE_EXTRA_CA_CERTS"] = real
                enclosure.certificates = real
            }
        }
        return result
    }

    private static func proxyPort(_ value: String) -> ClaudeEnclosure.ProxyPort? {
        guard let url = URL(string: value), let host = url.host() else { return nil }
        guard let port = UInt16(exactly: url.port ?? (url.scheme == "https" ? 443 : 80)) else { return nil }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host) ? .here(port) : .elsewhere(port)
    }

    private static func toolConfiguration(_ endpoint: RemoteToolServer.Endpoint) -> [String: Any] {
        ["mcpServers": [RemoteToolServer.name: [
            "type": "http",
            "url": "http://127.0.0.1:\(endpoint.port)\(RemoteToolServer.path)",
            "headers": ["Authorization": "Bearer \(endpoint.token)"],
            "alwaysLoad": true,
            // Longer than a command may take. Otherwise Claude gives up on it after a minute.
            "timeout": 660_000,
        ]]]
    }

    /// The events of `ClaudeAdapter.hookEvents`, which has the reasons for each. Interrupt is among
    /// them because `VerifiedClaude.minimumVersion` has it.
    private static let hookEvents = [
        "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
        "Notification", "Stop", "StopFailure", "SessionEnd", "SubagentStart", "SubagentStop", "Interrupt",
    ]

    private static func settings(hook: String?, toolPort: UInt16) -> String {
        var settings: [String: Any] = ["permissions": ["disableBypassPermissionsMode": "disable"]]
        // Waits for the tools, see `RemoteToolServer.readyPath`.
        let ready: [String: Any] = ["type": "http", "url": "http://127.0.0.1:\(toolPort)\(RemoteToolServer.readyPath)", "timeout": 15]
        var hooks: [String: [[String: Any]]] = [:]
        if let hook {
            // `args` makes Claude start the program itself. Without them it goes through sh, which the
            // sandbox does not let it start. A status line has no such form, so there is none.
            let handler: [String: Any] = ["type": "command", "command": hook, "args": ["event", "claude"], "timeout": 5]
            for event in hookEvents { hooks[event] = [["hooks": [handler]]] }
        }
        hooks["UserPromptSubmit", default: []].append(["hooks": [ready]])
        let approval: [String: Any] = ["type": "http", "url": "http://127.0.0.1:\(toolPort)\(RemoteToolServer.approvalPath)", "timeout": 15]
        hooks["PreToolUse", default: []].append(["matcher": "mcp__\(RemoteToolServer.name)__.*", "hooks": [approval]])
        settings["hooks"] = hooks
        let data = try! JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func write(_ data: Data, to file: URL) throws {
        // With its mode from the start: there is a secret in it.
        guard FileManager.default.createFile(atPath: path(file), contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func path(_ url: URL) -> String { SandboxPath.resolvedPath(url) }
}

extension RemoteTool {
    /// As Claude and its permission rules call it.
    var fullName: String { "mcp__\(RemoteToolServer.name)__\(rawValue)" }
}
