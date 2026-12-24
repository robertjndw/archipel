@testable import AgentKit
import ArchipelCore
import Foundation
import Testing

/// No hook runs when the user stops a background task, but the transcript records it.
struct ClaudeTaskEndTests {
    private static let listed = Date(timeIntervalSince1970: 1_798_042_737) // 2026-12-23T16:18:57Z

    private func line(_ id: String, status: String?, at time: String, type: String = "queue-operation", operation: String = "enqueue") -> String {
        let status = status.map { "<status>\($0)</status>\\n" } ?? ""
        return #"{"type":"\#(type)","operation":"\#(operation)","timestamp":"2026-12-23T\#(time)Z","content":"<task-notification>\n<task-id>\#(id)</task-id>\n\#(status)<summary>x</summary>\n</task-notification>"}"#
    }

    private func ends(_ lines: [String]) -> [TaskEnd] {
        ClaudeTranscript.endedTasks(inTail: Data(lines.joined(separator: "\n").utf8), since: Self.listed)
    }

    @Test func aStoppedTaskIsOverAtOnceAndAnEndedOneAfterAWhile() throws {
        let found = ends([line("a", status: "killed", at: "16:19:16.759"), line("b", status: "completed", at: "16:19:17.000")])
        #expect(found.map(\.id) == ["a", "b"])
        #expect(found.map(\.wasStopped) == [true, false])
        let stopped = try #require(found.first), ended = try #require(found.last)
        #expect(stopped.isOver(at: stopped.date))
        // Claude is about to reply to it.
        #expect(!ended.isOver(at: ended.date + 2))
        #expect(ended.isOver(at: ended.date + 11))
    }

    @Test func whatEndedBeforeTheTasksWereListedIsOldNews() {
        #expect(ends([line("a", status: "completed", at: "16:18:50.000")]).isEmpty)
    }

    @Test func onlyClaudesOwnNoticeOfAnEndCounts() {
        #expect(ends([
            line("event", status: nil, at: "16:19:16.759"),
            line("taken", status: "completed", at: "16:19:16.759", operation: "remove"),
            line("quoted", status: "killed", at: "16:19:16.759", type: "user"),
            "<task-notification> not json",
        ]).isEmpty)
    }

    /// Copied from real transcripts. Neither has a status.
    @Test func anExpiredMonitorAndATaskClaudeStoppedAreOver() {
        let expired = #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-12-23T16:20:00.000Z","content":"<task-notification>\n<task-id>m</task-id>\n<summary>Monitor event: \"x\"</summary>\n<event>[Monitor expired after 30m with no events delivered. Re-arm it if you still need the watch.]</event>\n</task-notification>"}"#
        let stopped = #"{"type":"user","timestamp":"2026-12-23T16:20:01.000Z","toolUseResult":{"message":"Successfully stopped task: s (pnpm dev)","task_id":"s","task_type":"local_bash","command":"pnpm dev"}}"#
        let found = ends([expired, stopped])
        #expect(found.map(\.id) == ["m", "s"])
        #expect(found.map(\.wasStopped) == [false, true])
    }

    @Test func aNoticeStillQueuedIsUnhandled() {
        func unhandled(_ lines: [String]) -> [String] {
            ClaudeTranscript.unhandledTaskEnds(inTail: Data(lines.joined(separator: "\n").utf8)).map(\.id)
        }
        let a = line("a", status: "completed", at: "16:19:10.000"), b = line("b", status: "completed", at: "16:19:11.000")
        let dequeue = #"{"type":"queue-operation","operation":"dequeue","timestamp":"2026-12-23T16:19:12.000Z"}"#
        let prompt = #"{"type":"user","timestamp":"2026-12-23T16:19:12.001Z","message":{"role":"user","content":"<task-notification>\n<task-id>b</task-id>\n</task-notification>"}}"#
        #expect(unhandled([a]) == ["a"])
        // Not in order: `a` can be a subagent's.
        #expect(unhandled([a, b, dequeue, prompt]) == ["a"])
        // Handled between two tool calls.
        #expect(unhandled([a, b, line("a", status: "completed", at: "16:19:10.000", operation: "remove")]) == ["b"])
        #expect(unhandled([line("k", status: "killed", at: "16:19:10.000")]).isEmpty)
    }
}
