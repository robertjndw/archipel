@testable import AgentKit
import ArchipelCore
import Foundation
import Testing

/// The status line names the model from its first draw, while the context only follows the first reply.
struct ClaudeModelDecodingTests {
    private func decode(_ json: String) throws -> DecodedHook? {
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        return HookDecoder.decode(source: ClaudeAdapter.statusLineSource, payload: object)
    }

    @Test func aStatusLineBeforeTheFirstReplyStillYieldsTheModel() throws {
        let json = #"{"session_id":"abc","model":{"id":"claude-fable-5","display_name":"Fable 5"},"context_window":{"context_window_size":200000,"total_input_tokens":0,"current_usage":null}}"#
        let decoded = try #require(try decode(json))
        #expect(decoded.context == nil)
        #expect(decoded.model == "Fable 5")
    }

    @Test func aStatusLineWithOnlyAModelStillDecodes() throws {
        #expect(try decode(#"{"model":{"id":"claude-fable-5"}}"#)?.model == "claude-fable-5")
    }

    @Test func anEmptyDisplayNameFallsBackToTheID() throws {
        #expect(try decode(#"{"model":{"id":"claude-fable-5","display_name":""}}"#)?.model == "claude-fable-5")
    }

    /// Before the first reply, as after /clear, the status line has no context to report, and
    /// whatever the session showed belongs to the conversation that came before.
    @Test func aStatusLineWithoutAContextClearsIt() throws {
        let fresh = try #require(try decode(#"{"model":{"id":"claude-fable-5"}}"#))
        #expect(fresh.clearsContext)
        let window = #""context_window":{"total_input_tokens":1000,"context_window_size":200000,"current_usage":{}}"#
        #expect(try decode("{\(window)}")?.clearsContext == false)
    }

    /// Claude runs no hook when a turn is interrupted, but redraws its status line.
    @Test func everyStatusLineIsACueThatTheConversationMayHaveChanged() throws {
        #expect(try decode(#"{"model":{"id":"claude-fable-5"}}"#)?.conversationMayHaveChanged == true)
        let stop = try #require(HookDecoder.decode(source: "claude", payload: ["hook_event_name": "Stop"]))
        #expect(!stop.conversationMayHaveChanged)
        #expect(!stop.clearsContext)
    }

    @Test func theModelReachesTheHookMessage() throws {
        let session = UUID()
        let line = Data(#"{"session": "\#(session.uuidString)", "source": "claude-statusline", "payload": {"model": {"display_name": "Fable 5"}}}"#.utf8)
        #expect(HookServer.decodeEnvelope(line)?.model == "Fable 5")
    }
}
