import ControlKit
import Foundation
import Testing

/// Every test works in a folder of its own, never the real home.
private struct Sandbox {
    let home: URL
    let target: URL

    init() throws {
        home = FileManager.default.temporaryDirectory.appending(path: "cmdlink-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        target = home.appending(path: "Library/Application Support/Archipel/bin/archipel")
    }

    var installer: CommandLinkInstaller { CommandLinkInstaller(home: home, target: target) }
    var link: String { installer.link.path }
    func remove() { try? FileManager.default.removeItem(at: home) }

    func makeFolder() throws {
        try FileManager.default.createDirectory(at: installer.folder, withIntermediateDirectories: true)
    }
    func symlink(to destination: String) throws {
        try makeFolder()
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: destination)
    }
    func destination() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: link) }
}

@Suite struct CommandLinkInstallerTests {
    @Test func nothingThereMeansNotInstalled() throws {
        let box = try Sandbox(); defer { box.remove() }
        #expect(box.installer.status() == .notInstalled)
    }

    @Test func installCreatesTheFolderAndTheLink() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install()
        #expect(box.destination() == box.target.path)
        #expect(box.installer.status() == .installed)
    }

    @Test func installingTwiceChangesNothing() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install()
        try box.installer.install()
        #expect(box.installer.status() == .installed)
        let entries = try FileManager.default.contentsOfDirectory(atPath: box.installer.folder.path)
        #expect(entries == ["archipel"])
    }

    @Test func aDanglingLinkToOurTargetCountsAsInstalled() throws {
        let box = try Sandbox(); defer { box.remove() }
        // The target does not exist in the sandbox.
        try box.symlink(to: box.target.path)
        #expect(box.installer.status() == .installed)
    }

    @Test func aRegularFileIsNeverReplaced() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.makeFolder()
        try Data("mine".utf8).write(to: box.installer.link)
        guard case .occupied = box.installer.status() else { Issue.record("expected occupied"); return }
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.install() }
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.uninstall() }
        #expect(try String(contentsOf: box.installer.link, encoding: .utf8) == "mine")
    }

    @Test func aDirectoryIsLeftAlone() throws {
        let box = try Sandbox(); defer { box.remove() }
        try FileManager.default.createDirectory(atPath: box.link, withIntermediateDirectories: true)
        guard case .occupied = box.installer.status() else { Issue.record("expected occupied"); return }
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.install() }
        #expect(FileManager.default.fileExists(atPath: box.link))
    }

    @Test func aLinkToSomethingElseIsLeftAlone() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.symlink(to: "/usr/local/bin/archipel")
        guard case .occupied = box.installer.status() else { Issue.record("expected occupied"); return }
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.install() }
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.uninstall() }
        #expect(box.destination() == "/usr/local/bin/archipel")
    }

    @Test func aLinkToAnotherBuildIsRepointedOnInstall() throws {
        let box = try Sandbox(); defer { box.remove() }
        let other = "/Users/someone/Library/Application Support/Archipel Dev/bin/archipel"
        try box.symlink(to: other)
        #expect(box.installer.status() == .otherBuild(other))
        try box.installer.install()
        #expect(box.destination() == box.target.path)
    }

    @Test func aLinkToAnotherBuildIsNotRemoved() throws {
        let box = try Sandbox(); defer { box.remove() }
        let other = "/Users/someone/Library/Application Support/Archipel/bin/archipel"
        try box.symlink(to: other)
        #expect(throws: CommandLinkInstaller.Failure.self) { try box.installer.uninstall() }
        #expect(box.destination() == other)
    }

    @Test func similarLookingPathsAreNotOtherBuilds() throws {
        let box = try Sandbox(); defer { box.remove() }
        for path in [
            "/Users/someone/Library/Application Support/Other/bin/archipel",
            "/Users/someone/Library/Application Support/Archipel/bin/archipel-hook",
            "/Users/someone/Archipel/bin/archipel",
        ] {
            try? FileManager.default.removeItem(atPath: box.link)
            try box.symlink(to: path)
            guard case .occupied = box.installer.status() else { Issue.record("expected occupied for \(path)"); return }
        }
    }

    @Test func uninstallRemovesOurLinkOnly() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.install()
        let neighbour = box.installer.folder.appending(path: "other")
        try Data("x".utf8).write(to: neighbour)
        try box.installer.uninstall()
        #expect(box.installer.status() == .notInstalled)
        #expect(FileManager.default.fileExists(atPath: neighbour.path))
    }

    @Test func uninstallWithoutALinkIsQuiet() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.installer.uninstall()
    }

    @Test func installLeavesNoTemporaryLinksBehind() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.symlink(to: "/Users/x/Library/Application Support/Archipel Dev/bin/archipel")
        try box.installer.install()
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.installer.folder.path) == ["archipel"])
    }

    @Test func pathDetection() throws {
        let box = try Sandbox(); defer { box.remove() }
        let dir = box.installer.folder.path
        #expect(box.installer.isOnPATH("/usr/bin:\(dir):/bin"))
        #expect(box.installer.isOnPATH("\(dir)/"))
        #expect(box.installer.isOnPATH("/usr/bin:~/.local/bin"))
        #expect(!box.installer.isOnPATH("/usr/bin:/bin"))
        #expect(!box.installer.isOnPATH(""))
        #expect(!box.installer.isOnPATH("\(dir)-other:/usr/bin"))
    }
}
