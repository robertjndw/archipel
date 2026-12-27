import Foundation
import RemoteFolderKit
import Testing
import TestSupport

struct RemoteRealPathsTests {
    let machine: PretendMachine

    init() async throws {
        machine = try await PretendMachine()
        try await machine.sh(#"""
            mkdir -p repo/src outside 'repo/a b'; echo x > repo/file; echo x > outside/secret
            ln -s ../outside repo/out; ln -s src repo/in; ln -s /nowhere repo/dangling; ln -s ../outside/secret repo/filelink; ln -s repo alias
            """#)
    }

    /// Paths below the home folder, as names below it. The machine's own symlinks above it don't matter.
    private func resolve(_ paths: String...) async throws -> [String?] {
        let home = machine.home.split(separator: "/").map(String.init)
        return try await RemoteRealPaths.resolve(paths.map { "\(machine.home)/\($0)" }, on: machine.id).map { names in
            names.map { names in
                #expect(names.starts(with: home))
                return names.dropFirst(home.count).joined(separator: "/")
            }
        }
    }

    @Test func followsWhatTheKernelWouldFollow() async throws {
        #expect(try await resolve("repo", "repo/", "repo/file", "repo/new", "repo/new/deep/er", "repo/a b/x", "repo/./src//y") == [
            "repo", "repo", "repo/file", "repo/new", "repo/new/deep/er", "repo/a b/x", "repo/src/y",
        ])
        #expect(try await resolve("repo/out/x", "repo/in/x", "alias/file", "repo/out") == ["outside/x", "repo/src/x", "repo/file", "outside"])
        #expect(machine.commands.count == 2)
    }

    @Test func whatIsUncertainIsNotAnswered() async throws {
        #expect(try await resolve("repo/dangling", "repo/dangling/x", "repo/filelink", "repo/file/x", "repo/out/../file", "repo/file") == [nil, nil, nil, nil, nil, "repo/file"])
        let odd = try await RemoteRealPaths.resolve(["relative", "~/x", "", "/", machine.url("repo").path, "$(touch x)"], on: machine.id)
        #expect(odd == [nil, nil, nil, [], nil, nil])
        try await machine.sh("mkdir -p closed/in; chmod 000 closed")
        // Root may go in everywhere, as in a container.
        if try await machine.sh("id -u") != "0\n" { #expect(try await resolve("closed/in/x") == [nil]) }
        try await machine.sh("chmod 700 closed")
    }

    @Test func aMachineThatAnswersSomethingElseIsNotBelieved() async throws {
        for answer in ["", "=/a", "=/a\0=/b\0", "\0\0"] {
            let id = ScriptedMachine.register { _ in .printed(answer) }
            await #expect(throws: RemoteCommandError.unexpectedAnswer) { _ = try await RemoteRealPaths.resolve(["/a"], on: id) }
        }
        let id = ScriptedMachine.register { _ in .printed("a/b\0=b\0=\u{0}") }
        #expect(try await RemoteRealPaths.resolve(["/a", "/b", "/c"], on: id) == [nil, nil, nil])
    }
}
