import AgentKit
import ArchipelCore
import Foundation
import Testing

/// Codex marks how each turn ended in its session log. The lines are shaped after what
/// rust-v0.180.0 writes.
struct CodexTranscriptTests {
    private func event(_ fields: String, at time: String = "2026-12-01T10:00:05.250Z") -> String {
        #"{"timestamp":"\#(time)","type":"event_msg","payload":{\#(fields)}}"#
    }

    private let started = #""type":"task_started","turn_id":"t2""#
    private let aborted = #""type":"turn_aborted","turn_id":"t2","reason":"interrupted""#
    private let failed = #""type":"task_complete","turn_id":"t2","last_agent_message":null,"error":{"message":"You've hit your usage limit.","codex_error_info":"usage_limit_exceeded"}"#

    private let reader = CodexAdapter().transcriptReader!

    private func end(_ lines: [String]) throws -> TranscriptInterruption? {
        try TranscriptFile.with(lines) { reader.interruption(at: $0) }
    }

    @Test func aTurnTheUserStopped() throws {
        let found = try #require(try end([event(started), event(aborted), event(#""type":"token_count","info":null"#)]))
        #expect(found.id == "t2")
        #expect(found.event == .turnInterrupted)
        #expect(found.date == (try Date("2026-12-01T10:00:05.250Z", strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))))
    }

    @Test func aTurnThatEndedInAnError() throws {
        #expect(try end([event(started), event(failed)])?.event == .turnFailed(message: "You've hit your usage limit."))
        // Still an error, though it has nothing to say.
        #expect(try end([event(#""type":"task_complete","turn_id":"t2","error":{}"#)])?.event == .turnFailed(message: ""))
    }

    @Test func aTurnThatRunsOrHasAResultIsNeither() throws {
        #expect(try end([event(aborted), event(started)]) == nil)
        #expect(try end([event(failed), event(#""type":"task_complete","turn_id":"t3","last_agent_message":"Done.""#)]) == nil)
        #expect(try end([event(failed), event(#""type":"task_complete","turn_id":"t3","error":null"#)]) == nil)
        // Another turn takes its place.
        #expect(try end([event(#""type":"turn_aborted","turn_id":"t2","reason":"replaced""#)]) == nil)
        #expect(try end([]) == nil)
    }

    @Test func whatAToolPrintedIsNoEvent() throws {
        let output = #"{"timestamp":"2026-12-01T10:00:06.000Z","type":"response_item","payload":{"type":"function_call_output","output":"\"turn_aborted\"","kind":"turn_aborted"}}"#
        #expect(try end([event(started), output]) == nil)
        #expect(try end([event(aborted), output])?.id == "t2")
    }
}
