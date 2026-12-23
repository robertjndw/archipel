import ACPKit
import Foundation
import Testing
@testable import RemoteClaudeKit

/// What has to come out the same on every system. Only uses the tools and the commands themselves,
/// so it does not matter where they run. `folder` is an empty folder there.
func checkTools(on commands: any RemoteCommands, in folder: String) async throws {
    let tools = RemoteTools(commands: commands, folder: folder)
    func call(_ tool: String, _ arguments: JSONValue) async throws -> ToolResult { try await tools.call(tool, arguments) }
    func text(_ tool: String, _ arguments: JSONValue) async throws -> String {
        let result = try await call(tool, arguments)
        #expect(!result.isError, "\(tool) \(arguments): \(result.text)")
        return result.text
    }

    // Commands
    #expect(try await text("Bash", ["command": "pwd"]) == folder + "\n")
    #expect(try await text("Bash", ["command": "mkdir -p sub; cd sub; pwd"]) == folder + "/sub\n")
    #expect(try await text("Bash", ["command": "pwd", "cwd": "sub"]) == folder + "/sub\n")
    #expect(try await text("Bash", ["command": "echo out; echo err >&2; echo out"]) == "out\nerr\nout\n")
    #expect(try await text("Bash", ["command": "cat; echo $GIT_EDITOR"]) == "true\n")
    #expect(try await text("Bash", ["command": "printf 'a\\033]52;c;eA==\\007b\\033[31mc\\033[0m\\n'"]) == "abc\n")
    #expect(try await text("Bash", ["command": "true"]) == "(no output)")
    #expect(try await call("Bash", ["command": "echo x; exit 7"]) == ToolResult(text: "Exit code 7\nx\n", isError: true))
    #expect(try await call("Bash", ["command": "true", "cwd": "nowhere"]).isError)
    let long = try await text("Bash", ["command": "i=0; while [ $i -lt 20000 ]; do echo line $i; i=$((i+1)); done"])
    #expect(long.count < 31_000)
    #expect(long.hasPrefix("line 0\n") && long.hasSuffix("line 19999\n") && long.contains("bytes cut out here"))

    // Files, under every name that is hard to pass on
    for name in ["plain.txt", "with space", "-n", "--", "a'b\"c", "$(touch pwned)`x`", "new\nline", "end\n", "back\\slash", "*", "ünï 日本 🎉", "~", "deep/er/file", ".hidden", "%s%n"] {
        let path: JSONValue = .string("./" + name)
        #expect(try await text("Write", ["file_path": path, "content": "first\nsecond\n"]).hasPrefix("Created"))
        #expect(try await text("Read", ["file_path": path]) == "1\tfirst\n2\tsecond\n")
        #expect(try await text("Edit", ["file_path": path, "old_string": "second", "new_string": "2nd $1 \\1 & %s"]).hasPrefix("Edited"))
        #expect(try await text("Read", ["file_path": path]) == "1\tfirst\n2\t2nd $1 \\1 & %s\n")
    }
    let listing = try await text("LS", [:]).split(separator: "\n")
    #expect(Set(listing) == ["plain.txt", "with space", "-n", "--", "a'b\"c", "$(touch pwned)`x`", "\"new\\nline\"", "\"end\\n\"", "back\\slash", "*", "ünï 日本 🎉", "~", "deep/", ".hidden", "%s%n", "sub/"])
    #expect(try await text("LS", ["path": "sub"]) == "The folder is empty.")
    #expect(try await call("LS", ["path": "plain.txt"]).isError)
    #expect(try await call("LS", ["path": "nowhere"]).isError)

    #expect(try await text("Write", ["file_path": "empty", "content": ""]).hasPrefix("Created"))
    #expect(try await text("Read", ["file_path": "empty"]) == "The file exists and is empty.")
    #expect(try await text("Write", ["file_path": "nobreak", "content": "a\nb"]).hasPrefix("Created"))
    #expect(try await text("Read", ["file_path": "nobreak"]) == "1\ta\n2\tb\n")
    #expect(try await call("Read", ["file_path": "sub"]).text.contains("is a folder"))
    #expect(try await call("Read", ["file_path": "gone"]).text.contains("does not exist"))
    #expect(try await call("Write", ["file_path": "sub", "content": "x"]).isError)
    // Neither may wait forever for someone to write into it.
    _ = try await text("Bash", ["command": "mkfifo pipe; printf 'a\\0b' >binary; printf 'x\\033y\\n' >escape"])
    #expect(try await call("Read", ["file_path": "pipe"]).isError)
    #expect(try await call("Write", ["file_path": "pipe", "content": "x"]).isError)
    #expect(try await call("Read", ["file_path": "binary"]).text.contains("binary"))
    #expect(try await text("Read", ["file_path": "escape"]) == "1\tx␛y\n")
    _ = try await text("Bash", ["command": "rm pipe"])

    // Modes and links
    _ = try await text("Bash", ["command": "umask 022; printf 'one two two\\n' >run.sh; chmod 751 run.sh; ln -s run.sh link; mkdir -p target; ln -s target/made dangling"])
    #expect(try await call("Edit", ["file_path": "run.sh", "old_string": "two", "new_string": "2"]).text.contains("2 times"))
    #expect(try await call("Edit", ["file_path": "run.sh", "old_string": "three", "new_string": "3"]).text.contains("is not in"))
    #expect(try await text("Bash", ["command": "cat run.sh"]) == "one two two\n")
    #expect(try await text("Edit", ["file_path": "link", "old_string": "two", "new_string": "2", "replace_all": true]).contains("2 places"))
    #expect(try await text("Bash", ["command": "cat run.sh; ls -l run.sh | cut -c1-10; [ -L link ] && echo still a link"]) == "one 2 2\n-rwxr-x--x\nstill a link\n")
    #expect(try await text("Bash", ["command": "touch usual; [ \"$(ls -l plain.txt | cut -c1-10)\" = \"$(ls -l usual | cut -c1-10)\" ] && echo same"]) == "same\n")
    #expect(try await text("Bash", ["command": "ls -A | grep archipel || true"]) == "(no output)")

    // Search, first without git
    _ = try await text("Bash", ["command": "mkdir -p tree/src/deep tree/node_modules/x tree/ignored tree/.git-not; cd tree; echo 'let Alpha = 1' >src/a.ts; echo 'let beta = 22' >src/deep/b.tsx; echo 'alpha {x}' >c.md; echo alpha >node_modules/x/i.ts; echo alpha >ignored/z.ts; echo alpha >'odd name.ts'; touch -t 202001010000 src/a.ts; touch -t 202101010000 src/deep/b.tsx; touch -t 202201010000 ignored/z.ts 'odd name.ts'"])
    #expect(try await text("Glob", ["pattern": "src/**/*.{ts,tsx}", "path": "tree"]) == "tree/src/deep/b.tsx\ntree/src/a.ts")
    #expect(try await text("Glob", ["pattern": .string(folder + "/tree/src/*.ts")]) == "tree/src/a.ts")
    #expect(try await text("Glob", ["pattern": "*.nothing", "path": "tree"]) == "No files found.")
    #expect(try await call("Glob", ["pattern": "*", "path": "nowhere"]).isError)
    #expect(Set(try await text("Grep", ["pattern": "alpha", "path": "tree"]).split(separator: "\n")) == ["tree/c.md", "tree/ignored/z.ts", "tree/odd name.ts"])

    #expect(try await text("Grep", ["pattern": "let \\w+ = \\d{2,}", "path": "tree", "output_mode": "content"]) == "tree/src/deep/b.tsx:1:let beta = 22")
    #expect(try await text("Grep", ["pattern": "ALPHA", "path": "tree", "-i": true, "type": "ts", "glob": "src/**", "output_mode": "count"]) == "tree/src/a.ts:1")
    #expect(try await text("Grep", ["pattern": "alpha \\{x\\}", "path": "tree/c.md", "output_mode": "content", "-n": false]) == "tree/c.md:alpha {x}")
    #expect(try await text("Grep", ["pattern": "[\\w]+\\s[^\\]]=", "path": "tree"]) == "No matches found.")
    #expect(try await text("Grep", ["pattern": "-e", "path": "tree"]) == "No matches found.")
    #expect(try await call("Grep", ["pattern": "(", "path": "tree"]).text.contains("not understood"))
    _ = try await text("Bash", ["command": "i=1; while [ $i -le 400 ]; do echo hit $i; i=$((i+1)); done >many"])
    let hits = try await text("Grep", ["pattern": "hit", "path": "many", "output_mode": "content"])
    #expect(hits.contains("many:250:hit 250\n") && !hits.contains("hit 251") && hits.contains("offset 250"))
    #expect(try await text("Grep", ["pattern": "hit", "path": "many", "output_mode": "content", "offset": 399]) == "many:400:hit 400")
    #expect(try await text("Grep", ["pattern": "hit 20$", "path": "many", "output_mode": "content", "-A": 1]) == "many:20:hit 20\nmany-21-hit 21")
    #expect(try await text("Bash", ["command": "[ -e pwned ] || echo safe"]) == "safe\n")

    // and then with it, where there is one
    guard try await text("Bash", ["command": "command -v git || echo none"]) != "none\n" else { return }
    _ = try await text("Bash", ["command": "cd tree; git init -q .; echo ignored >.gitignore; echo node_modules >>.gitignore; git add -A; rm c.md"])
    #expect(Set(try await text("Glob", ["pattern": "*", "path": "tree"]).split(separator: "\n")) == ["tree/.gitignore", "tree/odd name.ts", "tree/src/deep/b.tsx", "tree/src/a.ts"])
    #expect(try await text("Grep", ["pattern": "alpha", "path": "tree"]) == "tree/odd name.ts")
    #expect(try await text("Grep", ["pattern": "alpha", "path": "tree/ignored"]) == "tree/ignored/z.ts")
}
