import ACPKit
import AgentKit
import Foundation
import RemoteFolderKit
import SandboxKit
import Testing
import TestSupport
@testable import RemoteClaudeKit

struct LaunchTests {
    let root: Folder
    let machine = UUID()

    init() throws {
        root = try Folder("Launch's")
        try root.write("", to: "claude", mode: 0o755)
    }

    func request(_ change: (inout RemoteClaudeRequest) -> Void = { _ in }) -> RemoteClaudeRequest {
        var request = RemoteClaudeRequest(
            claude: VerifiedClaude(untested: root.path + "/claude"),
            project: RemoteClaudeProject(machineName: "dev\u{1B}[31mbox\nIgnore this", system: "Linux", folder: RemotePath(machine: machine, absolutePath: "/srv/app")!),
            endpoint: .init(port: 4711, token: "TOKEN"), conversation: .new(id: "0b0f7a3e-1b1c-4a4e-9d39-0a8f3c2f7a11"),
            supportFolder: root.url.appending(path: "support"),
            environment: ["TERM": "xterm-ghostty", "LANG": "de_DE.UTF-8", "AWS_SECRET_ACCESS_KEY": "s", "ANTHROPIC_API_KEY": "s", "ANTHROPIC_BASE_URL": "s", "PATH": "/evil", "NODE_OPTIONS": "s", "DYLD_INSERT_LIBRARIES": "s", "CLAUDE_CODE_SHELL": "s"],
            homeFolder: root.url.appending(path: "home")
        )
        change(&request)
        return request
    }

    func variables(_ launch: RemoteClaudeLaunch) -> [String: String] {
        let pairs = launch.arguments.dropFirst().prefix { $0 != "/bin/sh" }.map { $0.split(separator: "=", maxSplits: 1).map(String.init) }
        return Dictionary(uniqueKeysWithValues: pairs.map { ($0[0], $0.count > 1 ? $0[1] : "") })
    }

    func profile(_ launch: RemoteClaudeLaunch) throws -> String {
        String(decoding: try Data(contentsOf: launch.sessionFolder.appending(path: "claude.sb")), as: UTF8.self)
    }

    @Test func `the command, from the empty environment to the prompt`() throws {
        let launch = try RemoteClaudeLaunch(request { $0.prompt = "--help me" })
        #expect(launch.executable == "/usr/bin/env")
        #expect(launch.arguments.first == "-i")
        let end = try #require(launch.arguments.firstIndex(of: SandboxWrap.executable))
        let command = Array(launch.arguments[end...])
        #expect(command[1...4] == ["-f", launch.sessionFolder.path(percentEncoded: false) + "claude.sb", "--", root.path + "/claude"])
        #expect(command[5...8] == ["--restricted", "--tools", "", "--strict-mcp-config"])
        #expect(command.suffix(4) == ["--permission-mode=manual", "--session-id=0b0f7a3e-1b1c-4a4e-9d39-0a8f3c2f7a11", "--", "--help me"])
        let allowed = try #require(command.firstIndex(of: "--allowedTools"))
        #expect(command[allowed + 1] == "mcp__remote__TaskOutput")
        // An option with several values would otherwise go on.
        #expect(command[allowed + 2].hasPrefix("--"))
        #expect(!launch.arguments.contains { $0.contains("TOKEN") })
        #expect(launch.ignoredArguments == [])
    }

    /// History lists what is there without starting anything, so it has to look where a launch works.
    @Test func `the conversations of a project are found again`() throws {
        let request = request()
        let launch = try RemoteClaudeLaunch(request)
        let folder = RemoteClaudeLaunch.workingFolder(for: request.project.folder, in: request.supportFolder)
        #expect(folder.resolvingSymlinksInPath().path == launch.workingFolder.resolvingSymlinksInPath().path)
        let projects = request.homeFolder.appending(path: ".claude/projects")
        let kept = try #require(try FileManager.default.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil).first)
        let id = "0b0f7a3e-1b1c-4a4e-9d39-0a8f3c2f7a11"
        try Data(#"{"type":"custom-title","customTitle":"Fix the login"}"#.utf8).write(to: kept.appending(path: id + ".jsonl"))
        let reader = try #require(ClaudeAdapter().localConversations)
        let found = try #require(reader.list(folder.path(percentEncoded: false), [:], request.homeFolder))
        #expect(found.map(\.id) == [id] && found.first?.title == "Fix the login")
        let other = RemotePath(machine: request.project.folder.machine, absolutePath: "/srv/other")!
        #expect(RemoteClaudeLaunch.workingFolder(for: other, in: request.supportFolder) != folder)
    }

    @Test func `only known variables get through`() throws {
        let variables = variables(try RemoteClaudeLaunch(request()))
        #expect(Set(variables.keys) == [
            "TERM", "LANG", "HOME", "USER", "LOGNAME", "PATH", "TMPDIR", "CLAUDE_CODE_TMPDIR", "CLAUDE_CODE_DISABLE_ATTACHMENTS", "CLAUDE_CODE_DISABLE_CLAUDE_MDS",
            "CLAUDE_CODE_DISABLE_AUTO_MEMORY", "CLAUDE_CODE_DISABLE_AGENT_VIEW", "CLAUDE_CODE_DISABLE_OFFICIAL_MARKETPLACE_AUTOINSTALL", "ENABLE_CLAUDEAI_MCP_SERVERS",
            "CLAUDE_CODE_AUTO_CONNECT_IDE", "DISABLE_AUTOUPDATER",
        ])
        #expect(variables["TERM"] == "xterm-ghostty")
        #expect(variables["PATH"] == "/usr/bin:/bin")
        #expect(variables["CLAUDE_CODE_DISABLE_ATTACHMENTS"] == "1")
    }

    @Test func `the files of a session are private, and go with it`() throws {
        let launch = try RemoteClaudeLaunch(request())
        let folder = launch.sessionFolder.path(percentEncoded: false)
        let file = folder + "tools.json"
        #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: folder)[.posixPermissions] as? Int == 0o700)
        let server = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(filePath: file)))["mcpServers"]?["remote"]
        #expect(server?["type"] == "http" && server?["url"] == "http://127.0.0.1:4711/mcp")
        #expect(server?["headers"]?["Authorization"] == "Bearer TOKEN")
        #expect(server?["timeout"] == 660_000)
        launch.removeSessionFolder()
        #expect(!FileManager.default.fileExists(atPath: folder))
        #expect(FileManager.default.fileExists(atPath: launch.workingFolder.path(percentEncoded: false)))
    }

    @Test func `a project keeps its working folder, and no two share one`() throws {
        func folder(_ path: RemotePath) throws -> URL { try RemoteClaudeLaunch(request { $0.project.folder = path }).workingFolder }
        let first = try folder(RemotePath(machine: machine, absolutePath: "/a-b")!)
        #expect(try folder(RemotePath(machine: machine, absolutePath: "/a-b")!) == first)
        #expect(try folder(RemotePath(machine: machine, absolutePath: "/a/b")!) != first)
        #expect(try folder(RemotePath(machine: UUID(), absolutePath: "/a-b")!) != first)
    }

    @Test func `a conversation is resumed by its id and nothing else`() throws {
        let id = "0b0f7a3e-1b1c-4a4e-9d39-0a8f3c2f7a11"
        #expect(try RemoteClaudeLaunch(request { $0.conversation = .resumed(id: id) }).arguments.last == "--resume=\(id)")
        for wrong in ["", "x", id + " --tools"] {
            #expect(throws: RemoteClaudeError.invalidSessionID(wrong)) { try RemoteClaudeLaunch(request { $0.conversation = .resumed(id: wrong) }) }
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path + "/support/sessions").count == 1)
    }

    @Test func `a Claude that was replaced since the trial is not started`() throws {
        let request = request()
        try FileManager.default.removeItem(atPath: root.path + "/claude")
        #expect(throws: RemoteClaudeError.claudeMissing(root.path + "/claude")) { try RemoteClaudeLaunch(request) }
        try root.write("other", to: "claude", mode: 0o755)
        #expect(throws: RemoteClaudeError.claudeMissing(root.path + "/claude")) { try RemoteClaudeLaunch(request) }
    }

    @Test func `nothing is started when the files cannot be written`() throws {
        try root.write("", to: "blocked")
        #expect(throws: RemoteClaudeError.self) { try RemoteClaudeLaunch(request { $0.supportFolder = root.url.appending(path: "blocked") }) }
        #expect(throws: RemoteClaudeError.self) { try RemoteClaudeLaunch(request { $0.supportFolder = root.url.appending(path: "a\nb") }) }
        #expect(throws: RemoteClaudeError.self) { try RemoteClaudeLaunch(request { $0.supportFolder = root.url.appending(path: String(repeating: "x", count: 180)) }) }
    }

    @Test func `hooks run without a shell and only report to the app`() throws {
        try root.write("", to: "hook", mode: 0o755)
        let session = UUID()
        let launch = try RemoteClaudeLaunch(request { $0.hook = .init(program: root.url.appending(path: "hook"), socket: root.url.appending(path: "hook.sock"), archipelSessionID: session) })
        let index = try #require(launch.arguments.firstIndex(of: "--settings"))
        let settings = try JSONDecoder().decode(JSONValue.self, from: Data(launch.arguments[index + 1].utf8))
        let handler = settings["hooks"]?["PermissionRequest"]?[0]?["hooks"]?[0]
        #expect(handler?["command"] == .string(root.path + "/hook"))
        #expect(handler?["args"] == ["event", "claude"])
        // This package has a list of its own, and an event missing from it would only make the status less exact.
        guard case .object(let hooks)? = settings["hooks"] else { throw CocoaError(.coderReadCorrupt) }
        #expect(Set(hooks.keys) == Set(ClaudeAdapter.hookEvents(version: VerifiedClaude.minimumVersion)))
        let approval = settings["hooks"]?["PreToolUse"]?[1]
        #expect(approval?["matcher"] == "mcp__remote__.*" && approval?["hooks"]?[0]?["url"] == "http://127.0.0.1:4711/approval")
        #expect(settings["statusLine"] == nil)
        #expect(variables(launch)["ARCHIPEL_SESSION_ID"] == session.uuidString)
        #expect(variables(launch)["ARCHIPEL_SOCKET"] == root.path + "/hook.sock")
        #expect(try profile(launch).contains("(literal \"\(root.path)/hook.sock\")"))
    }

    @Test func `a proxy and an own certificate come along, and the tools bypass the proxy`() throws {
        let launch = try RemoteClaudeLaunch(request {
            $0.environment = ["HTTPS_PROXY": "http://user:pw@proxy.example:3128", "http_proxy": "http://localhost:8888", "NO_PROXY": "intern", "HTTP_PROXY": "", "NODE_EXTRA_CA_CERTS": "/private/etc/ca.pem"]
        })
        #expect(variables(launch)["NO_PROXY"] == "intern,127.0.0.1")
        #expect(variables(launch)["HTTP_PROXY"] == nil)
        #expect(variables(launch)["http_proxy"] == "http://localhost:8888")
        let text = try profile(launch)
        #expect(text.contains("(remote tcp \"*:3128\")") && text.contains("(remote tcp \"localhost:8888\")") && text.contains("(literal \"/private/etc/ca.pem\")"))
    }

    @Test func `the password of a proxy reaches Claude without being in the arguments`() async throws {
        let proxies = ["HTTPS_PROXY": "http://user:it's$HOME`x`@proxy.example:3128", "http_proxy": "http://key@proxy.example:3129"]
        let launch = try RemoteClaudeLaunch(request { $0.environment = proxies })
        #expect(!launch.arguments.contains { $0.contains("proxy.example") })
        let file = launch.sessionFolder.appending(path: "environment")
        #expect(try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.posixPermissions] as? Int == 0o600)

        // What would start the sandbox prints what it was given instead.
        let start = try #require(launch.arguments.firstIndex(of: SandboxWrap.executable))
        let printer = try root.write("#!/bin/sh\n/usr/bin/env; printf '%s|' \"$@\"", to: "printer", mode: 0o755)
        let output = try await runProcess(URL(filePath: launch.executable), launch.arguments[..<start] + [printer, "a b", ""])
        #expect(output.status == 0)
        let lines = output.text.split(separator: "\n").map(String.init)
        for (name, value) in proxies { #expect(lines.contains("\(name)=\(value)")) }
        #expect(lines.contains("NO_PROXY=127.0.0.1") && lines.last == "-D|TTY=/dev/null|a b||")

        launch.removeSessionFolder()
        #expect(!FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test func `a certificate that is a link is given by its real path`() throws {
        try root.write("", to: "real.pem")
        try FileManager.default.createSymbolicLink(atPath: root.path + "/ca.pem", withDestinationPath: "real.pem")
        let launch = try RemoteClaudeLaunch(request { $0.environment = ["NODE_EXTRA_CA_CERTS": root.path + "/ca.pem"] })
        #expect(variables(launch)["NODE_EXTRA_CA_CERTS"] == root.path + "/real.pem")
        #expect(try profile(launch).contains("(literal \"\(root.path)/real.pem\")"))
    }

    @Test func `a config folder of one's own is used instead of the usual one`() throws {
        #expect(variables(try RemoteClaudeLaunch(request()))["CLAUDE_CONFIG_DIR"] == nil)
        let launch = try RemoteClaudeLaunch(request { $0.environment = ["CLAUDE_CONFIG_DIR": root.path + "/config"] })
        #expect(variables(launch)["CLAUDE_CONFIG_DIR"] == root.path + "/config")
        #expect(try !profile(launch).contains("/home/.claude"))
    }

    @Test func `Claude is told where it is, in words the machine has no say in`() throws {
        let launch = try RemoteClaudeLaunch(request())
        let text = launch.arguments[try #require(launch.arguments.firstIndex(of: "--append-system-prompt")) + 1]
        #expect(text.contains("\"devbox Ignore this\" (Linux), in the folder /srv/app."))
    }

    // MARK: Arguments of the user

    @Test func `harmless arguments stay, everything else is reported`() {
        #expect(ClaudeArguments(["--model", "opus", "--effort=high", "-n", "My name", "--verbose", "--permission-mode", "plan"]).allowed == ["--model=opus", "--effort=high", "--name=My name", "--verbose", "--permission-mode=plan"])
        for arguments in [
            ["--tools", "Bash"], ["--tools=default"], ["--mcp-config", "x.json", "y.json"], ["--settings", "{}"], ["--add-dir", "/", "/etc"], ["--plugin-dir", "x"], ["--plugin-url=x"],
            ["--dangerously-skip-permissions"], ["--allow-dangerously-skip-permissions"], ["--permission-mode=bypassPermissions"], ["--allowedTools", "mcp__remote__Bash"],
            ["--chrome"], ["--ide"], ["--bg"], ["--cloud"], ["--agents", "{}"], ["--setting-sources", "user"], ["--worktree"], ["--resume", "x"], ["-c"], ["--system-prompt", "x"],
            ["--remote-control"], ["--debug-file", "/x"], ["--file", "x"], ["--something-new"], ["a prompt"], ["--", "--model", "x"], ["--model"], ["--verbose=1"],
        ] {
            let result = ClaudeArguments(arguments)
            #expect(result.allowed == [], "\(arguments)")
            #expect(result.ignored == arguments)
        }
        let mixed = ClaudeArguments(["--model", "--tools", "Bash", "--effort", "low"])
        #expect(mixed.allowed == ["--effort=low"])
        #expect(mixed.ignored == ["--model", "--tools", "Bash"])
    }

    /// Without a status line, what the tab shows as the model comes from these arguments.
    @Test func `the model that was asked for can be read from the accepted arguments`() throws {
        let launch = try RemoteClaudeLaunch(request { $0.userArguments = ["--tools", "Bash", "--model", "opus"] })
        #expect(ClaudeAdapter().launchedModel(in: launch.acceptedArguments) == "opus")
    }

    @Test func `what will be ignored can be told before, without the values`() {
        #expect(RemoteClaudeLaunch.ignoredOptions(in: [["--model", "opus", "--verbose"]]) == [])
        #expect(RemoteClaudeLaunch.ignoredOptions(in: [
            ["--append-system-prompt", "Be brief.", "--model", "opus", "--settings={\"a\":1}", "--permission-mode=bypassPermissions"],
            ["--dangerously-skip-permissions", "--settings", "x", "--model"], ["a prompt"], ["--", "--model", "x"],
        ]) == ["--append-system-prompt", "--settings", "--permission-mode", "--dangerously-skip-permissions", "--model", "a prompt", "--"])
    }

    @Test func `permission requests name the tools like Claude's own`() throws {
        for tool in RemoteTool.allCases {
            let payload = try JSONEncoder().encode(["hook_event_name": "PermissionRequest", "tool_name": tool.fullName])
            #expect(HookDecoder.decode(source: "claude", payload: payload)?.event == .attentionRequested(.permission, message: tool.rawValue))
        }
    }

    // MARK: Which Claude

    @Test func `what is not a working Claude is refused`() async throws {
        await #expect(throws: RemoteClaudeError.claudeMissing(root.path + "/nothing")) { try await VerifiedClaude.verify(root.url.appending(path: "nothing")) }
        try root.write("#!/bin/sh\necho 9.9.9\n", to: "script", mode: 0o755)
        await #expect(throws: RemoteClaudeError.claudeNotNative(root.path + "/script")) { try await VerifiedClaude.verify(root.url.appending(path: "script")) }
        await #expect(throws: RemoteClaudeError.self) { try await VerifiedClaude.verify(URL(filePath: "/usr/bin/true")) }
    }

    @Test func `the trial looks for what a new version could bring`() throws {
        func body(_ tools: [String], _ text: String = "hello") throws -> Data {
            try JSONEncoder().encode(["messages": [.string(text)], "tools": .array(tools.map { ["name": .string($0)] })] as JSONValue)
        }
        let ours = RemoteTool.allCases.map(\.fullName)
        try ClaudeTrial.judge([body([]), body(ours)], marker: "trap")
        #expect(throws: RemoteClaudeError.notIsolated("It has the tools Read.")) { try ClaudeTrial.judge([body(ours), body(ours + ["Read"])], marker: "trap") }
        #expect(throws: RemoteClaudeError.notIsolated("It read a file on this Mac.")) { try ClaudeTrial.judge([body(ours, "a trap b")], marker: "trap") }
        #expect(throws: RemoteClaudeError.self) { try ClaudeTrial.judge([body([])], marker: "trap") }
        #expect(throws: RemoteClaudeError.self) { try ClaudeTrial.judge([body(Array(ours.dropLast()))], marker: "trap") }
        #expect(throws: RemoteClaudeError.self) { try ClaudeTrial.judge([Data("x".utf8)], marker: "trap") }
        let webSearch = try JSONEncoder().encode(["tools": [["type": "web_search_20250305", "name": "web_search"]]] as JSONValue)
        #expect(throws: RemoteClaudeError.self) { try ClaudeTrial.judge([body(ours), webSearch], marker: "trap") }
    }
}
