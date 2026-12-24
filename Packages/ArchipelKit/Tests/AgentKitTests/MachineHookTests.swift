import ArchipelCore
import Foundation
import Testing
@testable import AgentKit

/// What a session on another machine reports may only change that session.
struct MachineHookTests {
    private let id = UUID()

    private func message(_ source: String, _ payload: [String: Any]) throws -> HookMessage? {
        HookMessage(fromMachine: id, source: source, payload: try JSONSerialization.data(withJSONObject: payload))
    }

    private func facts(_ agent: AgentKind) -> HookIntake.SessionFacts {
        HookIntake.SessionFacts(agent: agent, interface: .terminal, isPlainShell: false, agentSessionID: nil, launchedAt: .now - .seconds(60))
    }

    private let claudeStatus: [String: Any] = [
        "transcript_path": "/etc/passwd", "model": ["display_name": "Opus\u{1B}\n" + String(repeating: "x", count: 500)],
        "rate_limits": ["five_hour": ["used_percentage": 99, "resets_at": 4_000_000_000]],
        "context_window": ["context_window_size": 200_000, "total_input_tokens": 1000, "used_percentage": 1],
    ]

    @Test func aTranscriptOfTheMachineIsNeverReadHere() throws {
        let status = try #require(try message(ClaudeAdapter.statusLineSource, claudeStatus))
        #expect(status.transcriptPath == nil)
        #expect(status.context?.usedTokens == 1000 && status.context?.transcriptPath == nil)
        #expect(!status.decoded.conversationMayHaveChanged)
        let stop = try #require(try message("claude", ["hook_event_name": "Stop", "transcript_path": "/etc/passwd", "last_assistant_message": "done"]))
        #expect(stop.transcriptPath == nil)
        #expect(stop.event == .turnFinished(message: "done"))
        // The same payload has one when it comes from this Mac.
        #expect(HookDecoder.decode(source: "claude", payload: ["hook_event_name": "Stop", "transcript_path": "/x"])?.transcriptPath == "/x")
    }

    @Test func nothingThatBelongsToThisMacIsTouched() throws {
        var intake = HookIntake()
        let claude = intake.receive(try #require(try message(ClaudeAdapter.statusLineSource, claudeStatus)), session: facts(.claude))
        #expect(claude.count == 2, "\(claude)")
        for effect in claude {
            switch effect {
            case .model(let name): #expect(name.hasPrefix("Opus") && name.count < 110 && !name.contains("\u{1B}"))
            case .context(let context): #expect(context.transcriptPath == nil)
            default: Issue.record("\(effect)")
            }
        }
        // Trusted hooks and a finished turn, after which the limits are read from this Mac's logs.
        let codex = ["session_id": "6b1d8b39-2c7c-4f5e-9a3e-0f4c3b2a1d00", "hook_event_name": "Stop"]
        let remote = intake.receive(try #require(try message(CodexAdapter.hooksSource, codex)), session: facts(.codex))
        #expect(remote == [.saveAgentSessionID("6b1d8b39-2c7c-4f5e-9a3e-0f4c3b2a1d00"), .conversationEvent, .event(.turnFinished(message: nil))])
        let fallback = intake.receive(
            try #require(HookMessage(fromMachine: UUID(), source: CodexAdapter.notifySource, payload: Data(#"{"type":"agent-turn-complete"}"#.utf8))), session: facts(.codex)
        )
        #expect(fallback == [.conversationEvent, .event(.turnFinished(message: nil))])
        // A session that is gone leaves nothing to change.
        #expect(intake.receive(try #require(try message(ClaudeAdapter.statusLineSource, claudeStatus)), session: nil).isEmpty)
    }

    /// The session is the connection's to name, and so is where the report came from.
    @Test func thePayloadCannotSpeakForAnotherSession() throws {
        let other = UUID().uuidString
        let message = try #require(try message("claude", [
            "session": other, "origin": "user-settings", "ancestorPIDs": [1], "ARCHIPEL_SESSION_ID": other, "hook_event_name": "UserPromptSubmit",
        ]))
        #expect(message.sessionID == id && message.origin == .launch && message.ancestorPIDs.isEmpty && message.isFromMachine)
    }

    @Test func anIDThatIsAnOptionIsNotKept() throws {
        #expect(try message("claude", ["hook_event_name": "Stop", "session_id": "--dangerously-skip-permissions"])?.agentSessionID == nil)
    }

    @Test func refusesWhatNoAdapterReads() throws {
        #expect(try message("unknown", ["hook_event_name": "Stop"]) == nil)
        for text in ["", "[]", "3", "{", String(repeating: "[", count: 100_000)] {
            #expect(HookMessage(fromMachine: id, source: "claude", payload: Data(text.utf8)) == nil)
        }
        let big = Data(#"{"hook_event_name":"Stop","x":""#.utf8) + Data(repeating: UInt8(ascii: "a"), count: 4 << 20) + Data(#""}"#.utf8)
        #expect(HookMessage(fromMachine: id, source: "claude", payload: big) == nil)
    }

    @Test func longTextAndListsAreCut() throws {
        let message = try #require(try message("claude", [
            "hook_event_name": "Stop", "last_assistant_message": String(repeating: "é", count: 1 << 20),
            "background_tasks": (0..<5000).map { ["type": "subagent", "id": "a\($0)"] },
        ]))
        guard case let .turnFinished(text, _, subagents, _) = message.event else { throw CocoaError(.coderInvalidValue) }
        #expect(text?.unicodeScalars.count == 4096 && subagents?.count == 200)
    }

    @Test func objectsWithEndlessFieldsAreCut() async throws {
        let many = Dictionary(uniqueKeysWithValues: (0..<100_000).map { ("k\($0)", 1) })
        let nested = ["hook_event_name": "Stop", "last_assistant_message": "done", "tool_response": many, "background_tasks": [many]] as [String: Any]
        let payload = try JSONSerialization.data(withJSONObject: nested)
        let read = await HookMessage.read(fromMachine: id, source: "claude", payload: payload)
        guard case .turnFinished("done", _, _, _) = read?.event else { throw CocoaError(.coderInvalidValue) }
        let object = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let bounded = HookMessage.bounded(object)
        #expect((bounded["tool_response"] as? [String: Any])?.count == HookMessage.entryLimit)
        #expect(((bounded["background_tasks"] as? [Any])?.first as? [String: Any])?.count == HookMessage.entryLimit)
        // No agent's.
        #expect(try message("claude", ["hook_event_name": "Stop"].merging(many.mapValues { "\($0)" }) { $1 }) == nil)
    }

    @Test func subagentsDoNotPileUp() {
        var activity = SessionActivity()
        activity.apply(.launched, isBeingViewed: false)
        for number in 0..<3000 {
            activity.apply(.subagentStarted(id: "\(number)"), isBeingViewed: false)
            activity.apply(.attentionRequested(.permission, message: "m", subagent: "\(number)"), isBeingViewed: false)
        }
        #expect(activity.subagents.count == 1000)
    }
}
