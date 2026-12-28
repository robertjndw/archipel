import ACPKit
import ArchipelCore
@testable import ChatUI
import Testing

/// What a chat offers to look for dev servers in.
@MainActor
@Suite struct ChatOutputTests {
    private func session(_ updates: [SessionUpdate]) -> ChatSession {
        var transcript = ChatTranscript()
        transcript.appendUserPrompt([.text("Try http://localhost:1111")])
        for update in updates { transcript.apply(update) }
        return ChatSession(previewAgentName: "Claude Code", phase: .ready, transcript: transcript)
    }

    private func call(_ id: String, kind: ToolKind, text: String? = nil, terminal: String? = nil) -> SessionUpdate {
        .toolCall(ToolCall(
            toolCallId: id, title: id, kind: kind, status: .completed,
            content: text.map { [.content(.text($0))] } ?? [], terminalOutput: terminal
        ))
    }

    @Test func namesServersOfCommandsAndReplies() {
        let session = session([
            call("dev", kind: .execute, text: "Local: http://localhost:5173/"),
            call("api", kind: .execute, terminal: "listening on http://127.0.0.1:8080"),
            .agentMessageChunk(ContentChunk(content: .text("Storybook is at http://localhost:6006."), messageId: "reply")),
        ])
        #expect(Set(DevServerDetector.links(in: session.recentOutput).map(\.port)) == [5173, 8080, 6006])
    }

    @Test func leavesOutFilesAndPrompts() {
        let session = session([call("readme", kind: .read, text: "Open http://localhost:3000")])
        #expect(session.recentOutput.isEmpty)
    }

    @Test func forgetsWhatIsLongPast() {
        let old = call("old", kind: .execute, text: "http://localhost:5173/")
        let later = (0..<40).map { call("later-\($0)", kind: .execute, text: "done") }
        #expect(DevServerDetector.links(in: session([old] + later).recentOutput).isEmpty)
    }

    @Test func longLogsAreCutButKeepTheirStart() {
        let log = String(repeating: "GET /index.html 200\n", count: 5000)
        let logs = (0..<20).map { call("build-\($0)", kind: .execute, terminal: log) }
        let server = call("dev", kind: .execute, terminal: "Local: http://localhost:5173/\n" + log)
        let output = session(logs + [server]).recentOutput
        #expect(output.utf8.count < 40_000)
        #expect(DevServerDetector.links(in: output).map(\.port) == [5173])
    }
}
