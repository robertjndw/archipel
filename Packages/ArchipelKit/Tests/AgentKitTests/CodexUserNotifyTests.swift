import Foundation
import TestSupport
import Testing

/// Archipel's `-c notify=...` replaces the user's own Codex `notify`, so the helper runs theirs.
/// Every test has a Codex home of its own: the real `~/.codex` is never read.
final class CodexUserNotifyTests {
    private let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "codex-notify-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    private func notify(config: String) async throws -> HookRun {
        try config.write(to: folder.appending(path: "config.toml"), atomically: true, encoding: .utf8)
        // No socket: the forwarding part has nothing to do, which is not what is tested here.
        return try await runHook(
            arguments: ["codex-notify", Fixtures.codexTurnComplete],
            environment: ["CODEX_HOME": folder.path, "PATH": "/usr/bin:/bin"]
        )
    }

    /// The program runs detached, so the file it writes shows up some time after the helper exits.
    private func contents(of file: URL, within limit: Duration = .seconds(10)) async throws -> String? {
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while clock.now < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8), !text.isEmpty { return text }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    @Test func runsTheUsersNotifyWithThePayloadLast() async throws {
        let output = folder.appending(path: "received")
        let run = try await notify(config: """
            # a comment with notify = ["nope"] in it
            model = "gpt-5"
            projects = [
              ["[not a table]", 'x'],
            ]
            description = \"\"\"
            notify = ["/usr/bin/false"]
            \"\"\"
            notify = [ # the user's notifier
              "sh", '-c',
              "printf '%s' \\"$1\\" > \(output.path)",
              "sh",
            ]

            [tui]
            notifications = true
            """)
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
        #expect(try await contents(of: output) == Fixtures.codexTurnComplete)
    }

    @Test func aHangingNotifyDoesNotHoldUpTheAgent() async throws {
        // The watchdog would end the helper at two seconds; it must not have waited that long.
        let isQuick = try await isEverQuicker(than: .seconds(1.5)) {
            let run = try await notify(config: #"notify = ["/bin/sleep", "30"]"#)
            #expect(run.status == 0)
            return run.duration
        }
        #expect(isQuick)
    }

    @Test func aMissingProgramOrAnotherTablesNotifyIsIgnored() async throws {
        #expect(try await notify(config: #"notify = ["/nonexistent/notifier"]"#).status == 0)

        let output = folder.appending(path: "profile")
        let run = try await notify(config: """
            [profiles.work]
            notify = ["sh", "-c", "echo ran > \(output.path)"]
            """)
        #expect(run.status == 0)
        #expect(try await contents(of: output, within: .seconds(1)) == nil)
    }
}
