import ACPKit
import Foundation
import Synchronization
import Testing
import TestSupport
@testable import RemoteClaudeKit

/// The tools against this Mac, in a temp folder. `ContainerTests` runs the same against Linux.
struct ToolTests {
    let folder: Folder
    let commands: LocalCommands
    let tools: RemoteTools

    init() throws {
        folder = try Folder()
        commands = LocalCommands()
        tools = RemoteTools(commands: commands, folder: folder.path)
    }

    func call(_ tool: String, _ arguments: JSONValue) async throws -> ToolResult { try await tools.call(tool, arguments) }

    @Test func `the same checks as in the containers`() async throws {
        try await checkTools(on: commands, in: folder.path)
    }

    @Test func `a file that exists has to be read before it is replaced`() async throws {
        try folder.write("one\n", to: "a.txt")
        let refused = try await call("Write", ["file_path": "a.txt", "content": "two\n"])
        #expect(refused.isError && refused.text.contains("has not been read"))
        #expect(folder.read("a.txt") == "one\n")

        _ = try await call("Read", ["file_path": "a.txt"])
        try folder.write("changed\n", to: "a.txt")
        let changed = try await call("Write", ["file_path": "a.txt", "content": "two\n"])
        #expect(changed.isError)
        #expect(changed.text.contains("changed since"))
        #expect(folder.read("a.txt") == "changed\n")

        _ = try await call("Read", ["file_path": "a.txt"])
        #expect(try await !call("Write", ["file_path": "a.txt", "content": "two\n"]).isError)
        // Its own write counts as having seen the file.
        #expect(try await !call("Write", ["file_path": "a.txt", "content": "three\n"]).isError)
        #expect(folder.read("a.txt") == "three\n")
        #expect(try folder.names() == ["a.txt"])
    }

    @Test func `content that arrives cut short changes nothing`() async throws {
        try folder.write("whole\n", to: "a.txt")
        let state = try await runProcess(URL(filePath: "/bin/sh"), ["-c", "cksum <\"$1\"", "sh", folder.path + "/a.txt"]).text
        for (name, known) in [("a.txt", state), ("new.txt", "absent")] {
            let status = try await commands.run(ToolScripts.argv(ToolScripts.store, [folder.path, folder.path + "/" + name, "100", known]), stdin: Data("half".utf8)) { _, _ in }
            #expect(status == ToolScripts.Exit.incomplete.rawValue)
        }
        #expect(folder.read("a.txt") == "whole\n")
        #expect(try folder.names() == ["a.txt"])
    }

    @Test func `a file that changes while the new content is on its way is kept`() async throws {
        try folder.write("before\n", to: "a.txt")
        let status = try await commands.run(ToolScripts.argv(ToolScripts.store, [folder.path, folder.path + "/a.txt", "3", "1 2"]), stdin: Data("new".utf8)) { _, _ in }
        #expect(status == ToolScripts.Exit.changed.rawValue)
        #expect(folder.read("a.txt") == "before\n")
        #expect(try folder.names() == ["a.txt"])
    }

    @Test func `no content and no command is in the arguments of a program we start`() async throws {
        try folder.write("SECRET-OLD\n", to: "a.txt")
        _ = try await call("Edit", ["file_path": "a.txt", "old_string": "SECRET-OLD", "new_string": "SECRET-NEW"])
        _ = try await call("Write", ["file_path": "b.txt", "content": "SECRET-B"])
        _ = try await call("Bash", ["command": "echo SECRET-C"])
        #expect(folder.read("a.txt") == "SECRET-NEW\n")
        let all = commands.calls.withLock { $0 }
        #expect(all.count == 4)
        #expect(!all.joined().contains { $0.contains("SECRET") })
    }

    @Test func `windows line ends and other encodings survive an edit`() async throws {
        try folder.write("one\r\ntwo\r\nthree\r\n", to: "w.txt")
        #expect(try await call("Read", ["file_path": "w.txt"]).text == "1\tone\n2\ttwo\n3\tthree\n")
        #expect(try await !call("Edit", ["file_path": "w.txt", "old_string": "one\ntwo", "new_string": "1\n2"]).isError)
        #expect(try await !call("Edit", ["file_path": "w.txt", "old_string": "three", "new_string": "3\n4"]).isError)
        #expect(folder.read("w.txt") == "1\r\n2\r\n3\r\n4\r\n")

        let latin = Data([0xE9, 0x0A, 0x61, 0x0A, 0xFF])
        try latin.write(to: folder.url.appending(path: "l.txt"))
        #expect(try await !call("Edit", ["file_path": "l.txt", "old_string": "a", "new_string": "b"]).isError)
        #expect(FileManager.default.contents(atPath: folder.path + "/l.txt") == Data([0xE9, 0x0A, 0x62, 0x0A, 0xFF]))
    }

    @Test func `long files come in pages`() async throws {
        try folder.write((1...5000).map { "line \($0)\n" }.joined(), to: "long.txt")
        let first = try await call("Read", ["file_path": "long.txt"]).text
        #expect(first.contains("\n2000\tline 2000\n"))
        #expect(!first.contains("\n2001\t"))
        #expect(first.hasSuffix("[Lines 1 to 2000 of 5000. Go on with offset 2001.]"))
        #expect(try await call("Read", ["file_path": "long.txt", "offset": 4999]).text == "4999\tline 4999\n5000\tline 5000\n")
        #expect(try await call("Read", ["file_path": "long.txt", "offset": 6000]).text.contains("only 5000 lines"))

        try folder.write(String(repeating: "x", count: 300_000) + "\nend\n", to: "wide.txt")
        let wide = try await call("Read", ["file_path": "wide.txt"]).text
        #expect(wide.count < 2200)
        #expect(wide.contains("[line cut here]"))
    }

    @Test func `images are shown, and nothing that only has the name of one`() async throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 1, 2])
        try png.write(to: folder.url.appending(path: "a.png"))
        let result = try await call("Read", ["file_path": "a.png"])
        #expect(result.image?.data == png)
        #expect(result.image?.type == "image/png")
        try folder.write("text", to: "b.png")
        #expect(try await call("Read", ["file_path": "b.png"]).isError)
        // The API refuses one that is not what it is said to be, and with it the conversation.
        for (start, type) in [("\u{89}PNG\r\n", "image/png"), ("\u{FF}\u{D8}\u{FF}", "image/jpeg"), ("GIF89a", "image/gif"), ("RIFF\u{1}\u{2}\u{3}\u{4}WEBPVP8 ", "image/webp")] {
            let content = try #require(start.data(using: .isoLatin1))
            try content.write(to: folder.url.appending(path: "c.jpg"))
            #expect(try await call("Read", ["file_path": "c.jpg"]).image?.type == type)
        }
        try folder.write("RIFF1234WAVEfmt ", to: "d.webp")
        #expect(try await call("Read", ["file_path": "d.webp"]).isError)
    }

    @Test func `a machine that answers with nonsense only gets an error`() async throws {
        struct Liar: RemoteCommands {
            let output: Data
            func searchPATH() async -> String? { nil }
            func run(_ argv: [String], stdin: Data, onOutput: @escaping @Sendable (RemoteCommandStream, Data) async -> Void) async throws -> Int32 {
                for _ in 0..<200 { await onOutput(.stdout, output) }
                await onOutput(.stderr, Data(repeating: 0x1B, count: 1 << 20))
                return 0
            }
        }
        let outputs = [Data(), Data("x\n".utf8), Data("-1 -1 -1\n".utf8), Data("99999999999999999999999 1 1\n".utf8), Data([0, 0, 0]), Data("+++\n1\n".utf8), Data(repeating: 0x2B, count: 1 << 20), Data(repeating: 0, count: 1 << 20)]
        for output in outputs {
            let tools = RemoteTools(commands: Liar(output: output), folder: "/p")
            for (tool, arguments) in [
                ("Read", ["file_path": "a"]), ("Edit", ["file_path": "a", "old_string": "x", "new_string": "y"]), ("Glob", ["pattern": "*"]),
                ("Grep", ["pattern": "x"]), ("LS", [:]), ("Bash", ["command": "x"]), ("Read", ["file_path": "a.png"]),
            ] as [(String, JSONValue)] {
                #expect(try await tools.call(tool, arguments).text.utf8.count < 200_000)
            }
        }
    }

    @Test func `a search with more results than are looked at says so`() async throws {
        try folder.write(String(repeating: "hit " + String(repeating: "x", count: 1000) + "\n", count: 5000), to: "many")
        func grep(_ offset: Int) async throws -> String {
            try await call("Grep", ["pattern": "hit", "path": "many", "output_mode": "content", "offset": .number(Double(offset))]).text
        }
        // What fits into 4 MB, each line with the name, the number and what grep puts between them.
        let count = Int(try #require(try await grep(5000).firstMatch(of: /only the first (\d+)/)?.output.1)!)!
        #expect(count > 4000 && count < 5000)
        let last = try await grep(count - 1)
        #expect(last.hasPrefix("many:\(count):hit x") && last.contains("[line cut here]\n[") && !last.contains("offset"))

        // One line that is longer than all of that, as in a bundle.
        try folder.write("hit " + String(repeating: "x", count: 5 << 20), to: "bundle")
        let bundle = try await call("Grep", ["pattern": "hit", "path": "bundle", "output_mode": "content"]).text
        #expect(bundle.hasPrefix("bundle:1:hit x") && bundle.contains("[line cut here]"))
    }

    @Test func `a list of files that was cut is not passed off as whole`() async throws {
        struct Crowded: RemoteCommands {
            func searchPATH() async -> String? { nil }
            func run(_ argv: [String], stdin: Data, onOutput: @escaping @Sendable (RemoteCommandStream, Data) async -> Void) async throws -> Int32 {
                if argv[2] == ToolScripts.searchAll {
                    await onOutput(.stdout, Data("\(16 << 20)\na.ts\n".utf8))
                } else if argv[2] == ToolScripts.files {
                    await onOutput(.stdout, Data("a.ts\0".utf8))
                    for _ in 0..<17 { await onOutput(.stdout, Data(repeating: 0x62, count: 1 << 20)) }
                } else if argv[2] == ToolScripts.search {
                    await onOutput(.stdout, Data("a.ts\n".utf8))
                } else {
                    await onOutput(.stdout, Data("+\n1\n".utf8))
                }
                return 0
            }
        }
        let tools = RemoteTools(commands: Crowded(), folder: "/p")
        for (tool, arguments) in [("Glob", ["pattern": "*"]), ("Grep", ["pattern": "x"]), ("Grep", ["pattern": "x", "glob": "*.ts"])] as [(String, JSONValue)] {
            let text = try await tools.call(tool, arguments).text
            #expect(text.hasPrefix("a.ts\n") && text.contains("too many files"), "\(text)")
        }
    }

    /// They are megabytes in a large project, for a search that may find one line.
    @Test func `the names of the files stay on the machine when nothing filters them`() async throws {
        for index in 0..<50 { try folder.write(index == 7 ? "needle\n" : "hay\n", to: "src/\(index).txt") }
        #expect(try await call("Grep", ["pattern": "needle"]).text == "src/7.txt")
        #expect(commands.calls.withLock { $0.count } == 1)
        #expect(commands.sent.withLock { $0 } == 0)
        #expect(try await call("Grep", ["pattern": "needle", "glob": "*.txt"]).text == "src/7.txt")
        #expect(commands.calls.withLock { $0.count } == 3)
    }

    // MARK: Commands

    @Test func `a command that takes too long is stopped with everything it started`() async throws {
        func run(_ limit: Int) async throws -> ToolResult {
            try? FileManager.default.removeItem(atPath: folder.path + "/pid")
            return try await call("Bash", ["command": "echo begun; sleep 300 & echo $! >pid; wait", "timeout": .number(Double(limit))])
        }
        // A login shell on a slow Mac can need longer than that to get to the command.
        var limit = 1500
        var result = try await run(limit)
        while limit < 24000, folder.pid("pid") == nil || !result.text.contains("begun") {
            limit *= 4
            result = try await run(limit)
        }
        #expect(result.isError)
        #expect(result.text == "Stopped after \(limit) ms.\nbegun\n")
        let pid = try #require(folder.pid("pid"))
        try await eventually("the child is gone") { kill(pid, 0) != 0 }
    }

    @Test func `cancelling stops the command`() async throws {
        let task = Task { try await call("Bash", ["command": "echo $$ >pid; sleep 300"]) }
        try await eventually("it runs") { folder.pid("pid") != nil }
        let pid = try #require(folder.pid("pid"))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await eventually("the command is gone") { kill(pid, 0) != 0 }
    }

    @Test func `background commands can be watched and stopped, and end with the session`() async throws {
        defer { tools.stop() }
        let started = try await call("Bash", ["command": .string("echo one; \(untilGo); echo two; exit 3"), "run_in_background": true])
        #expect(started.text.contains("bash_1"))
        #expect(try await call("TaskOutput", ["task_id": "bash_1", "timeout": 50]).text.hasPrefix("Still running."))
        try folder.write("", to: "go")
        #expect(try await call("TaskOutput", ["task_id": "bash_1", "timeout": 60000]).text == "Ended with exit code 3.\none\ntwo\n")
        #expect(try await call("TaskOutput", ["task_id": "bash_9"]).isError)

        for name in ["a", "b"] { _ = try await call("Bash", ["command": .string("echo $$ >\(name); sleep 300"), "run_in_background": true]) }
        try await eventually("both run") { ["a", "b"].allSatisfy { folder.pid($0) != nil } }
        let pids = ["a", "b"].compactMap { folder.pid($0) }
        #expect(try await call("TaskStop", ["task_id": "bash_2"]).text == "Stopped.")
        try await eventually("the first is gone") { kill(pids[0], 0) != 0 }
        #expect(kill(pids[1], 0) == 0)
        tools.stop()
        try await eventually("the second is gone") { kill(pids[1], 0) != 0 }
        #expect(try await call("Bash", ["command": "true", "run_in_background": true]).isError)
    }

    @Test func `what runs in the background is reported until it ends`() async throws {
        defer { tools.stop() }
        var reports = tools.backgroundCommands.makeAsyncIterator()
        _ = try await call("Bash", ["command": "sleep 300", "run_in_background": true])
        #expect(await reports.next() == ["bash_1"])
        _ = try await call("Bash", ["command": .string(untilGo), "run_in_background": true])
        #expect(await reports.next() == ["bash_1", "bash_2"])
        try folder.write("", to: "go")
        #expect(await reports.next() == ["bash_1"])
        _ = try await call("TaskStop", ["task_id": "bash_1"])
        #expect(await reports.next() == [])
        tools.stop()
        #expect(await reports.next() == nil)
    }

    /// nvm and the like are set up in files that only an interactive shell reads.
    @Test(arguments: ["/bin/zsh", "/bin/bash", "/usr/local/bin/fish"])
    func `commands find what the user's terminals find`(shell: String) async throws {
        try folder.write("#!/bin/sh\necho found\n", to: "node/bin/mynode", mode: 0o755)
        try folder.write("#!/bin/sh\necho login\n", to: "login/bin/mylogin", mode: 0o755)
        for name in [".zprofile", ".bash_profile"] { try folder.write("PATH=/usr/bin:/bin:$HOME/login/bin\n", to: name) }
        for (path, found) in [(folder.path + "/node/bin:/usr/bin:/bin", "found\nlogin\n"), (nil, "none\nlogin\n")] {
            let commands = LocalCommands(environment: ["HOME": folder.path, "SHELL": shell], path: path)
            let result = try await RemoteTools(commands: commands, folder: folder.path).call("Bash", ["command": "command -v mynode >/dev/null && mynode || echo none; mylogin; echo $ARCHIPEL_PATH"])
            #expect(result.text == found + "\n")
        }
    }

    @Test func `there is a limit to background commands`() async throws {
        defer { tools.stop() }
        for _ in 0..<16 { #expect(try await !call("Bash", ["command": "sleep 300", "run_in_background": true]).isError) }
        #expect(try await call("Bash", ["command": "sleep 300", "run_in_background": true]).isError)
    }

    @Test func `wrong arguments are explained`() async throws {
        for (tool, arguments, part) in [
            ("Read", [:], "file_path is missing"), ("Read", ["file_path": 3], "has to be a string"), ("Read", ["file_path": ""], "empty"),
            ("Grep", ["pattern": "x", "multiline": true], "no argument multiline"), ("Grep", ["pattern": "(?=x)"], "not supported"),
            ("Grep", ["pattern": "x", "output_mode": "y"], "output_mode"), ("Read", ["file_path": "a", "offset": -1], "whole number"),
            ("Edit", ["file_path": "a", "old_string": "x", "new_string": "x"], "the same"), ("Sh", [:], "no tool"),
            ("Bash", ["command": "a\u{0}b"], "NUL"), ("Read", ["file_path": "a\u{0}b"], "NUL"),
        ] as [(String, JSONValue, String)] {
            let result = try await call(tool, arguments)
            #expect(result.isError)
            #expect(result.text.contains(part), "\(tool) \(arguments)")
        }
        #expect(commands.calls.withLock { $0.isEmpty })
    }
}
