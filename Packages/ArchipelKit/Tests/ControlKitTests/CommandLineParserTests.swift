import ControlKit
import Foundation
import Testing

private let cwd = "/work/repo/sub"

private func context(
    files: [String: PathKind] = [:],
    stdin: String = "",
    stdinFails: Bool = false
) -> CommandContext {
    CommandContext(
        workingDirectory: cwd,
        homeDirectory: "/Users/me",
        readStandardInput: {
            if stdinFails { throw UsageError("stdin is a terminal") }
            return stdin
        },
        pathKind: { files[$0] ?? .missing }
    )
}

private func parse(_ arguments: [String], _ context: CommandContext = context()) throws -> ParsedCommand {
    try CommandLineParser.parse(arguments, context: context)
}

private func command(_ arguments: [String], _ context: CommandContext = context()) throws -> ControlCommand {
    guard case let .request(command) = try parse(arguments, context).invocation else {
        Issue.record("not a request: \(arguments)")
        return .status
    }
    return command
}

private func usageError(_ arguments: [String], _ context: CommandContext = context()) -> UsageError? {
    do {
        _ = try parse(arguments, context)
        return nil
    } catch let error as UsageError {
        return error
    } catch {
        return UsageError("other error \(error)")
    }
}

@Suite struct CommandLineParserTests {
    @Test func status() throws {
        #expect(try command(["status"]) == .status)
        #expect(try parse(["status", "--json"]).json)
        #expect(try parse(["--json", "status"]).json)
        #expect(try parse(["status"]).json == false)
    }

    @Test func worktreeList() throws {
        #expect(try command(["worktree", "list"]) == .listWorktrees(.init()))
        #expect(try command(["worktree", "ls", "--all"]) == .listWorktrees(.init(all: true)))
        #expect(try command(["worktree", "list", "--project", "Archipel"]) == .listWorktrees(.init(project: "Archipel")))
        #expect(try command(["worktree", "list", "--project=Archipel"]) == .listWorktrees(.init(project: "Archipel")))
        #expect(usageError(["worktree", "list", "--project", "x", "--all"])?.message.contains("--all") == true)
    }

    @Test func worktreeCreate() throws {
        #expect(try command(["worktree", "create"]) == .createWorktree(.init()))
        #expect(try command(["worktree", "create", "fix/login"]) == .createWorktree(.init(branch: "fix/login")))
        #expect(try command(["worktree", "create", "fix/login", "--existing", "--focus"])
            == .createWorktree(.init(branch: "fix/login", existing: true, focus: true)))
        #expect(try command(["worktree", "create", "--agent", "claude", "--preset", "fast", "--prompt", "Do it"])
            == .createWorktree(.init(agent: .init(agent: "claude", preset: "fast", prompt: "Do it"))))
        #expect(try command(["worktree", "create", "--agent=codex", "b"])
            == .createWorktree(.init(branch: "b", agent: .init(agent: "codex"))))
    }

    @Test func createRules() {
        #expect(usageError(["worktree", "create", "--existing"])?.message.contains("--existing") == true)
        #expect(usageError(["worktree", "create", "--prompt", "x"])?.message.contains("--agent") == true)
        #expect(usageError(["worktree", "create", "--preset", "x"])?.message.contains("--agent") == true)
        #expect(usageError(["worktree", "create", "a", "b"])?.message.contains("unexpected argument 'b'") == true)
        #expect(usageError(["worktree", "create", ""])?.message.contains("empty") == true)
        #expect(usageError(["worktree", "create", "--agent", ""])?.message.contains("empty") == true)
    }

    @Test func flagsMayComeBeforeOrAfterPositionals() throws {
        let expected = ControlCommand.createWorktree(.init(branch: "b", focus: true))
        #expect(try command(["worktree", "create", "b", "--focus"]) == expected)
        #expect(try command(["worktree", "create", "--focus", "b"]) == expected)
        #expect(try command(["worktree", "--json", "create", "b", "--focus"]) == expected)
    }

    @Test func doubleDashEndsFlags() throws {
        #expect(try command(["worktree", "create", "--", "--weird"]) == .createWorktree(.init(branch: "--weird")))
        #expect(try command(["worktree", "remove", "--force", "--", "-x"])
            == .removeWorktree(.init(worktree: "-x", force: true)))
    }

    @Test func remove() throws {
        #expect(try command(["worktree", "remove", "fix/login"]) == .removeWorktree(.init(worktree: "fix/login")))
        #expect(try command(["worktree", "rm", "fix/login", "--delete-branch", "--force"])
            == .removeWorktree(.init(worktree: "fix/login", deleteBranch: true, force: true)))
        #expect(usageError(["worktree", "remove"])?.message.contains("missing") == true)
        #expect(usageError(["worktree", "remove", ""])?.message.contains("empty") == true)
        #expect(usageError(["worktree", "remove", "a", "b"])?.message.contains("'b'") == true)
    }

    @Test func sessions() throws {
        #expect(try command(["session", "list"]) == .listSessions(.init()))
        #expect(try command(["session", "ls", "--all"]) == .listSessions(.init(all: true)))
        #expect(try command(["session", "list", "--worktree", "fix"]) == .listSessions(.init(worktree: "fix")))
        #expect(usageError(["session", "list", "--worktree", "x", "--all"]) != nil)
        #expect(try command(["session", "start"]) == .startSession(.init()))
        #expect(try command(["session", "start", "--agent", "codex", "--worktree", "w", "--prompt", "hi", "--focus"])
            == .startSession(.init(worktree: "w", agent: .init(agent: "codex", prompt: "hi"), focus: true)))
        #expect(try command(["session", "start", "--preset", "deep"]) == .startSession(.init(agent: .init(preset: "deep"))))
    }

    @Test func flagErrors() {
        #expect(usageError(["status", "--bogus"])?.message.contains("unknown flag --bogus") == true)
        #expect(usageError(["worktree", "create", "--agnet", "claude"])?.message.contains("did you mean --agent") == true)
        #expect(usageError(["worktree", "create", "--agent"])?.message.contains("needs a value") == true)
        #expect(usageError(["worktree", "create", "--agent", "--focus"])?.message.contains("needs a value") == true)
        #expect(usageError(["worktree", "create", "--agent", "a", "--agent", "b"])?.message.contains("more than once") == true)
        #expect(usageError(["worktree", "create", "--focus", "--focus"])?.message.contains("more than once") == true)
        #expect(usageError(["worktree", "create", "--focus=yes"])?.message.contains("does not take a value") == true)
        #expect(usageError(["status", "extra"])?.message.contains("unexpected argument") == true)
        #expect(usageError(["session", "start", "-x"])?.message.contains("unknown flag -x") == true)
    }

    @Test func unknownCommands() {
        #expect(usageError(["worktee", "list"])?.message.contains("did you mean worktree") == true)
        #expect(usageError(["worktree", "creat"])?.message.contains("did you mean create") == true)
        #expect(usageError(["nonsense"])?.message.contains("unknown command 'nonsense'") == true)
        #expect(usageError([])?.message == "missing command")
        #expect(usageError(["worktree"])?.message.contains("missing") == true)
        #expect(usageError(["skill"])?.message.contains("missing") == true)
    }

    @Test func usageErrorsKnowTheyWereAskedForJSON() {
        #expect(usageError(["status", "--json", "--bogus"])?.json == true)
        #expect(usageError(["status", "--bogus"])?.json == false)
    }

    @Test func help() throws {
        for arguments in [["--help"], ["-h"], ["help"], ["worktree", "--help"], ["worktree", "create", "-h"],
                          ["worktree", "create", "--agent", "x", "--help"], ["session", "-h"], ["session", "start", "--help"],
                          ["open", "--help"], ["skill", "install", "--help"], ["help", "worktree", "create"], ["help", "worktree", "rm"]] {
            guard case let .help(text) = try parse(arguments).invocation else {
                Issue.record("no help for \(arguments)")
                continue
            }
            #expect(text.contains("Usage:") || text.contains("archipel -"), "\(arguments)")
        }
        guard case let .help(create) = try parse(["worktree", "create", "-h"]).invocation else { return }
        #expect(create.contains("--existing"))
        guard case let .help(root) = try parse(["--help"]).invocation else { return }
        #expect(root.contains("worktree create"))
        #expect(usageError(["help", "nope"]) != nil)
    }

    @Test func version() throws {
        #expect(try parse(["--version"]).invocation == .version)
        #expect(usageError(["status", "--version"]) != nil)
    }

    @Test func guideAndSkill() throws {
        #expect(try parse(["guide"]).invocation == .guide)
        #expect(try parse(["skill", "install"]).invocation == .installSkill(agent: nil))
        #expect(try parse(["skill", "install", "--agent", "claude"]).invocation == .installSkill(agent: .claude))
        #expect(try parse(["skill", "install", "--agent=OpenCode"]).invocation == .installSkill(agent: .opencode))
        #expect(usageError(["skill", "install", "--agent", "vim"])?.message.contains("unknown agent") == true)
    }

    // MARK: Prompts

    @Test func promptFromStandardInput() throws {
        let ctx = context(stdin: "Line one\nLine two $HOME \"q\"\n\n")
        #expect(try command(["session", "start", "--prompt", "-"], ctx)
            == .startSession(.init(agent: .init(prompt: "Line one\nLine two $HOME \"q\""))))
        #expect(try command(["worktree", "create", "--agent", "claude", "--prompt=-"], ctx)
            == .createWorktree(.init(agent: .init(agent: "claude", prompt: "Line one\nLine two $HOME \"q\""))))
    }

    @Test func promptMayStartWithDashes() throws {
        #expect(try command(["session", "start", "--prompt", "--fix it"]) == .startSession(.init(agent: .init(prompt: "--fix it"))))
    }

    @Test func promptRules() {
        #expect(usageError(["session", "start", "--prompt", ""])?.message.contains("empty") == true)
        #expect(usageError(["session", "start", "--prompt", "-"], context(stdin: "  \n"))?.message.contains("empty") == true)
        #expect(usageError(["session", "start", "--prompt", "-"], context(stdinFails: true))?.message == "stdin is a terminal")
        #expect(usageError(["session", "start", "--prompt", "a\u{0}b"])?.message.contains("NUL") == true)
        let big = String(repeating: "x", count: ControlProtocol.maxPromptBytes + 1)
        #expect(usageError(["session", "start", "--prompt", big])?.message.contains("limit") == true)
        #expect(usageError(["session", "start", "--prompt", "-"], context(stdin: big))?.message.contains("limit") == true)
        let exact = String(repeating: "x", count: ControlProtocol.maxPromptBytes)
        #expect(usageError(["session", "start", "--prompt", exact]) == nil)
    }

    @Test func standardInputIsOnlyReadWhenAsked() throws {
        let ctx = context(stdinFails: true)
        #expect(try command(["session", "start", "--prompt", "inline"], ctx) == .startSession(.init(agent: .init(prompt: "inline"))))
    }

    // MARK: Paths and selectors

    @Test func selectorsThatLookLikePathsBecomeAbsolute() throws {
        #expect(try command(["worktree", "remove", "."]) == .removeWorktree(.init(worktree: "/work/repo/sub")))
        #expect(try command(["worktree", "remove", "../other"]) == .removeWorktree(.init(worktree: "/work/repo/other")))
        #expect(try command(["worktree", "remove", "./a/../b"]) == .removeWorktree(.init(worktree: "/work/repo/sub/b")))
        #expect(try command(["worktree", "remove", "~/wt"]) == .removeWorktree(.init(worktree: "/Users/me/wt")))
        #expect(try command(["session", "list", "--worktree", ".."]) == .listSessions(.init(worktree: "/work/repo")))
        #expect(try command(["worktree", "list", "--project", "../.."]) == .listWorktrees(.init(project: "/work")))
    }

    /// Read as a path, the name of a branch would mean the worktree around that folder.
    @Test func namesOfFoldersHereStayNames() throws {
        let ctx = context(files: ["/work/repo/sub/docs": .directory, "/work/repo/sub/fix/login": .directory])
        #expect(try command(["worktree", "remove", "docs"], ctx) == .removeWorktree(.init(worktree: "docs")))
        #expect(try command(["session", "list", "--worktree", "fix/login"], ctx) == .listSessions(.init(worktree: "fix/login")))
    }

    @Test func otherSelectorsPassThroughUntouched() throws {
        let id = "6F9619FF-8B86-D011-B42D-00C04FC964FF"
        #expect(try command(["session", "list", "--worktree", id]) == .listSessions(.init(worktree: id)))
        #expect(try command(["session", "list", "--worktree", "/abs/path/../x"]) == .listSessions(.init(worktree: "/abs/x")))
        #expect(try command(["worktree", "remove", "My Project"]) == .removeWorktree(.init(worktree: "My Project")))
    }

    // MARK: Open

    private let files: [String: PathKind] = [
        "/work/repo/sub/a.swift": .file,
        "/work/repo/odd:12": .file,
        "/work/repo/sub/dir": .directory,
        "/abs/file.txt": .file,
        "/Users/me/n.md": .file,
    ]

    @Test func openFiles() throws {
        let ctx = context(files: files)
        func target(_ argument: String) throws -> ControlCommand.Open.Target? {
            guard case let .open(open) = try command(["open", argument], ctx) else { return nil }
            return open.target
        }
        #expect(try target("a.swift") == .file(path: "/work/repo/sub/a.swift", line: nil, column: nil))
        #expect(try target("a.swift:12") == .file(path: "/work/repo/sub/a.swift", line: 12, column: nil))
        #expect(try target("./a.swift:12:3") == .file(path: "/work/repo/sub/a.swift", line: 12, column: 3))
        #expect(try target("/abs/file.txt:5") == .file(path: "/abs/file.txt", line: 5, column: nil))
        #expect(try target("~/n.md:1:1") == .file(path: "/Users/me/n.md", line: 1, column: 1))
        #expect(try target("../odd:12") == .file(path: "/work/repo/odd:12", line: nil, column: nil))
    }

    @Test func openWebAddresses() throws {
        #expect(try command(["open", "https://example.com/a?b=1"]) == .open(.init(target: .web(url: "https://example.com/a?b=1"))))
        #expect(try command(["open", "HTTP://localhost:3000"]) == .open(.init(target: .web(url: "HTTP://localhost:3000"))))
    }

    @Test func openRefusals() {
        let ctx = context(files: files)
        #expect(usageError(["open", "ftp://host/x"], ctx)?.message.contains("only http and https") == true)
        #expect(usageError(["open", "file:///etc/passwd"], ctx)?.message.contains("file://") == true)
        #expect(usageError(["open", "missing.swift"], ctx)?.message.contains("no such file") == true)
        #expect(usageError(["open", "missing.swift:3"], ctx)?.message.contains("/work/repo/sub/missing.swift") == true)
        #expect(usageError(["open", "dir"], ctx)?.message.contains("folder") == true)
        #expect(usageError(["open", "a.swift:0"], ctx)?.message.contains("start at 1") == true)
        #expect(usageError(["open"], ctx)?.message.contains("missing") == true)
        #expect(usageError(["open", ""], ctx) != nil)
        #expect(usageError(["open", "a.swift", "b.swift"], ctx) != nil)
    }

    @Test func openOptions() throws {
        let ctx = context(files: files)
        #expect(try command(["open", "a.swift", "--worktree", ".", "--focus"], ctx)
            == .open(.init(target: .file(path: "/work/repo/sub/a.swift", line: nil, column: nil), worktree: "/work/repo/sub", focus: true)))
    }
}
