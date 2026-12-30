@testable import AgentKit
import Foundation
import Testing

@Suite(.serialized)
struct StatusLineHookTests {
    private static let payload = #"{"session_id":"abc","workspace":{"project_dir":"/nonexistent"},"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1800003600}}}"#

    private func configDirectory(statusLine: String?) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "claude-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let statusLine {
            let settings = try JSONSerialization.data(withJSONObject: ["statusLine": ["type": "command", "command": statusLine]])
            try settings.write(to: dir.appending(path: "settings.json"))
        }
        return dir
    }

    @Test func sendsLimitsAndRunsTheUsersStatusLine() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }
        // Reads its input like a real status line, so a broken pipe would show.
        let config = try configDirectory(statusLine: #"cat | grep -q rate_limits && printf 'mine'"#)
        defer { try? FileManager.default.removeItem(at: config) }

        let sessionID = UUID()
        let run = try await runHook(
            arguments: ["statusline"],
            environment: [
                "ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path,
                "CLAUDE_CONFIG_DIR": config.path, "PATH": "/usr/bin:/bin",
            ],
            stdin: Self.payload
        )
        #expect(run.status == 0)
        #expect(String(decoding: run.stdout, as: UTF8.self) == "mine")

        let messages = await collect(1, from: server)
        #expect(messages.count == 1)
        #expect(messages.first?.sessionID == sessionID)
        #expect(messages.first?.event == nil)
        #expect(messages.first?.usage?.windows.first?.usedPercent == 42)
    }

    @Test func sendsTheContextWindowWithoutLimits() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }
        let config = try configDirectory(statusLine: nil)
        defer { try? FileManager.default.removeItem(at: config) }

        // An API key account: no limits, only the context.
        let payload = #"{"session_id":"abc","transcript_path":"/tmp/t.jsonl","model":{"id":"claude-opus-4-5","display_name":"Opus 4.5"},"context_window":{"context_window_size":200000,"total_input_tokens":122000,"used_percentage":61,"current_usage":{"input_tokens":10}}}"#
        let run = try await runHook(
            arguments: ["statusline"],
            environment: [
                "ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": socket.path,
                "CLAUDE_CONFIG_DIR": config.path, "PATH": "/usr/bin:/bin",
            ],
            stdin: payload
        )
        #expect(run.status == 0)

        let messages = await collect(1, from: server)
        #expect(messages.first?.usage == nil)
        #expect(messages.first?.context?.usedTokens == 122_000)
        #expect(messages.first?.context?.model == "Opus 4.5")
        #expect(messages.first?.context?.transcriptPath == "/tmp/t.jsonl")
    }

    @Test func printsNothingWithoutAStatusLineOfTheirOwn() async throws {
        let config = try configDirectory(statusLine: nil)
        defer { try? FileManager.default.removeItem(at: config) }
        let run = try await runHook(arguments: ["statusline"], environment: ["CLAUDE_CONFIG_DIR": config.path], stdin: Self.payload)
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
    }

    @Test func neverRunsItself() async throws {
        let config = try configDirectory(statusLine: "/somewhere/archipel-hook statusline")
        defer { try? FileManager.default.removeItem(at: config) }
        let run = try await runHook(arguments: ["statusline"], environment: ["CLAUDE_CONFIG_DIR": config.path], stdin: Self.payload)
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
    }
}
