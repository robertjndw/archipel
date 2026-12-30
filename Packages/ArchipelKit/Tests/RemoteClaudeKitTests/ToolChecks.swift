import ACPKit
import Foundation
import Synchronization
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
    #expect(try await text("Bash", ["command": "pwd", "cwd": "~"]) == text("Bash", ["command": "cd; pwd"]))
    #expect(try await text("Bash", ["command": "echo out; echo err >&2; echo out"]) == "out\nerr\nout\n")
    #expect(try await text("Bash", ["command": "cat; echo $GIT_EDITOR"]) == "true\n")
    #expect(try await text("Bash", ["command": "printf 'a\\033]52;c;eA==\\007b\\033[31mc\\033[0m\\n'"]) == "abc\n")
    #expect(try await text("Bash", ["command": "true"]) == "(no output)")
    #expect(try await call("Bash", ["command": "echo x; exit 7"]) == ToolResult(text: "Exit code 7\nx\n", isError: true))
    #expect(try await call("Bash", ["command": "true", "cwd": "nowhere"]).isError)
    let long = try await text("Bash", ["command": "i=0; while [ $i -lt 20000 ]; do echo line $i; i=$((i+1)); done"])
    #expect(long.count < 31_000)
    #expect(long.hasPrefix("line 0\n") && long.hasSuffix("line 19999\n") && long.contains("bytes cut out here"))

    try await checkLeftovers(with: tools)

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
    // Where the link leads, or nowhere at all.
    _ = try await text("Bash", ["command": "mkdir links; ln -s links/turn hop; ln -s ../gone/deep/file links/turn; ln -s circle circle"])
    #expect(try await text("Write", ["file_path": "hop", "content": "far"]).hasPrefix("Created"))
    #expect(try await text("Bash", ["command": "cat gone/deep/file; [ -L hop ] && [ -L links/turn ] && echo ' still links'"]) == "far still links\n")
    #expect(try await call("Write", ["file_path": "circle", "content": "x"]).isError)
    #expect(try await text("Bash", ["command": "[ -L circle ] && ls x 2>/dev/null || echo untouched"]) == "untouched\n")
    _ = try await text("Bash", ["command": "rm -r links gone hop circle"])

    // Pages end with whole lines, and say so when there are more
    let lines = (1...2001).map { "line \($0)" }.joined(separator: "\n")
    _ = try await text("Write", ["file_path": "pages", "content": .string(lines)])
    #expect(try await text("Read", ["file_path": "pages"]).hasSuffix("\n2000\tline 2000\n\n[Lines 1 to 2000 of 2001. Go on with offset 2001.]"))
    #expect(try await text("Read", ["file_path": "pages", "offset": 2001]) == "2001\tline 2001\n")
    #expect(try await text("Read", ["file_path": "pages", "offset": 2002]) == "The file has only 2001 lines, fewer than the offset.")
    _ = try await text("Write", ["file_path": "pages", "content": .string(lines + "\n")])
    #expect(try await text("Read", ["file_path": "pages", "offset": 2002]) == "The file has only 2001 lines, fewer than the offset.")
    let wide = String(repeating: "x", count: 33_000) + "\n"
    _ = try await text("Write", ["file_path": "pages", "content": .string(wide + wide + wide + String(repeating: "y", count: 1500) + "END\nlast\n")])
    #expect(try await text("Read", ["file_path": "pages"]).hasSuffix("[line cut here]\n\n[Lines 1 to 3 of 5. Go on with offset 4.]"))
    #expect(try await text("Read", ["file_path": "pages", "offset": 4]).hasSuffix("yEND\n5\tlast\n"))
    _ = try await text("Bash", ["command": "rm pages"])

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
    #expect(try await call("Grep", ["pattern": "alpha", "path": "nowhere"]).text.contains("does not exist"))
    #expect(try await text("Grep", ["pattern": "alpha", "path": "sub"]) == "There are no files to search.")
    #expect(try await text("Grep", ["pattern": "beta", "path": "tree", "output_mode": "count"]) == "tree/src/deep/b.tsx:1")
    _ = try await text("Bash", ["command": "mkdir context; printf 'a\\nhit\\nb\\nc\\nhit\\n' >context/one"])
    #expect(try await text("Grep", ["pattern": "hit", "path": "context", "output_mode": "content", "-A": 1]) == "context/one:2:hit\ncontext/one-3-b\n--\ncontext/one:5:hit")
    _ = try await text("Bash", ["command": "i=1; while [ $i -le 400 ]; do echo hit $i; i=$((i+1)); done >many"])
    let hits = try await text("Grep", ["pattern": "hit", "path": "many", "output_mode": "content"])
    #expect(hits.contains("many:250:hit 250\n") && !hits.contains("hit 251") && hits.contains("offset 250"))
    #expect(try await text("Grep", ["pattern": "hit", "path": "many", "output_mode": "content", "offset": 399]) == "many:400:hit 400")
    #expect(try await text("Grep", ["pattern": "hit 20$", "path": "many", "output_mode": "content", "-A": 1]) == "many:20:hit 20\nmany-21-hit 21")
    #expect(try await text("Grep", ["pattern": "let|alpha", "path": "tree", "glob": "*.md,*.tsx"]).split(separator: "\n").sorted() == ["tree/c.md", "tree/src/deep/b.tsx"])
    #expect(try await text("Grep", ["pattern": "alpha", "path": "tree", "glob": "*.nothing"]).contains("No files match the glob"))
    try await checkPages(of: tools)
    try await checkLinks(on: commands, in: folder)
    try await checkSets(with: tools)
    #expect(try await text("Bash", ["command": "[ -e pwned ] || echo safe"]) == "safe\n")

    // and then with it, where there is one
    guard try await text("Bash", ["command": "command -v git || echo none"]) != "none\n" else { return }
    _ = try await text("Bash", ["command": "cd tree; git init -q .; echo ignored >.gitignore; echo node_modules >>.gitignore; git add -A; rm c.md"])
    #expect(Set(try await text("Glob", ["pattern": "*", "path": "tree"]).split(separator: "\n")) == ["tree/.gitignore", "tree/odd name.ts", "tree/src/deep/b.tsx", "tree/src/a.ts"])
    #expect(try await text("Grep", ["pattern": "alpha", "path": "tree"]) == "tree/odd name.ts")
    #expect(try await text("Grep", ["pattern": "alpha", "path": "tree/ignored"]) == "tree/ignored/z.ts")

    // Repositories inside of it: one git knows of, one it does not, one in that, and one that is broken
    _ = try await text("Bash", ["command": """
    mkdir -p outer/nested/'in ner' outer/broken/.git; cd outer
    export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b
    git init -q .; echo needle >top.c; echo skipped >.gitignore; echo needle >broken/lost.c
    git init -q lib; echo needle >lib/sub.c; echo hidden >lib/.gitignore; echo needle >lib/hidden; git -C lib add -A; git -C lib commit -qm 1
    git add lib top.c 2>/dev/null
    git init -q nested; echo needle >nested/loose.c; git init -q 'nested/in ner'; echo needle >'nested/in ner/deep.c'
    ln -s ../tree/src lib/away; ln -s sub.c lib/again
    """])
    let everywhere = ["outer/broken/lost.c", "outer/lib/sub.c", "outer/nested/in ner/deep.c", "outer/nested/loose.c", "outer/top.c"]
    #expect(try await text("Grep", ["pattern": "needle", "path": "outer"]).split(separator: "\n").sorted() == everywhere.map { Substring($0) })
    #expect(try await text("Grep", ["pattern": "needle", "path": "outer", "glob": "*.c"]).split(separator: "\n").sorted() == everywhere.map { Substring($0) })
    #expect(try await text("Glob", ["pattern": "lib/**", "path": "outer"]).split(separator: "\n").sorted() == ["outer/lib/.gitignore", "outer/lib/again", "outer/lib/away", "outer/lib/sub.c"])
    #expect(try await text("Glob", ["pattern": "*", "path": "outer"]).split(separator: "\n").filter { ["outer/lib", "outer/nested", "outer/nested/in ner"].contains($0) || $0.hasSuffix("/") } == [])

    // A list that was cut in the middle of `part.txt`, where that is the name of a file git ignores
    _ = try await text("Bash", ["command": "mkdir cut; cd cut; git init -q .; echo hit >part.txt; echo hit >part.t; echo part.t >.git/info/exclude; echo hit >also"])
    let cut = Mutex(Data())
    let status = try await commands.run(ToolScripts.argv(ToolScripts.searchAll, [folder, folder + "/cut", "11", "1000", "-l", "-e", "hit"]), stdin: Data()) { stream, bytes in
        if stream == .stdout { cut.withLock { $0 += bytes } }
    }
    #expect(status == 0)
    #expect(cut.withLock { String(decoding: $0, as: UTF8.self) } == "11\nalso\n")

    // A file with a conflict, which git lists three times
    _ = try await text("Bash", ["command": "mkdir merge; cd merge; git init -q .; git config user.name a; git config user.email a@b; echo hit 1 >f; git add f; git commit -qm 1; git checkout -qb other; echo hit 2 >f; git commit -qam 2; git checkout -q -; echo hit 3 >f; git commit -qam 3; git merge other; git ls-files | wc -l"])
    #expect(try await text("Grep", ["pattern": "hit [12]$", "path": "merge", "output_mode": "content"]) == "merge/f:4:hit 2")
}

/// What a command starts with `&` must neither hold it up nor outlive it.
private func checkLeftovers(with tools: RemoteTools) async throws {
    func run(_ command: String) async throws -> String { try await tools.call("Bash", ["command": .string(command)]).text }
    let silent = try await run("sleep 300 >/dev/null 2>&1 & echo $! >left; echo begun; exit 3")
    #expect(silent.hasPrefix("Exit code 3\nbegun\n") && silent.contains("run_in_background"))
    #expect(try await run("(trap '' TERM; while :; do sleep 1; done) & echo $! >stubborn; echo begun").hasPrefix("begun\n"))
    // A dead one still counts as there until init has collected it.
    let survivors = """
    for name in left stubborn; do
    i=0; while kill -0 $(cat $name) 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
    kill -0 $(cat $name) 2>/dev/null && echo $name
    done; rm left stubborn
    """
    #expect(try await run(survivors) == "(no output)")
    // One that is only about to finish gets to. On a slow machine it can miss the second it has.
    var late = ""
    for _ in 0..<5 where late != "begun\nlate\n" { late = try await run("(sleep 0.3; echo late) & echo begun") }
    #expect(late == "begun\nlate\n")
}

/// Links in the project lead no further than what the user is asked about.
private func checkLinks(on commands: any RemoteCommands, in folder: String) async throws {
    let project = folder + "/links/project"
    let tools = RemoteTools(commands: commands, folder: project)
    func call(_ tool: String, _ arguments: JSONValue) async throws -> ToolResult { try await tools.call(tool, arguments) }
    _ = try await RemoteTools(commands: commands, folder: folder).call("Bash", ["command": """
    mkdir -p links/project/own/deep links/project/other links/other links/project-2; cd links
    echo secret >other/key; echo secret >project-2/key; echo fine >project/own/file
    cd project; ln -s ../other away; ln -s ../other/key key; ln -s own/file near; ln -s own/deep down; ln -s ../other/new new; ln -s ../project-2 twin
    """])
    let real = try await call("Bash", ["command": "cd ../other; pwd -P"]).text.dropLast()
    for (tool, arguments) in [
        ("Read", ["file_path": "key"]), ("Read", ["file_path": "away/key"]), ("Read", ["file_path": "away/../other/key"]),
        ("Read", ["file_path": "twin/key"]), ("LS", ["path": "away"]), ("Glob", ["pattern": "*", "path": "away"]), ("Grep", ["pattern": "s", "path": "away"]),
        ("Grep", ["pattern": "s", "path": "key"]), ("Grep", ["pattern": "s", "path": "key", "glob": "*"]), ("Edit", ["file_path": "key", "old_string": "secret", "new_string": "x"]),
        ("Write", ["file_path": "new", "content": "x"]), ("Write", ["file_path": "away/made/file", "content": "x"]),
    ] as [(String, JSONValue)] {
        let result = try await call(tool, arguments)
        #expect(result.isError && result.text.contains("leads out of the project to /") && !result.text.contains("secret"), "\(tool) \(arguments): \(result.text)")
    }
    #expect(try await call("Read", ["file_path": "key"]).text.contains("to \(real)/key."))
    #expect(try await call("Bash", ["command": "ls ../other"]).text == "key\n")
    // By its own path it is up to the user, who is asked before.
    #expect(try await call("Read", ["file_path": .string(real + "/key")]).text == "1\tsecret\n")
    #expect(try await call("Read", ["file_path": "../other/key"]).text == "1\tsecret\n")
    #expect(try await call("Read", ["file_path": "near"]).text == "1\tfine\n")
    #expect(try await call("Grep", ["pattern": "fine", "path": "near"]).text == "near")
    #expect(try await call("Write", ["file_path": "down/more/file", "content": "x"]).text.hasPrefix("Created"))
    #expect(try await call("Bash", ["command": "cat own/deep/more/file"]).text == "x")
    // Nor to where a change could make git run something, unless the path says so.
    _ = try await call("Bash", ["command": "mkdir -p own/.git/hooks; echo old >own/.git/config; ln -s own/.git hidden; ln -s own/.git/config settings; ln -s own/.git/hooks hooks; ln -s own/fresh/.git/x fresh"])
    _ = try await call("Read", ["file_path": "settings"])
    for (tool, arguments) in [
        ("Edit", ["file_path": "settings", "old_string": "old", "new_string": "x"]), ("Write", ["file_path": "hidden/new", "content": "x"]),
        ("Write", ["file_path": "hooks/../new", "content": "x"]), ("Write", ["file_path": "fresh", "content": "x"]),
    ] as [(String, JSONValue)] {
        let result = try await call(tool, arguments)
        #expect(result.isError && result.text.contains("asked about every change"), "\(tool) \(arguments): \(result.text)")
    }
    #expect(try await call("Bash", ["command": "cat own/.git/config; ls own/.git; ls -d own/fresh 2>/dev/null"]).text.hasSuffix("old\nconfig\nhooks\n"))
    #expect(try await call("Write", ["file_path": "own/.git/new", "content": "x"]).text.hasPrefix("Created"))
    _ = try await call("Bash", ["command": "rm -r own/.git hidden settings hooks fresh"])
    // Searching the project finds no more than what is in it, with git as without.
    guard try await call("Bash", ["command": "command -v git && git init -q ."]).text.hasPrefix("/") else { return }
    #expect(try await call("Grep", ["pattern": "secret|fine"]).text == "own/file")
    #expect(try await call("Grep", ["pattern": "secret|fine", "glob": "*"]).text == "own/file")
    // git still lists what was in a folder before a link took its place.
    _ = try await call("Bash", ["command": "mkdir -p data/in; echo secret >data/in/a; git add data; mv data ../moved; ln -s ../moved data"])
    #expect(try await call("Grep", ["pattern": "secret|fine"]).text == "own/file")
    #expect(try await call("Grep", ["pattern": "secret|fine", "glob": "*"]).text == "own/file")
}

/// Following the offsets of Grep has to lead past every result once, however few fit into an answer.
private func checkPages(of tools: RemoteTools) async throws {
    _ = try await tools.call("Bash", ["command": "i=1000; while [ $i -lt 1300 ]; do printf 'hit %d %0400d\\n' $i 0; i=$((i+1)); done >pages"])
    var found: [Int] = []
    var offset: Int? = 0
    while let start = offset, found.count < 1000 {
        let page = try await tools.call("Grep", ["pattern": "hit", "path": "pages", "output_mode": "content", "offset": .number(Double(start))]).text
        found += page.matches(of: #/hit (\d+) 0/#).compactMap { Int($0.output.1) }
        offset = page.firstMatch(of: /Go on with offset (\d+)/).flatMap { Int($0.output.1) }
    }
    #expect(found == Array(1000..<1300))
}

/// Every range between characters that brackets treat in some special way, against another engine.
private func checkSets(with tools: RemoteTools) async throws {
    let all = (0x21...0x7E).map { String(Character(Unicode.Scalar($0)!)) }
    _ = try await tools.call("Write", ["file_path": "characters", "content": .string(all.joined(separator: "\n") + "\n")])
    let special = ["!", "-", ".", "/", ":", "=", "[", "\\", "]", "^", "a"]
    func escaped(_ text: String) -> String { text == "a" ? text : "\\" + text }
    var patterns = [#"[\[.]"#, #"[^\[.]"#, #"[\[:]"#, #"[\[=]"#, #"[\[\]\-^]"#, #"[\^\[]"#, #"[\^\[\-]"#, #"[^\^\[]"#, #"[\w\[.]"#, #"[[:alpha:]\[:]"#, "[!-/]", #"[a\-z]"#, #"[\\w]"#, #"[\\]"#, #"[^\\\]]"#]
    for (index, low) in special.enumerated() { patterns += special[index...].map { "[\(escaped(low))-\(escaped($0)).]" } }
    for pattern in patterns {
        let regex = try NSRegularExpression(pattern: pattern)
        let expected = all.filter { regex.firstMatch(in: $0, range: NSRange(location: 0, length: 1)) != nil }
        let result = try await tools.call("Grep", ["pattern": .string(pattern), "path": "characters", "output_mode": "content", "-n": false])
        #expect(result.text == expected.map { "characters:" + $0 }.joined(separator: "\n"), "\(pattern)")
    }
}
