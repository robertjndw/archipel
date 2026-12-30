import ControlKit
import Foundation
import Testing
import TestSupport

private final class BundleToken {}

/// `swift test` builds the executable next to the test bundle, so look there.
private func cliURL() throws -> URL {
    let candidates = [Bundle(for: BundleToken.self), Bundle.main].map {
        $0.bundleURL.deletingLastPathComponent().appending(path: "archipel-cli")
    }
    return try #require(
        candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) },
        "archipel-cli not found next to the test bundle"
    )
}

private func run(_ arguments: [String], environment: [String: String] = [:]) async throws -> ProcessOutput {
    var env = ["PATH": "/usr/bin:/bin"]
    env.merge(environment) { $1 }
    return try await runProcess(try cliURL(), arguments, environment: env)
}

private func stderrText(_ output: ProcessOutput) -> String {
    String(decoding: output.stderr, as: UTF8.self)
}

private let noSocket = "/tmp/archipel-cli-test-\(UUID().uuidString.prefix(8)).sock"

/// The built binary, for what only a real process shows: exit codes and which stream gets what.
@Suite struct CommandRunTests {
    @Test func helpGoesToStdoutWithExitZero() async throws {
        for arguments in [["--help"], ["-h"], ["worktree", "create", "--help"], ["session", "-h"]] {
            let output = try await run(arguments)
            #expect(output.status == 0, "\(arguments)")
            #expect(output.text.contains("Usage:") || output.text.contains("archipel -"))
            #expect(output.stderr.isEmpty)
        }
        #expect(try await run(["--help"]).text.contains("worktree create"))
    }

    @Test func versionNamesTheProtocol() async throws {
        let output = try await run(["--version"])
        #expect(output.status == 0)
        #expect(output.text == "archipel (control protocol \(ControlProtocol.version))")
    }

    @Test func guidePrintsTheMarkdownGuide() async throws {
        let output = try await run(["guide"])
        #expect(output.status == 0)
        #expect(output.stderr.isEmpty)
        #expect(output.text == CommandHelp.guide)
        #expect(output.text.hasPrefix("# Archipel command line"))
    }

    @Test func usageErrorsExitTwoOnStderr() async throws {
        let output = try await run(["worktree", "create", "--bogus"])
        #expect(output.status == 2)
        #expect(output.stdout.isEmpty)
        #expect(stderrText(output).hasPrefix("archipel: unknown flag --bogus"))
        #expect(stderrText(output).contains("archipel worktree create --help"))
        #expect(try await run([]).status == 2)
    }

    @Test func usageErrorsInJSONModeStayOffStderr() async throws {
        let output = try await run(["status", "--json", "--bogus"])
        #expect(output.status == 2)
        #expect(output.stderr.isEmpty)
        #expect(output.text.contains("\"error\""))
    }

    @Test func unreachableExitsThree() async throws {
        let output = try await run(["status"], environment: [ControlProtocol.socketVariable: noSocket])
        #expect(output.status == 3)
        #expect(output.stdout.isEmpty)
        #expect(stderrText(output).contains("isn't running"))
        #expect(stderrText(output).contains("Settings > General"))
    }

    @Test func unreachableInJSONMode() async throws {
        let output = try await run(["status", "--json"], environment: [ControlProtocol.socketVariable: noSocket])
        #expect(output.status == 3)
        #expect(output.stderr.isEmpty)
        #expect(output.text.contains("\"message\""))
    }

    @Test func anEmptySocketVariableIsUnreachableAndDoesNotFallBack() async throws {
        let support = FileManager.default.temporaryDirectory.appending(path: "cli-\(UUID().uuidString)").path
        let output = try await run(["status"], environment: [ControlProtocol.socketVariable: "", "ARCHIPEL_SUPPORT_DIR": support])
        #expect(output.status == 3)
        #expect(stderrText(output).contains("isn't running"))
    }

    @Test func missingFilesAreRefusedBeforeAnythingIsSent() async throws {
        // Exit 2 and not 3, although no socket exists: the check comes first.
        let output = try await run(["open", "/nonexistent/file.swift"], environment: [ControlProtocol.socketVariable: noSocket])
        #expect(output.status == 2)
        #expect(stderrText(output).contains("no such file"))
    }

    @Test func skillInstallWritesIntoTheNamedConfigFolder() async throws {
        let config = FileManager.default.temporaryDirectory.appending(path: "cfg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: config) }
        let first = try await run(["skill", "install", "--agent", "claude"], environment: ["CLAUDE_CONFIG_DIR": config.path])
        #expect(first.status == 0)
        #expect(try String(contentsOf: config.appending(path: "skills/archipel-cli/SKILL.md"), encoding: .utf8) == SkillInstaller.stub)
        let second = try await run(["skill", "install", "--agent", "claude", "--json"], environment: ["CLAUDE_CONFIG_DIR": config.path])
        #expect(second.status == 0)
        #expect(second.text.contains("up-to-date"))
    }
}

/// The same runner with a fake app, for replies the real socket would take a server to produce.
@Suite struct CommandRunnerTests {
    private func outcome(
        _ arguments: [String],
        environment: [String: String] = [:],
        send: @escaping @Sendable (ControlRequest, String) throws -> ControlResponse
    ) -> CommandOutcome {
        CommandRunner.run(CommandRunEnvironment(
            arguments: arguments, workingDirectory: "/work", homeDirectory: "/Users/me", environment: environment,
            supportFolder: "Archipel Dev", readStandardInput: { "" }, pathKind: { _ in .missing }, send: send
        ))
    }

    @Test func versionNamesTheAppItCameWith() {
        let run = CommandRunner.run(CommandRunEnvironment(
            arguments: ["--version"], workingDirectory: "/", homeDirectory: "/Users/me", environment: [:], supportFolder: "Archipel",
            appVersion: "1.4.2", readStandardInput: { "" }, pathKind: { _ in .missing }, send: { _, _ in throw ControlClientError.unreachable }
        ))
        #expect(run.stdout == "archipel 1.4.2 (control protocol \(ControlProtocol.version))\n")
    }

    @Test func socketLookupOrder() {
        let home = "/Users/me"
        #expect(CommandRunner.socketPath(environment: [ControlProtocol.socketVariable: "/a.sock", "ARCHIPEL_SUPPORT_DIR": "/s"], homeDirectory: home, supportFolder: "Archipel") == "/a.sock")
        #expect(CommandRunner.socketPath(environment: [ControlProtocol.socketVariable: "", "ARCHIPEL_SUPPORT_DIR": "/s"], homeDirectory: home, supportFolder: "Archipel") == nil)
        #expect(CommandRunner.socketPath(environment: ["ARCHIPEL_SUPPORT_DIR": "/s"], homeDirectory: home, supportFolder: "Archipel") == "/s/control.sock")
        #expect(CommandRunner.socketPath(environment: [:], homeDirectory: home, supportFolder: "Archipel Dev")
            == "/Users/me/Library/Application Support/Archipel Dev/control.sock")
    }

    @Test func sendsTheRequestWithTheWorkingDirectoryToTheChosenSocket() {
        let seen = LockedBox<(ControlRequest, String)?>(nil)
        let result = outcome(["status"], environment: [ControlProtocol.socketVariable: "/x.sock"]) { request, path in
            seen.value = (request, path)
            return ControlResponse(result: ControlResult(opened: "ok"))
        }
        #expect(result.exitCode == 0)
        #expect(seen.value?.0 == ControlRequest(workingDirectory: "/work", command: .status))
        #expect(seen.value?.1 == "/x.sock")
    }

    @Test func refusalsGoToStderrWithCandidates() {
        let result = outcome(["worktree", "rm", "x"]) { _, _ in
            ControlResponse(error: ControlError("two match", candidates: ["/a", "/b"]))
        }
        #expect(result == CommandOutcome(exitCode: 1, stdout: "", stderr: "archipel: two match\n  /a\n  /b\n"))
    }

    @Test func refusalsInJSONModeGoToStdout() {
        let result = outcome(["worktree", "rm", "x", "--json"]) { _, _ in ControlResponse(error: ControlError("no", candidates: ["/a"])) }
        #expect(result.exitCode == 1)
        #expect(result.stderr.isEmpty)
        #expect(result.stdout == CommandOutput.errorJSON("no", candidates: ["/a"]) + "\n")
    }

    @Test func warningsGoToStderrAndResultToStdout() {
        let result = outcome(["worktree", "create"]) { _, _ in
            ControlResponse(result: ControlResult(opened: "x", warnings: ["fetch failed"]))
        }
        #expect(result.exitCode == 0)
        #expect(result.stdout == "Opened x\n")
        #expect(result.stderr == "archipel: warning: fetch failed\n")
    }

    @Test func jsonModePrintsTheResultOnly() {
        let result = outcome(["status", "--json"]) { _, _ in ControlResponse(result: ControlResult(opened: "x", warnings: ["w"])) }
        #expect(result.stderr.isEmpty)
        #expect(result.stdout == CommandOutput.json(ControlResult(opened: "x", warnings: ["w"])) + "\n")
    }

    @Test func connectionProblemsExitThreeWithTheirOwnWords() {
        let denied = outcome(["status"]) { _, _ in throw ControlClientError.denied }
        #expect(denied.exitCode == 3)
        #expect(denied.stderr.contains("sandbox"))
        #expect(denied.stderr.contains("permission to leave"))
        let dropped = outcome(["status"]) { _, _ in throw ControlClientError.disconnected }
        #expect(dropped.exitCode == 3)
        #expect(dropped.stderr.contains("unknown"))
        #expect(dropped.stderr.contains("worktree list"))
        let unreachable = outcome(["status"]) { _, _ in throw ControlClientError.unreachable }
        #expect(unreachable.exitCode == 3)
        #expect(unreachable.stderr.contains("Settings > General"))
        let unreadable = outcome(["status"]) { _, _ in throw ControlClientError.unreadableReply }
        #expect(unreadable.exitCode == 1)
    }

    @Test func anEmptySocketVariableNeverReachesTheClient() {
        let called = LockedBox(false)
        let result = outcome(["status"], environment: [ControlProtocol.socketVariable: ""]) { _, _ in
            called.value = true
            return ControlResponse(result: ControlResult())
        }
        #expect(result.exitCode == 3)
        #expect(!called.value)
    }

    @Test func hostileTextIsCleanedInErrorsToo() {
        let result = outcome(["status"]) { _, _ in ControlResponse(error: ControlError("bad\u{1B}[31m")) }
        #expect(result.stderr == "archipel: bad?[31m\n")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

@Suite struct GuideTests {
    @Test func guideIsCompleteAndShort() {
        let guide = CommandHelp.guide
        #expect(guide.split(separator: "\n", omittingEmptySubsequences: false).count < 120)
        for needle in [
            "status", "worktree list", "worktree create", "worktree remove", "session list", "session start", "open ",
            "--focus", "--force", "<<'EOF'", "permission", "trust", "git worktree", "exit codes",
        ] {
            #expect(guide.contains(needle), "\(needle)")
        }
        #expect(guide.contains("cannot send a message to"))
        // Every reason `WorktreeRemovalCheck` refuses for, in both places that promise the list.
        for text in [guide, CommandHelp.text(for: "worktree remove") ?? ""] {
            let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            for reason in ["uncommitted changes", "unsaved editor buffers", "work in flight", "still running in a terminal", "orchestrator run"] {
                #expect(words.contains(reason), "\(reason)")
            }
        }
    }

    @Test func noPageUsesLongDashes() {
        let pages = ["", "status", "worktree", "worktree list", "worktree create", "worktree remove", "session", "session list", "session start", "open", "guide", "skill", "skill install"]
        for page in pages {
            let text = CommandHelp.text(for: page)
            #expect(text != nil, "\(page)")
            #expect(text?.contains("\u{2014}") == false && text?.contains("\u{2013}") == false)
        }
        #expect(!CommandHelp.guide.contains("\u{2014}") && !CommandHelp.guide.contains("\u{2013}"))
    }
}
