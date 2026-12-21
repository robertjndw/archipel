import Foundation
import Testing
@testable import SandboxKit

struct SandboxProfileTests {
    @Test func theTextDeniesWritesFirstAndAllowsTheRulesAfter() {
        let profile = SandboxProfile(rules: SandboxRules(writable: [
            .subpath("/Users/me/work"),
            .literal("/dev/null"),
            .regex("^/dev/ttys[0-9]+$"),
        ]))
        #expect(profile.text == """
            (version 1)
            (allow default)
            (deny file-write*)
            (allow file-write*
                (subpath "/Users/me/work")
                (literal "/dev/null")
                (regex "^/dev/ttys[0-9]+$"))

            """)
    }

    @Test func quotesAndBackslashesAreEscaped() {
        let profile = SandboxProfile(rules: SandboxRules(writable: [.subpath(#"/a "b" \c"#)]))
        #expect(profile.text.contains(#"(subpath "/a \"b\" \\c")"#))
    }

    @Test func duplicatesAreDroppedKeepingTheFirst() {
        let rules = SandboxRules(writable: [.subpath("/a"), .literal("/b"), .subpath("/a")])
        let text = SandboxProfile(rules: rules).text
        #expect(text.components(separatedBy: #"(subpath "/a")"#).count == 2)
        #expect(text.range(of: "/a")!.lowerBound < text.range(of: "/b")!.lowerBound)
    }

    @Test func mergingKeepsOrderAndDropsDuplicates() {
        let first = SandboxRules(writable: [.subpath("/a"), .subpath("/b")])
        let second = SandboxRules(writable: [.subpath("/b"), .literal("/c"), .subpath("/a")])
        #expect(first.merging(second).writable == [.subpath("/a"), .subpath("/b"), .literal("/c")])
    }

    @Test func aPathThatCannotBeWrittenSafelyIsDropped() {
        let rules = SandboxRules(writable: [
            .subpath("/a\n(allow file-write*)"),
            .literal("/b\0c"),
            .regex("^/x\r$"),
            .subpath("relative/path"),
            .subpath("/kept"),
        ])
        let text = SandboxProfile(rules: rules).text
        #expect(text.contains(#"(subpath "/kept")"#))
        #expect(!text.contains("/a"))
        #expect(!text.contains("/b"))
        #expect(!text.contains("/x"))
        #expect(!text.contains("relative"))
    }

    // An empty `(allow file-write*)` allows every write; with nothing allowed the clause must go.
    @Test func noWritableRuleLeavesNoAllowClause() {
        let empty = SandboxProfile(rules: SandboxRules()).text
        let allDropped = SandboxProfile(rules: SandboxRules(writable: [.subpath("/a\nb")])).text
        for text in [empty, allDropped] {
            #expect(text == "(version 1)\n(allow default)\n(deny file-write*)\n")
        }
    }

    @Test func deniedSocketsComeLastAsNetworkDenies() {
        let rules = SandboxRules(writable: [.subpath("/w")], deniedSockets: [.literal("/s/control.sock"), .literal("/s/control.sock")])
        #expect(SandboxProfile(rules: rules).text == """
            (version 1)
            (allow default)
            (deny file-write*)
            (allow file-write*
                (subpath "/w"))
            (deny network-outbound (literal "/s/control.sock"))

            """)
    }

    // Dropping a deny the way a writable rule is dropped would allow the connection.
    @Test func aDeniedSocketThatCannotBeWrittenDeniesEveryUnixSocket() {
        let text = SandboxProfile(rules: SandboxRules(deniedSockets: [.literal("/s/a\nb.sock")])).text
        #expect(text.hasSuffix("(deny file-write*)\n(deny network-outbound (remote unix-socket))\n"))
        #expect(!text.contains("a\nb"))
    }

    @Test func mergingKeepsDeniedSocketsOfBoth() {
        let first = SandboxRules(writable: [.subpath("/a")], deniedSockets: [.literal("/s/one")])
        let second = SandboxRules(deniedSockets: [.literal("/s/two"), .literal("/s/one")])
        #expect(first.merging(second) == SandboxRules(writable: [.subpath("/a")], deniedSockets: [.literal("/s/one"), .literal("/s/two")]))
    }

    @Test func tmpResolvesToItsRealPath() {
        #expect(SandboxPath.resolvedPath(URL(filePath: "/tmp")) == "/private/tmp")
        #expect(SandboxPath.subpath(resolving: URL(filePath: "/tmp/")) == .subpath("/private/tmp"))
    }

    @Test func aMissingPathResolvesItsDeepestExistingAncestor() {
        let missing = "SandboxKitTests-missing-\(UUID().uuidString)"
        #expect(
            SandboxPath.resolvedPath(URL(filePath: "/tmp/\(missing)/a/b/"))
                == "/private/tmp/\(missing)/a/b"
        )
        #expect(
            SandboxPath.resolvedPath(URL(filePath: "/tmp/\(missing)/a/../b/./c"))
                == "/private/tmp/\(missing)/b/c"
        )
        let temp = FileManager.default.temporaryDirectory.appending(path: "\(missing)/x")
        #expect(SandboxPath.literal(resolving: temp) == .literal(SandboxPath.resolvedPath(temp)))
        #expect(SandboxPath.resolvedPath(temp).hasPrefix("/private/var/"))
        #expect(SandboxPath.resolvedPath(temp).hasSuffix("/\(missing)/x"))
    }

    @Test func regexEscapingCoversEveryMetacharacter() {
        #expect(SandboxPath.regexEscaped("/Users/a.b+c (1)/[x]{2}|y?*^$\\") == #"/Users/a\.b\+c \(1\)/\[x\]\{2\}\|y\?\*\^\$\\"#)
        let rule = SandboxPath.regex("^" + SandboxPath.regexEscaped("/Users/a.b") + "/\\.config(/.*)?$")
        #expect(rule.filter == #"(regex "^/Users/a\\.b/\\.config(/.*)?$")"#)
    }

    @Test func worktreeRulesListTheWorktreeGitTempAndDevicesInOrder() {
        let rules = SandboxProfile.worktreeRules(
            worktree: URL(filePath: "/tmp/wt"),
            gitDirectory: URL(filePath: "/tmp/repo/.git"),
            temporaryDirectories: [URL(filePath: "/tmp/scratch"), URL(filePath: "/tmp/wt")]
        )
        #expect(Array(rules.writable.prefix(3)) == [
            .subpath("/private/tmp/wt"),
            .subpath("/private/tmp/repo/.git"),
            .subpath("/private/tmp/scratch"),
        ])
        #expect(Array(rules.writable.dropFirst(3)) == SandboxProfile.terminalDevices)

        let withoutGit = SandboxProfile.worktreeRules(worktree: URL(filePath: "/tmp/wt"), gitDirectory: nil, temporaryDirectories: [])
        #expect(withoutGit.writable == [.subpath("/private/tmp/wt")] + SandboxProfile.terminalDevices)
    }

    @Test func userTemporaryDirectoriesAreRealExistingFolders() {
        let directories = SandboxProfile.userTemporaryDirectories
        #expect(directories.count == 2)
        for directory in directories {
            let path = directory.path(percentEncoded: false)
            #expect(path.hasPrefix("/private/var/folders/"))
            #expect(SandboxPath.resolvedPath(directory) == SandboxPath.resolvedPath(path))
            #expect(FileManager.default.fileExists(atPath: path))
        }
    }

    @Test func writeCreatesTheFolderAndTheProfileFile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "SandboxProfileTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = SandboxProfile(rules: SandboxRules(writable: [.subpath("/a")]))
        let url = try profile.write(to: root.appending(path: "nested/profiles"), name: "agent")
        #expect(url.lastPathComponent == "agent.sb")
        #expect(try String(contentsOf: url, encoding: .utf8) == profile.text)

        #expect(throws: SandboxProfileError.invalidName("../escape")) {
            try profile.write(to: root, name: "../escape")
        }
        #expect(throws: SandboxProfileError.invalidName("")) {
            try profile.write(to: root, name: "")
        }
    }

    @Test func wrapArgumentsRunTheCommandUnderTheProfile() {
        let arguments = SandboxWrap.arguments(
            profile: URL(filePath: "/p/with space/agent.sb"),
            executable: "/usr/bin/env",
            arguments: ["-i", "a b"]
        )
        #expect(arguments == ["-f", "/p/with space/agent.sb", "--", "/usr/bin/env", "-i", "a b"])
    }
}
