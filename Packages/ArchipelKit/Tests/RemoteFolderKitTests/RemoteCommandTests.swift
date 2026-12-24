import Foundation
import Testing
import TestSupport
@testable import RemoteFolderKit

struct RemoteCommandTests {
    @Test func aMachineWithoutARunnerIsNotConnected() async throws {
        await #expect(throws: RemoteCommandError.notConnected) {
            try await RemoteCommandRunners.run(RemoteCommand(["true"], timeout: nil), on: UUID())
        }
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteFolderListing.list(on: UUID()) }
        await #expect(throws: RemoteCommandError.notConnected) { try await RemoteLoginShell.locate(["git"], on: UUID()) }
        #expect(await RemoteCommandRunners.searchPATH(on: UUID(), waiting: true) == nil)
    }

    @Test func theSearchPATHIsAskedForOncePerRegistration() async throws {
        let machine = try await PretendMachine()
        try await machine.sh(#"echo 'export PATH="$HOME/mine:$PATH"' > .profile"#)
        async let first = RemoteCommandRunners.searchPATH(on: machine.id, waiting: true)
        async let second = RemoteCommandRunners.searchPATH(on: machine.id, waiting: true)
        #expect(await first?.hasPrefix(machine.home + "/mine:") == true)
        #expect(await second == first)
        #expect(await RemoteCommandRunners.searchPATH(on: machine.id, waiting: false) == first)
        #expect(machine.commands.count == 1)
        machine.connect()
        #expect(await RemoteCommandRunners.searchPATH(on: machine.id, waiting: true) == first)
        #expect(machine.commands.count == 2)
    }

    @Test(arguments: ["/", "/home/me/my repo", "/home/me/größe/日本語", "/a%20b/100%", "/x #1?y", "/new\nline", "/\u{301}leading", "/.archipel-remote/x"])
    func pathsOfURLsAreTranslatedForTheirOwnMachineOnly(_ path: String) throws {
        let machine = UUID()
        let place = try #require(RemotePath(machine: machine, absolutePath: path))
        for text in [place.url(isDirectory: true).path, place.url(isDirectory: false).path(percentEncoded: false)] {
            #expect(try RemotePath.argument(text, on: machine).utf8.elementsEqual(path.utf8))
            #expect(throws: RemoteFolderError()) { try RemotePath.argument(text, on: UUID()) }
        }
        #expect(try RemotePath.argument("/home/me", on: machine) == "/home/me")
        #expect(try RemotePath.argument("--force", on: machine) == "--force")
    }

    @Test(arguments: ["/.archipel-remote", "/.archipel-remote/", "/.archipel-remote/x/home", "/.archipel-remote/ID/a/../b", "/.archipel-remote/UPPER/a"])
    func whatOnlyLooksLikeAPathOfAURLIsRefused(_ template: String) {
        let machine = UUID()
        let text = template.replacing("ID", with: machine.uuidString.lowercased()).replacing("UPPER", with: machine.uuidString)
        #expect(throws: RemoteFolderError()) { try RemotePath.argument(text, on: machine) }
    }

    @Test func tellsMachinesApart() throws {
        let decoy = try RemoteDecoy()
        let other = try #require(RemotePath(machine: UUID(), absolutePath: "/x")).url(isDirectory: true)
        #expect(RemotePath.areOnSameMachine(decoy.local, URL(filePath: "/x")))
        #expect(RemotePath.areOnSameMachine(decoy.remote, decoy.remote.appending(path: "x")))
        #expect(!RemotePath.areOnSameMachine(decoy.remote, decoy.local))
        #expect(!RemotePath.areOnSameMachine(decoy.remote, other))
        #expect(!RemotePath.areOnSameMachine(decoy.remote, URL(filePath: decoy.remote.path)))
    }
}
