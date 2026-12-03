@testable import ACPKit
import Foundation
import Testing

/// Hand-written from the v1 schema and the subagents page of the protocol docs; no adapter
/// recording yet.
struct ACPSubagentCodableTests {
    private func update(_ json: String) throws -> SessionUpdate {
        try decode(SessionUpdate.self, json)
    }

    private func subagent(_ fields: String) throws -> SubagentUpdate {
        let decoded = try update(#"{"sessionUpdate":"subagent_update","sessionId":"c1"\#(fields)}"#)
        guard case let .subagent(subagent) = decoded else {
            Issue.record("expected a subagent update, got \(decoded)")
            return SubagentUpdate(sessionId: "")
        }
        return subagent
    }

    @Test func anAnnouncementCarriesEveryField() throws {
        let decoded = try update(UpdateSamples.subagent)
        #expect(decoded == .subagent(SubagentUpdate(
            sessionId: "child-1",
            title: .set("Test investigator"),
            description: .set("Looks into failures"),
            cwd: .set("/repo/.worktrees/t"),
            additionalDirectories: .set([]),
            capabilities: .set(SubagentCapabilities(cancel: true)),
            state: .set(.running)
        )))
        #expect(decoded.kind == "subagent_update")
    }

    @Test func omittedKeepsAndNullClears() throws {
        let omitted = try subagent("")
        #expect(omitted.title == .unchanged)
        #expect(omitted.description == .unchanged)
        #expect(omitted.cwd == .unchanged)
        #expect(omitted.additionalDirectories == .unchanged)
        #expect(omitted.capabilities == .unchanged)
        #expect(omitted.state == .unchanged)

        let cleared = try subagent(#","title":null,"description":null,"cwd":null,"additionalDirectories":null,"capabilities":null,"state":null"#)
        #expect(cleared.title == .clear)
        #expect(cleared.description == .clear)
        #expect(cleared.cwd == .clear)
        #expect(cleared.additionalDirectories == .clear)
        #expect(cleared.capabilities == .clear)
        #expect(cleared.state == .clear)
    }

    @Test func aFieldOfTheWrongTypeLeavesItAsItWas() throws {
        let odd = try subagent(#","title":42,"state":"running""#)
        #expect(odd.title == .unchanged)
        #expect(odd.state == .unchanged)
    }

    @Test func cancelIsPermittedOnlyByAnObject() throws {
        #expect(try subagent(#","capabilities":{"cancel":{}}"#).capabilities == .set(SubagentCapabilities(cancel: true)))
        #expect(try subagent(#","capabilities":{"cancel":null}"#).capabilities == .set(SubagentCapabilities(cancel: false)))
        #expect(try subagent(#","capabilities":{}"#).capabilities == .set(SubagentCapabilities(cancel: false)))
    }

    @Test func everyState() throws {
        #expect(try subagent(#","state":{"state":"running"}"#).state == .set(.running))
        #expect(try subagent(#","state":{"state":"requires_action"}"#).state == .set(.requiresAction))
        #expect(try subagent(#","state":{"state":"unknown"}"#).state == .set(.unknown))
        #expect(try subagent(#","state":{"state":"idle"}"#).state == .set(.idle(stopReason: nil, error: nil)))
        #expect(try subagent(#","state":{"state":"idle","stopReason":null}"#).state == .set(.idle(stopReason: nil, error: nil)))
        let reasons: [String: SubagentStopReason] = [
            "end_turn": .endTurn, "max_tokens": .maxTokens, "max_turn_requests": .maxTurnRequests,
            "refusal": .refusal, "cancelled": .cancelled, "error": .error, "_timed_out": .unknown("_timed_out"),
        ]
        for (raw, reason) in reasons {
            #expect(try subagent(#","state":{"state":"idle","stopReason":"\#(raw)"}"#).state == .set(.idle(stopReason: reason, error: nil)))
        }
    }

    @Test func anErrorStopKeepsTheError() throws {
        let failed = try subagent(#","state":{"state":"idle","stopReason":"error","error":{"code":-32000,"message":"Authentication required"}}"#)
        #expect(failed.state == .set(.idle(stopReason: .error, error: JSONRPCError(code: -32000, message: "Authentication required"))))
    }

    @Test func anUnknownStateIsKeptWithItsPayload() throws {
        let other = try subagent(#","state":{"state":"_paused","until":"later"}"#)
        #expect(other.state == .set(.other("_paused", raw: ["state": "_paused", "until": "later"])))
        guard case let .set(state) = other.state else { return }
        #expect(!state.isWorking)
        #expect(try decode(SubagentState.self, jsonString(state)) == state)
    }

    @Test func onlyRunningAndRequiresActionAreWork() {
        #expect(SubagentState.running.isWorking)
        #expect(SubagentState.requiresAction.isWorking)
        #expect(!SubagentState.idle(stopReason: .endTurn, error: nil).isWorking)
        #expect(!SubagentState.unknown.isWorking)
    }

    @Test func sessionMessageAndChunk() throws {
        #expect(try update(UpdateSamples.sessionMessage) == .sessionMessage(SessionMessage(
            messageId: "m1",
            senderSessionId: .set("parent"),
            recipientSessionId: .set("child-1"),
            senderMessageId: .set("m0"),
            content: .set([.text("Find out why")])
        )))
        #expect(try update(UpdateSamples.sessionMessageChunk) == .sessionMessageChunk(SessionMessageChunk(messageId: "m1", content: .text(" the tests fail"))))
        #expect(try update(UpdateSamples.sessionMessage).kind == "session_message")
        #expect(try update(UpdateSamples.sessionMessageChunk).kind == "session_message_chunk")

        let cleared = try update(#"{"sessionUpdate":"session_message","messageId":"m1","senderSessionId":null,"content":null}"#)
        #expect(cleared == .sessionMessage(SessionMessage(messageId: "m1", senderSessionId: .clear, content: .clear)))
    }

    @Test func roundTripsInTheShapeItWasRead() throws {
        for sample in [UpdateSamples.subagent, UpdateSamples.sessionMessage, UpdateSamples.sessionMessageChunk] {
            let decoded = try update(sample)
            #expect(try update(jsonString(decoded)) == decoded)
        }
        let cleared = try subagent(#","title":null,"capabilities":null"#)
        let encoded = try jsonString(SessionUpdate.subagent(cleared))
        #expect(encoded.contains(#""title":null"#))
        #expect(!encoded.contains("description"))
    }

    @Test func aSessionMessageNeedsItsId() {
        #expect(throws: (any Error).self) { try update(#"{"sessionUpdate":"session_message","content":[]}"#) }
    }
}
