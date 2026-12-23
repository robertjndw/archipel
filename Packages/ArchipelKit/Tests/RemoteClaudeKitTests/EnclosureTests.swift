import Foundation
import SandboxKit
import Testing
import TestSupport
@testable import RemoteClaudeKit

/// The sandbox by itself, with simple programs in the place of Claude: what it holds when nothing
/// else does.
@Suite(.enabled("sandbox-exec cannot apply a profile here") { await RealClaude.canSandbox.value })
struct EnclosureTests {
    let root: Folder
    let hooks: HookListener

    init() throws {
        root = try Folder("Enclosure")
        hooks = try HookListener()
        for name in ["work", "tmp", "home/.claude/sessions", "home/.claude/session-env"] {
            try FileManager.default.createDirectory(atPath: root.path + "/" + name, withIntermediateDirectories: true)
        }
        for name in [
            own + "/a.jsonl", "home/.claude/projects/-other/b.jsonl", "home/.claude/settings.json", "home/.claude/history.jsonl", "home/.claude/CLAUDE.md",
            "home/.claude.json", "home/.claude.jsonx", "home/.ssh/id", "home/project/file", "home/Library/Keychains/login.keychain-db", "tools.json", "work/file",
        ] { try root.write("content", to: name) }
    }

    private var own: String { "home/.claude/projects/" + (root.path + "/work").map { $0.isASCII && ($0.isLetter || $0.isNumber) ? String($0) : "-" }.joined() }

    func run(_ program: String, _ arguments: String..., account: ClaudeAccount = .trial(key: "", port: 1), toolPort: UInt16 = 1) async throws -> ProcessOutput {
        let enclosure = ClaudeEnclosure(
            claude: program, home: ClaudeHome(home: root.url.appending(path: "home"), environment: [:]), account: account, workingFolder: root.path + "/work",
            temporaryFolder: root.path + "/tmp", toolConfiguration: root.path + "/tools.json", toolPort: toolPort, hook: ("/usr/bin/nc", hooks.path)
        )
        let profile = try ClosedSandboxProfile(allowances: enclosure.allowances()).write(to: root.url, name: UUID().uuidString)
        return try await runProcess(URL(filePath: SandboxWrap.executable), SandboxWrap.arguments(profile: profile, executable: program, arguments: arguments), in: root.url.appending(path: "work"))
    }

    @Test func `only what Claude needs can be read`() async throws {
        for name in [own + "/a.jsonl", "home/.claude.json", "tools.json", "work/file"] {
            #expect(try await run("/bin/cat", root.path + "/" + name).text == "content", "\(name)")
        }
        for name in [
            "home/.claude/projects/-other/b.jsonl", "home/.claude/settings.json", "home/.claude/history.jsonl", "home/.claude/CLAUDE.md", "home/.claude.jsonx",
            "home/.ssh/id", "home/project/file", "home/Library/Keychains/login.keychain-db",
        ] {
            let output = try await run("/bin/cat", root.path + "/" + name)
            #expect(output.status != 0 && output.text == "", "\(name)")
        }
        #expect(try await run("/bin/ls", root.path + "/home").status != 0)
        #expect(try await run("/bin/ls", root.path + "/home/.claude/projects").status != 0)
        #expect(try await run("/bin/cat", root.path + "/home/project/file", account: .login).status != 0)
        // A way around by a link in a folder it can write to.
        try FileManager.default.createSymbolicLink(atPath: root.path + "/tmp/link", withDestinationPath: root.path + "/home/.ssh/id")
        #expect(try await run("/bin/cat", root.path + "/tmp/link").status != 0)
    }

    @Test func `only what Claude keeps can be written`() async throws {
        for name in [own + "/new", "tmp/new", "home/.claude/sessions/new", "home/.claude.json", "home/.claude.json.tmp.1.ab", "home/.claude/.credentials.json", "home/.claude/.oauth_refresh.lock"] {
            #expect(try await run("/usr/bin/touch", root.path + "/" + name).status == 0, "\(name)")
        }
        for name in [
            "work/new", "work/.claude", "home/new", "home/.claude/settings.json", "home/.claude/new", "home/.claude/projects/-other/new", "tools.json", "claude.sb", "home/.zshrc",
            "home/Library/Keychains/login.keychain-db",
        ] { #expect(try await run("/usr/bin/touch", root.path + "/" + name).status != 0, "\(name)") }
        #expect(try await run("/usr/bin/touch", root.path + "/home/Library/Keychains/login.keychain-db", account: .login).status == 0)
        #expect(try await run("/usr/bin/touch", root.path + "/home/Library/Keychains/other.keychain-db", account: .login).status != 0)
    }

    @Test func `no other program can be started`() async throws {
        for program in ["/bin/sh", "/bin/zsh", "/usr/bin/open", "/usr/bin/osascript", "/usr/bin/ssh", "/usr/bin/security"] {
            #expect(try await run("/usr/bin/env", program).status == 126, "\(program)")
        }
        #expect(try await run("/usr/bin/env", "/bin/sh", "-c", "true", account: .login).status == 126)
    }

    @Test func `on this Mac only the tools and the hook socket can be reached`() async throws {
        let servers = [LoopbackServer(check: { _, _ in .known }, handler: { _, _, _ in HTTPReply(status: 200, body: Data("tools".utf8)) }), LoopbackServer(check: { _, _ in .known }, handler: { _, _, _ in HTTPReply(status: 200, body: Data("other".utf8)) })]
        let tools = try await servers[0].start(), other = try await servers[1].start()
        defer { servers.forEach { $0.stop() } }
        for account in [ClaudeAccount.login, .trial(key: "", port: 1)] {
            #expect(try await run("/usr/bin/curl", "-s", "http://127.0.0.1:\(tools)/", account: account, toolPort: tools).text == "tools")
            #expect(try await run("/usr/bin/curl", "-s", "http://127.0.0.1:\(other)/", account: account, toolPort: tools).status == 7)
        }
        let control = try HookListener()
        #expect(try await run("/usr/bin/nc", "-U", hooks.path).status == 0)
        #expect(try await run("/usr/bin/nc", "-U", control.path).status != 0)
        withExtendedLifetime(control) {}
    }
}
