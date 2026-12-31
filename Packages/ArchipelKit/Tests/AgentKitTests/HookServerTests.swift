@testable import AgentKit
import ArchipelCore
import Foundation
import TestSupport
import Testing

@Suite(.serialized)
struct HookServerTests {
    @Test func claudeHookThroughRealBinary() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let attributes = try FileManager.default.attributesOfItem(atPath: socket.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.int16Value == 0o600)

        let sessionID = UUID()
        let run = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.permissionRequest
        )
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)

        let messages = await collect(1, from: server)
        #expect(messages == [HookMessage(
            sessionID: sessionID,
            event: .attentionRequested(.permission, message: "Bash: rm -rf node_modules"),
            agentSessionID: Fixtures.claudeSessionID,
            transcriptPath: "/Users/me/.claude/projects/x/4f0c.jsonl",
            source: "claude"
        )])
    }

    @Test func genericEventModeRoutesBySourceThroughTheRegistry() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient, registry: AgentRegistry(adapters: [EchoAdapter(), ClaudeAdapter()]))
        try server.start()
        defer { server.stop() }

        let sessionID = UUID()
        let run = try await runHook(
            arguments: ["event", "echo"],
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: #"{"id": "echo-1", "said": "done"}"#
        )
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)

        let messages = await collect(1, from: server)
        #expect(messages == [HookMessage(sessionID: sessionID, event: .turnFinished(message: "done"), agentSessionID: "echo-1", source: "echo")])
    }

    @Test func genericEventModeWithAKnownSourceDecodesLikeItsOwnMode() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let sessionID = UUID()
        let run = try await runHook(
            arguments: ["event", "claude"],
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.permissionRequest
        )
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)

        let messages = await collect(1, from: server)
        #expect(messages == [HookMessage(
            sessionID: sessionID,
            event: .attentionRequested(.permission, message: "Bash: rm -rf node_modules"),
            agentSessionID: Fixtures.claudeSessionID,
            transcriptPath: "/Users/me/.claude/projects/x/4f0c.jsonl",
            source: "claude"
        )])
    }

    @Test func envelopesFromSourcesTheRegistryDoesNotKnowAreDropped() {
        let session = UUID().uuidString
        let echo = #"{"session": "\#(session)", "source": "echo", "payload": {"said": "hi"}}"#
        #expect(HookServer.decodeEnvelope(Data(echo.utf8)) == nil)
        let message = HookServer.decodeEnvelope(Data(echo.utf8), registry: AgentRegistry(adapters: [EchoAdapter()]))
        #expect(message?.event == .turnFinished(message: "hi"))

        let claude = #"{"session": "\#(session)", "source": "claude", "payload": \#(Fixtures.stop)}"#
        #expect(HookServer.decodeEnvelope(Data(claude.utf8), registry: AgentRegistry(adapters: [EchoAdapter()])) == nil)
    }

    @Test func codexNotifyThroughRealBinary() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let sessionID = UUID()
        // An empty Codex home, so the user's own notify program is never looked up, let alone run.
        let codexHome = FileManager.default.temporaryDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        let run = try await runHook(
            arguments: ["codex-notify", Fixtures.codexTurnComplete],
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path, "CODEX_HOME": codexHome.path]
        )
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)

        let messages = await collect(1, from: server)
        #expect(messages == [HookMessage(
            sessionID: sessionID,
            event: .turnFinished(message: "Rename complete."),
            agentSessionID: "0199a213-81c0-7800-8aa1-bbab2a035a53",
            source: "codex"
        )])
    }

    @Test func manyConcurrentClients() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let ids = (0..<24).map { _ in UUID() }
        try await withThrowingTaskGroup(of: Int32.self) { group in
            for id in ids {
                group.addTask {
                    try await runHook(
                        environment: ["ARCHIPEL_SESSION_ID": id.uuidString, "ARCHIPEL_SOCKET": socket.path],
                        stdin: Fixtures.stop
                    ).status
                }
            }
            for try await status in group { #expect(status == 0) }
        }

        let messages = await collect(ids.count, from: server)
        #expect(Set(messages.map(\.sessionID)) == Set(ids))
        #expect(messages.allSatisfy { $0.event == .turnFinished(message: "I've completed the refactoring.", subagents: [], tasks: []) })
    }

    @Test func garbageIsIgnoredAndServerKeepsWorking() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        // Not JSON on stdin: the helper drops it silently.
        let bad = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: "not json"
        )
        #expect(bad.status == 0)
        // Not a UUID: the server drops the envelope.
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": "nope", "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.stop
        )

        let sessionID = UUID()
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.sessionStart
        )
        let messages = await collect(1, from: server)
        #expect(messages.map(\.sessionID) == [sessionID])
        #expect(messages.first?.event == .sessionStarted)
    }

    @Test func replacesStaleSocketFile() throws {
        let socket = shortSocketURL()
        FileManager.default.createFile(atPath: socket.path, contents: Data("stale".utf8))
        let server = HookServer(socketURL: socket)
        try server.start()
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: socket.path))
        #expect(throws: HookServerError.stopped) { try server.start() }
    }

    @Test func secondServerLeavesARunningOneAlone() async throws {
        let socket = shortSocketURL()
        let first = HookServer(socketURL: socket, limits: .patient)
        try first.start()
        defer { first.stop() }

        let second = HookServer(socketURL: socket)
        #expect(throws: HookServerError.socketInUse(path: socket.path)) { try second.start() }
        second.stop()
        #expect(FileManager.default.fileExists(atPath: socket.path))

        let sessionID = UUID()
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.stop
        )
        #expect(await collect(1, from: first).map(\.sessionID) == [sessionID])
    }

    @Test func stopKeepsASocketThatSomeoneElseTookOver() async throws {
        let socket = shortSocketURL()
        let first = HookServer(socketURL: socket, limits: .patient)
        try first.start()
        // What clearing the support folder by hand does while the app is running.
        try FileManager.default.removeItem(at: socket)
        let second = HookServer(socketURL: socket, limits: .patient)
        try second.start()
        defer { second.stop() }

        first.stop()
        #expect(FileManager.default.fileExists(atPath: socket.path))

        let sessionID = UUID()
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: Fixtures.stop
        )
        #expect(await collect(1, from: second).map(\.sessionID) == [sessionID])
    }

    @Test func silentClientIsDroppedAtTheDeadline() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .init(readDeadline: 0.3))
        try server.start()
        defer { server.stop() }

        // Without the limit set above the deadline would be five seconds.
        let isQuick = try await isEverQuicker(than: .seconds(3)) {
            let clock = ContinuousClock()
            let start = clock.now
            // Half a message and then nothing, like a helper that got stuck.
            let client = try connectClient(to: socket, writing: "{")
            defer { close(client) }
            var byte: UInt8 = 0
            // Blocks until the server hangs up; the receive timeout fails the test instead of hanging it.
            let count = read(client, &byte, 1)
            try #require(count == 0)
            return clock.now - start
        }
        #expect(isQuick)

        let sessionID = UUID()
        let messages = await collectFirst(from: server) {
            _ = try await runHook(
                environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
                stdin: Fixtures.stop
            )
        }
        #expect(messages.map(\.sessionID) == [sessionID])
    }

    @Test func connectionsBeyondTheCapAreTurnedAway() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .init(readDeadline: 300, maxConnections: 2))
        try server.start()
        defer { server.stop() }

        let first = try connectClient(to: socket)
        let second = try connectClient(to: socket)
        defer { close(second) }
        // The server accepts in order, so by the time it reaches this one both slots are taken.
        let extra = try connectClient(to: socket)
        defer { close(extra) }
        var byte: UInt8 = 0
        #expect(read(extra, &byte, 1) == 0)

        // A slot comes back as soon as the server sees a client leave, long before any deadline.
        close(first)
        let sessionID = UUID()
        let messages = await collectFirst(from: server) {
            _ = try await runHook(
                environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
                stdin: Fixtures.stop
            )
        }
        #expect(messages.map(\.sessionID) == [sessionID])
    }

    @Test func oversizedPermissionRequestStillArrives() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        // A Write of a file larger than the server's 4 MiB cap on one message.
        let content = String(repeating: "let x = \"a/b\"\\n", count: 400_000)
        let payload: [String: Any] = [
            "session_id": Fixtures.claudeSessionID, "hook_event_name": "PermissionRequest", "tool_name": "Write",
            "tool_input": ["file_path": "/tmp/big.swift", "content": content],
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        #expect(json.utf8.count > 4 << 20)

        let sessionID = UUID()
        let run = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: json
        )
        #expect(run.status == 0)
        #expect(run.stdout.isEmpty)
        #expect(await collect(1, from: server) == [HookMessage(
            sessionID: sessionID,
            event: .attentionRequested(.permission, message: "Write: /tmp/big.swift"),
            agentSessionID: Fixtures.claudeSessionID,
            source: "claude"
        )])
    }

    /// The previews next to the choices can be long. The question still has to arrive.
    @Test func oversizedQuestionKeepsWhatItAsks() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let payload: [String: Any] = [
            "session_id": Fixtures.claudeSessionID, "hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion",
            "tool_input": ["questions": [[
                "question": "Which layout?", "options": [["label": "A", "preview": String(repeating: "x", count: 600 << 10)]],
            ]]],
        ]
        let run = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        )
        #expect(run.status == 0)
        #expect(await collect(1, from: server).first?.event == .attentionRequested(.question, message: "Which layout?", isPartial: true))
    }

    /// Every field a notification can name has to survive the cut, whichever tool asks.
    @Test(arguments: ToolRequestSummary.detailKeys)
    func oversizedRequestKeepsItsDetail(key: String) async throws {
        let event = try await oversized([
            "hook_event_name": "PermissionRequest", "tool_name": "Tool", "tool_input": [key: "detail", "content": String(repeating: "x", count: 600 << 10)],
        ])
        #expect(event == .attentionRequested(.permission, message: "Tool: detail"))
    }

    /// Without the id the result would count as finished while the command still runs.
    @Test func oversizedToolResultKeepsTheTaskItStarted() async throws {
        let event = try await oversized([
            "hook_event_name": "PostToolUse", "tool_name": "Bash", "tool_input": ["command": "npm run build"],
            "tool_response": ["backgroundTaskId": "b1", "stdout": String(repeating: "x", count: 600 << 10)],
        ])
        guard case .backgroundTaskStarted(let task, _)? = event else {
            Issue.record("Expected a started task, got \(String(describing: event))")
            return
        }
        #expect(task == BackgroundTask(id: "b1", command: "npm run build"))
    }

    private func oversized(_ payload: [String: Any]) async throws -> AgentEvent? {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        #expect(json.utf8.count > 512 << 10)
        _ = try await runHook(environment: ["ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": socket.path], stdin: json)
        return await collect(1, from: server).first?.event
    }

    @Test func oversizedOpenCodePermissionKeepsItsEventAndSession() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        // Enough resources to push the payload past the helper's 512 KiB cut.
        let resources = (0..<20_000).map { "/tmp/some/long/path/file-\($0).swift" }
        let payload: [String: Any] = [
            "event": "permission", "opencodeSessionID": "ses_big", "requestID": "per_big", "action": "edit", "resources": resources,
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        #expect(json.utf8.count > 512 << 10)

        let sessionID = UUID()
        let run = try await runHook(
            arguments: ["event", "opencode"],
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: json
        )
        #expect(run.status == 0)
        let message = try #require(await collect(1, from: server).first)
        #expect(message.agentSessionID == "ses_big")
        guard case .attentionRequested(.permission, let text, _, _, "per_big", _, true)? = message.event else {
            Issue.record("Expected a permission request, got \(String(describing: message.event))")
            return
        }
        #expect(text?.hasPrefix("/tmp/some/long/path/file-0.swift") == true)
    }

    @Test func oversizedFinalMessageIsCutShortNotLost() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        let payload: [String: Any] = [
            "session_id": Fixtures.claudeSessionID, "hook_event_name": "Stop",
            "last_assistant_message": "Done. " + String(repeating: "\u{e9}", count: 3 << 20),
            // Not a string like the rest of what the helper keeps, so easy to drop while trimming.
            "background_tasks": [["id": "b1", "type": "shell", "status": "running", "description": "build"]],
        ]
        let sessionID = UUID()
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": sessionID.uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        )
        let message = try #require(await collect(1, from: server).first)
        guard case .turnFinished(let text?, _, let tasks) = message.event else {
            Issue.record("expected a finished turn with its message, got \(String(describing: message.event))")
            return
        }
        #expect(text.hasPrefix("Done. \u{e9}"))
        #expect(text.utf8.count < 64 << 10)
        #expect(tasks?.count == 1)
    }

    @Test func oversizedPromptKeepsItsStartForATitle() async throws {
        let socket = shortSocketURL()
        let server = HookServer(socketURL: socket, limits: .patient)
        try server.start()
        defer { server.stop() }

        // A large paste is what makes a prompt this big, and it would otherwise lose the text.
        let payload: [String: Any] = [
            "session_id": Fixtures.claudeSessionID, "hook_event_name": "UserPromptSubmit",
            "prompt": "Explain this log " + String(repeating: "x", count: 1 << 20),
        ]
        _ = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": socket.path],
            stdin: String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        )
        let message = try #require(await collect(1, from: server).first)
        #expect(message.event == .promptSubmitted)
        let prompt = try #require(message.decoded.prompt)
        #expect(prompt.hasPrefix("Explain this log x"))
        #expect(prompt.count == TitlePrompt.maxLength)
    }

    @Test func rejectsOverlongPath() {
        let path = "/tmp/" + String(repeating: "x", count: 120) + ".sock"
        let server = HookServer(socketURL: URL(fileURLWithPath: path))
        #expect(throws: HookServerError.pathTooLong(path: path, limit: 103)) { try server.start() }
    }

    @Test func helperExitsQuietlyWithoutApp() async throws {
        let missing = try await runHook(
            environment: ["ARCHIPEL_SESSION_ID": UUID().uuidString, "ARCHIPEL_SOCKET": "/tmp/ahk-missing.sock"],
            stdin: Fixtures.stop
        )
        #expect(missing.status == 0)
        #expect(missing.stdout.isEmpty)
        // Its watchdog, a minute here, would end it with status 0 as well.
        #expect(missing.duration < .seconds(20))

        let noEnvironment = try await runHook(environment: [:], stdin: Fixtures.stop)
        #expect(noEnvironment.status == 0)
        #expect(noEnvironment.stdout.isEmpty)
    }
}

/// A made-up agent that reports through `archipel-hook event echo`, the way a new adapter would.
private struct EchoAdapter: AgentAdapter {
    let id = "echo"
    let displayName = "Echo"
    let symbolName = "waveform"
    let executableName = "echo"
    let hookSources: Set<String> = ["echo"]
    let capabilities = AgentCapabilities(
        sessionID: .reportedByHook,
        lifecycle: .hooks,
        acceptsPrompts: true,
        answersApprovalsInTerminal: false,
        usage: nil,
        reportsContextInTerminal: false,
        tracksSubagents: false,
        presetPlaceholder: "",
        settingsSections: []
    )

    func launchCommand(for context: LaunchContext) -> LaunchCommand {
        LaunchCommand(executable: executableName, arguments: [], environment: [:])
    }

    func resumeCommand(for context: LaunchContext, agentSessionID: String) -> LaunchCommand? { nil }

    func decodeHook(source: String, payload: [String: Any], receivedAt date: Date) -> DecodedHook? {
        DecodedHook(event: .turnFinished(message: payload["said"] as? String), agentSessionID: payload["id"] as? String)
    }

    func attentionReason(forTerminalNotification body: String) -> AttentionReason? { nil }
}
