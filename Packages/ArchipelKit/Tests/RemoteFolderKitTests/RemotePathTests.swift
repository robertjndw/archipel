import Foundation
import Testing
@testable import RemoteFolderKit

struct RemotePathTests {
    private let machine = UUID(uuidString: "0A24DDBC-AC7F-4F96-A41B-4D2D5DD6C202")!
    private let id = "0a24ddbc-ac7f-4f96-a41b-4d2d5dd6c202"

    @Test func theMachineIsInTheHostAndInThePath() throws {
        let path = try #require(RemotePath(machine: machine, absolutePath: "/home/me/repo"))
        #expect(path.url(isDirectory: false).absoluteString == "archipel-remote://\(id)/.archipel-remote/\(id)/home/me/repo")
        #expect(path.url(isDirectory: true).absoluteString == "archipel-remote://\(id)/.archipel-remote/\(id)/home/me/repo/")
    }

    @Test(arguments: [
        "/", "/home/me/repo", "/home/me/my repo", "/home/me/größe/日本語/🏝", "/home/me/cafe\u{301}", "/home/me/caf\u{E9}",
        "/a%20b/100%", "/issue #12", "/what?/x=1&y=2", "/a;b:c@d+e", "/back\\slash", "/..hidden/...", "/new\nline", "/\u{301}leading mark",
    ])
    func roundTrips(_ absolutePath: String) throws {
        let path = try #require(RemotePath(machine: machine, absolutePath: absolutePath))
        for isDirectory in [true, false] {
            let url = path.url(isDirectory: isDirectory)
            let decoded = try #require(RemotePath(url))
            #expect(decoded.machine == machine)
            // Bytes, since two spellings of an accent are equal strings and different Linux files.
            #expect(Array(decoded.absolutePath.utf8) == Array(absolutePath.utf8))
            #expect(try JSONDecoder().decode([URL].self, from: JSONEncoder().encode([url])) == [url])
        }
        // What the rest of the app does to a folder's URL has to stay decodable.
        let child = path.url(isDirectory: true).appending(path: "sub folder/50% #1?.txt")
        let parent = absolutePath == "/" ? "" : absolutePath
        #expect(RemotePath(child)?.absolutePath == parent + "/sub folder/50% #1?.txt")
        #expect(RemotePath(child.standardizedFileURL)?.absolutePath == parent + "/sub folder/50% #1?.txt")
    }

    @Test(arguments: ["", "home/me", "~/repo", "/a/../b", "/..", "/a/.", "/a//b", "//a", "/a//", "/a\0b"])
    func refusesPathsThatAreNotAbsoluteAndPlain(_ path: String) {
        #expect(RemotePath(machine: machine, absolutePath: path) == nil)
    }

    @Test(arguments: [
        "file:///home/me",
        "https://ID/.archipel-remote/ID/home/me",
        "archipel-remote://ID/home/me",
        "archipel-remote://ID/.archipel-remote/ID",
        "archipel-remote:///.archipel-remote/ID/home/me",
        "archipel-remote://not-a-machine/.archipel-remote/not-a-machine/home/me",
        // Two machines.
        "archipel-remote://ID/.archipel-remote/1b24ddbc-ac7f-4f96-a41b-4d2d5dd6c202/home/me",
        // Out of the machine's part of the path, plainly and escaped.
        "archipel-remote://ID/.archipel-remote/ID/../../etc/passwd",
        "archipel-remote://ID/.archipel-remote/ID/home/%2E%2E/me",
        "archipel-remote://ID/.archipel-remote/ID/home/..",
        "archipel-remote://ID/.archipel-remote/ID/home//me",
        "archipel-remote://ID/.archipel-remote/ID/home/./me",
        // Second spellings of a valid one.
        "archipel-remote://ID/.archipel-remote/ID/home%2Fme",
        "archipel-remote://ID/.archipel-remote/ID/%68ome/me",
        "archipel-remote://ID/.archipel-remote/IDhome/me",
        "ARCHIPEL-REMOTE://ID/.archipel-remote/ID/home/me",
        // Things that would be dropped without a word.
        "archipel-remote://ID/.archipel-remote/ID/home/me?x=1",
        "archipel-remote://ID/.archipel-remote/ID/home/me#L1",
        "archipel-remote://ID:22/.archipel-remote/ID/home/me",
        "archipel-remote://me@ID/.archipel-remote/ID/home/me",
        "archipel-remote://ID/.archipel-remote/ID/home/%00me",
        "archipel-remote://ID/.archipel-remote/ID/home/%FF",
    ])
    func refusesURLsItDidNotWrite(_ template: String) throws {
        let url = try #require(URL(string: template.replacingOccurrences(of: "ID", with: id)))
        #expect(RemotePath(url) == nil)
        // Not decoding must not turn it into something usable on this Mac.
        #expect(url.isRemote == (url.scheme?.lowercased() == "archipel-remote"))
    }

    @Test func refusesAnUppercaseMachine() throws {
        let url = try #require(URL(string: "archipel-remote://\(id.uppercased())/.archipel-remote/\(id.uppercased())/home/me"))
        #expect(RemotePath(url) == nil)
        #expect(url.isRemote)
    }

    @Test func thePathOfTheURLNamesNothingHere() throws {
        // A folder every Mac has.
        let url = try #require(RemotePath(machine: machine, absolutePath: "/usr/bin")).url(isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: url.path(percentEncoded: false)))
        #expect(throws: (any Error).self) { try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) }
    }

    @Test func tellsRemoteFromLocal() throws {
        let remote = try #require(RemotePath(machine: machine, absolutePath: "/home/me")).url(isDirectory: true)
        #expect(remote.isRemote)
        #expect(throws: RemoteFolderError()) { try remote.requireLocal() }
        // A URL rebuilt from the path has lost its scheme, and is no more local for it.
        #expect(URL(filePath: remote.path).isRemote)
        #expect(throws: RemoteFolderError()) { try RemotePath.requireLocal(path: remote.path) }

        for path in ["/home/me", "/", "/.archipel-remote-notes", "/Users/me/.archipel-remote/x", "relative"] {
            #expect(!URL(filePath: path).isRemote)
            #expect(!RemotePath.isRemote(path: path))
        }
    }

    @Test func aReportedFolderIsOnTheMachineThatWasAsked() throws {
        let base = try #require(RemotePath(machine: machine, absolutePath: "/home/me/repo")).url(isDirectory: true)
        let reported = try #require(RemotePath.folder(at: "/home/me/other tree", sameMachineAs: base))
        #expect(reported.hasDirectoryPath)
        #expect(RemotePath(reported)?.machine == machine)
        #expect(RemotePath(reported)?.absolutePath == "/home/me/other tree")
        #expect(RemotePath.folder(at: "relative", sameMachineAs: base) == nil)
        #expect(RemotePath.folder(at: "/x", sameMachineAs: URL(filePath: base.path)) == nil)
        #expect(RemotePath.folder(at: "/tmp/x", sameMachineAs: URL(filePath: "/tmp")) == URL(filePath: "/tmp/x", directoryHint: .isDirectory))
    }
}
