import Foundation
import Testing
@testable import TerminalKit

struct TerminalLinkTests {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "terminallink-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    private func touch(_ name: String, in dir: URL) throws -> URL {
        let url = dir.appending(path: name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: Data())
        return url
    }

    @Test func relativePathResolvesAgainstBase() throws {
        let dir = try makeDirectory()
        let file = try touch("Sub/foo.swift", in: dir)
        let link = TerminalLink("Sub/foo.swift", relativeTo: dir)
        #expect(link == .file(file, position: nil))
    }

    @Test func tildeExpandsToHome() throws {
        let dir = FileManager.default.homeDirectoryForCurrentUser
        let link = TerminalLink("~", relativeTo: URL(filePath: "/nonexistent"))
        #expect(link?.url.standardizedFileURL.path == dir.standardizedFileURL.path)
    }

    @Test func lineSuffixIsSplitOff() throws {
        let dir = try makeDirectory()
        let file = try touch("foo.swift", in: dir)
        #expect(TerminalLink("foo.swift:12", relativeTo: dir) == .file(file, position: .init(line: 12)))
    }

    @Test func lineAndColumnSuffix() throws {
        let dir = try makeDirectory()
        let file = try touch("foo.swift", in: dir)
        #expect(TerminalLink("foo.swift:12:4", relativeTo: dir) == .file(file, position: .init(line: 12, column: 4)))
    }

    @Test func fileNamedWithColonSuffixWins() throws {
        let dir = try makeDirectory()
        _ = try touch("foo.swift", in: dir)
        let odd = try touch("foo.swift:1", in: dir)
        #expect(TerminalLink("foo.swift:1", relativeTo: dir) == .file(odd, position: nil))
    }

    @Test func missingFileIsRefused() throws {
        let dir = try makeDirectory()
        #expect(TerminalLink("nope.swift", relativeTo: dir) == nil)
        #expect(TerminalLink("nope.swift:3", relativeTo: dir) == nil)
    }

    @Test func lineZeroIsRefused() throws {
        let dir = try makeDirectory()
        _ = try touch("foo.swift", in: dir)
        #expect(TerminalLink("foo.swift:0", relativeTo: dir) == nil)
    }

    @Test func fileURLHasNoPosition() throws {
        let dir = try makeDirectory()
        let file = try touch("foo.swift", in: dir)
        #expect(TerminalLink(file.absoluteString, relativeTo: nil) == .file(file, position: nil))
    }

    @Test func webLinkIsAccepted() {
        let url = URL(string: "https://example.com/a")!
        #expect(TerminalLink("https://example.com/a", relativeTo: nil) == .web(url))
        #expect(TerminalLink("https:///a", relativeTo: nil) == nil)
    }

    @Test func customSchemeIsRefused() {
        #expect(TerminalLink("vscode://file/etc/hosts", relativeTo: nil) == nil)
    }

    /// `evil.example` does not resolve, so a regression shows up as a refused path being looked
    /// up rather than as a mount; the expectations hold either way.
    @Test func automountsAreNeverLookedUp() throws {
        let dir = try makeDirectory()
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "share").path, withDestinationPath: "/net/evil.example/share")
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "hop").path, withDestinationPath: "share")
        for text in [
            "/net/evil.example/a.txt", "/private/net/evil.example/a.txt", "/home/someone/a.txt",
            "file:///net/evil.example/a.txt", "share/a.txt", "hop/a.txt", "share", "../../../../../../net/evil.example/a.txt",
        ] {
            #expect(TerminalLink(text, relativeTo: dir) == nil, "\(text)")
        }
        // A link that stays put is still followed.
        let file = try touch("real.txt", in: dir)
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "alias.txt").path, withDestinationPath: "real.txt")
        #expect(TerminalLink("alias.txt", relativeTo: dir) == .file(dir.appending(path: "alias.txt"), position: nil))
        #expect(TerminalLink("real.txt", relativeTo: dir) == .file(file, position: nil))
    }

    @Test func aSessionOnARefusedVolumeStillReachesItsOwnFiles() throws {
        let dir = try makeDirectory()
        _ = try touch("a.txt", in: dir)
        // With `/var` resolved, which the walk does too.
        let pointer = try #require(realpath(dir.path(percentEncoded: false), nil))
        let real = String(cString: pointer)
        free(pointer)
        let parent = (real as NSString).deletingLastPathComponent
        // Stands in for a share: its parent is refused, the session's own folder is not.
        #expect(!SafeLookup.exists(real + "/a.txt", refusing: [parent]))
        #expect(SafeLookup.exists(real + "/a.txt", refusing: [parent], allowing: [real]))
        #expect(!SafeLookup.exists(real + "/../\(UUID().uuidString)", refusing: [parent], allowing: [real]))
    }

    @Test func standardizesWithoutLookingAnythingUp() {
        #expect(SafeLookup.standardized("/private/etc/hosts") == "/private/etc/hosts")
        #expect(SafeLookup.standardized("/a/./b//../c/") == "/a/c")
        #expect(SafeLookup.standardized("/../a") == "/a")
        #expect(SafeLookup.standardized("../a/../../b") == "../../b")
    }
}
