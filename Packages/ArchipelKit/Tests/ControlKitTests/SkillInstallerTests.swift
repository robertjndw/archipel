import ControlKit
import Foundation
import Testing

/// Every test works in a folder of its own, never the real home.
private struct Home {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "skill-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func mkdir(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: true)
    }

    func skill(_ prefix: String) -> URL { url.appending(path: "\(prefix)/archipel-cli/SKILL.md") }
    func remove() { try? FileManager.default.removeItem(at: url) }
}

@Suite struct SkillInstallerTests {
    @Test func theCurrentStubIsListedAsReleased() {
        // Changing the stub without adding the new digest would make the old file look edited.
        #expect(SkillInstaller.releasedDigests.contains(SkillInstaller.currentDigest))
    }

    @Test func stubReadsLikeASkill() {
        let stub = SkillInstaller.stub
        #expect(stub.hasPrefix("---\nname: archipel-cli\ndescription: "))
        for phrase in ["worktree", "hand a task to another agent", "start claude or codex in a new worktree", "open a file in Archipel"] {
            #expect(stub.contains(phrase), "\(phrase)")
        }
        #expect(stub.contains("$ARCHIPEL_CLI"))
        #expect(stub.contains("archipel guide"))
        #expect(!stub.contains("\u{2014}") && !stub.contains("\u{2013}"))
    }

    @Test func installsForClaudeOnly() throws {
        let home = try Home()
        defer { home.remove() }
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results.count == 1)
        #expect(report.results[0].status == .installed)
        #expect(report.results[0].agents == [.claude])
        #expect(try String(contentsOf: home.skill(".claude/skills"), encoding: .utf8) == SkillInstaller.stub)
        #expect(!FileManager.default.fileExists(atPath: home.url.appending(path: ".agents").path))
        #expect(report.succeeded)
    }

    @Test func codexAndOpenCodeShareOneCopy() throws {
        let home = try Home()
        defer { home.remove() }
        let report = SkillInstaller.install(agents: [.codex, .opencode], home: home.url, environment: [:])
        #expect(report.results.count == 1)
        #expect(report.results[0].agents == [.codex, .opencode])
        #expect(FileManager.default.fileExists(atPath: home.skill(".agents/skills").path))
    }

    @Test func claudeConfigDirIsHonoured() throws {
        let home = try Home()
        defer { home.remove() }
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: ["CLAUDE_CONFIG_DIR": home.url.appending(path: "cfg").path])
        #expect(report.succeeded)
        #expect(FileManager.default.fileExists(atPath: home.skill("cfg/skills").path))
        #expect(!FileManager.default.fileExists(atPath: home.url.appending(path: ".claude").path))
    }

    @Test func detectsInstalledAgentsByTheirConfigFolders() throws {
        let home = try Home()
        defer { home.remove() }
        #expect(SkillInstaller.detectedAgents(home: home.url, environment: [:]).isEmpty)
        try home.mkdir(".claude")
        try home.mkdir(".config/opencode")
        #expect(SkillInstaller.detectedAgents(home: home.url, environment: [:]) == [.claude, .opencode])
        try home.mkdir("codex-home")
        let env = ["CODEX_HOME": home.url.appending(path: "codex-home").path]
        #expect(SkillInstaller.detectedAgents(home: home.url, environment: env) == [.claude, .codex, .opencode])
        try home.mkdir("xdg/opencode")
        let xdg = ["XDG_CONFIG_HOME": home.url.appending(path: "xdg").path]
        #expect(SkillInstaller.detectedAgents(home: home.url, environment: xdg) == [.claude, .opencode])
        #expect(SkillInstaller.configFolder(for: .claude, home: home.url, environment: ["CLAUDE_CONFIG_DIR": ""]).lastPathComponent == ".claude")
    }

    @Test func withoutAgentsInstallsForTheDetectedOnes() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude")
        try home.mkdir(".codex")
        let report = SkillInstaller.install(agents: nil, home: home.url, environment: [:])
        #expect(report.results.map(\.agents) == [[.claude], [.codex]])
        #expect(report.succeeded)
    }

    @Test func nothingFoundIsAnError() throws {
        let home = try Home()
        defer { home.remove() }
        let report = SkillInstaller.install(agents: nil, home: home.url, environment: [:])
        #expect(report.results.isEmpty)
        #expect(report.problem != nil)
        #expect(!report.succeeded)
    }

    @Test func secondRunIsUpToDate() throws {
        let home = try Home()
        defer { home.remove() }
        _ = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results[0].status == .upToDate)
        #expect(report.succeeded)
    }

    @Test func anEditedFileIsLeftAlone() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude/skills/archipel-cli")
        try "my own notes".write(to: home.skill(".claude/skills"), atomically: true, encoding: .utf8)
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results[0].status == .leftAlone)
        #expect(!report.succeeded)
        #expect(try String(contentsOf: home.skill(".claude/skills"), encoding: .utf8) == "my own notes")
    }

    @Test func aTrailingNewlineCountsAsEdited() throws {
        let home = try Home()
        defer { home.remove() }
        _ = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        let file = home.skill(".claude/skills")
        try (SkillInstaller.stub + "\n").write(to: file, atomically: true, encoding: .utf8)
        #expect(SkillInstaller.install(agents: [.claude], home: home.url, environment: [:]).results[0].status == .leftAlone)
    }

    @Test func aSymlinkedFileIsNotWrittenThrough() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude/skills/archipel-cli")
        let target = home.url.appending(path: "elsewhere.md")
        try "keep".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: home.skill(".claude/skills"), withDestinationURL: target)
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results[0].status == .leftAlone)
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
    }

    @Test func aSymlinkedFolderIsNotWrittenThrough() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude/skills")
        try home.mkdir("elsewhere")
        try FileManager.default.createSymbolicLink(
            at: home.url.appending(path: ".claude/skills/archipel-cli"), withDestinationURL: home.url.appending(path: "elsewhere")
        )
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results[0].status == .leftAlone)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.url.appending(path: "elsewhere").path).isEmpty)
    }

    @Test func aFileWhereTheFolderShouldBeIsLeftAlone() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude/skills")
        try "x".write(to: home.url.appending(path: ".claude/skills/archipel-cli"), atomically: true, encoding: .utf8)
        #expect(SkillInstaller.install(agents: [.claude], home: home.url, environment: [:]).results[0].status == .leftAlone)
    }

    @Test func aDirectoryAtTheFilePathIsLeftAlone() throws {
        let home = try Home()
        defer { home.remove() }
        try home.mkdir(".claude/skills/archipel-cli/SKILL.md")
        #expect(SkillInstaller.install(agents: [.claude], home: home.url, environment: [:]).results[0].status == .leftAlone)
    }

    @Test func anUnwritableFolderIsReportedAsFailed() throws {
        let home = try Home()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.url.appending(path: ".claude").path)
            home.remove()
        }
        try home.mkdir(".claude")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: home.url.appending(path: ".claude").path)
        let report = SkillInstaller.install(agents: [.claude], home: home.url, environment: [:])
        #expect(report.results[0].status == .failed)
    }

    @Test func resultsEncodeAsJSON() throws {
        let report = SkillInstallReport(results: [.init(agents: [.claude], path: "/p", status: .upToDate)], problem: nil)
        #expect(CommandOutput.json(report).contains("\"up-to-date\""))
    }
}
