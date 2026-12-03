@testable import ACPKit
import Foundation
import Testing

/// Subagents the protocol exposes as sessions of their own, next to the steps Claude marks with
/// `_meta.claudeCode.parentToolUseId`. The wire samples are hand-written from the v1 subagents
/// page, not recordings.
struct ChatTranscriptSubagentTests {
    private func update(_ json: String) throws -> SessionUpdate {
        try decode(SessionUpdate.self, json)
    }

    private func announce(_ child: String, _ fields: String = "") throws -> SessionUpdate {
        try update(#"{"sessionUpdate":"subagent_update","sessionId":"\#(child)"\#(fields)}"#)
    }

    private func state(_ child: String, _ state: String) throws -> SessionUpdate {
        try announce(child, #","state":\#(state)"#)
    }

    private func call(_ id: String, status: String = "in_progress", toolName: String? = nil, parent: String? = nil, session: String? = nil) throws -> SessionUpdate {
        var meta: [String] = []
        if let toolName { meta.append(#""toolName":"\#(toolName)""#) }
        if let parent { meta.append(#""parentToolUseId":"\#(parent)""#) }
        let metaJSON = meta.isEmpty ? "" : #","_meta":{"claudeCode":{\#(meta.joined(separator: ","))}}"#
        let content = session.map { #","content":[{"type":"session","sessionId":"\#($0)"}]"# } ?? ""
        return try update(#"{"sessionUpdate":"tool_call","toolCallId":"\#(id)","title":"Call \#(id)","status":"\#(status)"\#(metaJSON)\#(content)}"#)
    }

    private func linking(_ id: String, to session: String) throws -> SessionUpdate {
        try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"\#(id)","content":[{"type":"session","sessionId":"\#(session)"}]}"#)
    }

    private func text(_ text: String) -> SessionUpdate {
        .agentMessageChunk(ContentChunk(content: .text(text)))
    }

    private func rooted() -> ChatTranscript {
        var transcript = ChatTranscript()
        transcript.sessionID = "root"
        return transcript
    }

    // MARK: Routing

    @Test func aChildsUpdatesGoToItsOwnTranscript() throws {
        var transcript = rooted()
        #expect(transcript.apply(try announce("c1", #","title":"Investigator""#), from: "root") == .main)
        #expect(transcript.apply(text("Looking"), from: "c1") == .subagent("c1"))
        #expect(transcript.apply(try call("t1"), from: "c1") == .subagent("c1"))

        #expect(transcript.items.isEmpty)
        let child = try #require(transcript.transcript(ofSubagent: "c1"))
        #expect(child.items.map(\.id) == ["subagent:c1/message-0", "subagent:c1/tool:t1"])
        #expect(transcript.toolCall(id: "t1", in: "c1")?.title == "Call t1")
        #expect(transcript.toolCall(id: "t1") == nil)
        #expect(transcript.subagents.map(\.id) == ["c1"])
        #expect(transcript.subagent(id: "c1")?.parentSessionId == nil)
    }

    @Test func updatesOfUnknownSessionsAreDropped() throws {
        var transcript = rooted()
        #expect(transcript.apply(text("Hi"), from: "stranger") == .dropped)
        #expect(transcript.apply(try announce("c1"), from: "stranger") == .dropped)
        #expect(transcript.items.isEmpty)
        #expect(transcript.subagents.isEmpty)

        // Before the session id is known, everything that is not a known subagent is the chat's.
        var early = ChatTranscript()
        #expect(early.apply(text("Hi"), from: "whatever") == .main)
        #expect(early.items.count == 1)
    }

    @Test func aSessionCannotOwnItselfItsAncestorOrTheChat() throws {
        var transcript = rooted()
        transcript.apply(try announce("root"), from: "root")
        #expect(transcript.subagents.isEmpty)
        transcript.apply(try announce("c1"), from: "root")
        transcript.apply(try announce("c2"), from: "c1")
        transcript.apply(try announce("c1"), from: "c2")
        transcript.apply(try announce("c2"), from: "c2")
        #expect(transcript.subagents.map(\.id) == ["c1", "c2"])
        #expect(transcript.subagent(id: "c1")?.parentSessionId == nil)
        #expect(transcript.subagent(id: "c2")?.parentSessionId == "c1")
    }

    @Test func nestedChildrenRouteThroughTheRoot() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1"), from: "root")
        #expect(transcript.apply(try announce("c2", #","title":"Worker""#), from: "c1") == .subagent("c1"))
        #expect(transcript.apply(try call("w"), from: "c2") == .subagent("c2"))

        #expect(transcript.transcript(ofSubagent: "c1")?.items.isEmpty == true)
        #expect(transcript.transcript(ofSubagent: "c2")?.items.map(\.id) == ["subagent:c2/tool:w"])
        // The nested one shows in its parent's transcript, not the chat's.
        let worker = try #require(transcript.subagent(id: "c2"))
        #expect(transcript.mainItems.map(\.id) == ["tool:subagent:c1"])
        #expect(transcript.presentation(of: "c1").items.map(\.id) == ["subagent:c1/tool:subagent:c2"])
        #expect(transcript.steps(ofToolCall: worker.standInCallID, in: "c1").map(\.id) == ["subagent:c2/tool:w"])
    }

    @Test func itemIdsOfChildrenNeverCollide() throws {
        var transcript = rooted()
        transcript.apply(text("Root"))
        transcript.apply(try call("t1"))
        transcript.apply(try announce("c1"), from: "root")
        transcript.apply(try announce("c2"), from: "c1")
        for session in ["c1", "c2"] {
            transcript.apply(text("Child"), from: session)
            transcript.apply(try call("t1"), from: session)
            transcript.apply(.compaction(CompactionUpdate(compactionId: "k", status: .completed)), from: session)
        }
        transcript.apply(.compaction(CompactionUpdate(compactionId: "k", status: .completed)))
        let ids = transcript.items.map(\.id)
            + (transcript.transcript(ofSubagent: "c1")?.items.map(\.id) ?? [])
            + (transcript.transcript(ofSubagent: "c2")?.items.map(\.id) ?? [])
            + transcript.mainItems.map(\.id)
        #expect(ids.count == 13)
        #expect(Set(ids).count == 10, "only mainItems repeats the root's three items")
    }

    // MARK: Patches

    @Test func aPatchKeepsClearsAndReplaces() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1", #","title":"One","description":"Role","cwd":"/a","additionalDirectories":["/b"],"capabilities":{"cancel":{}},"state":{"state":"running"}"#), from: "root")
        var child = try #require(transcript.subagent(id: "c1"))
        #expect(child.title == "One")
        #expect(child.canCancel)

        transcript.apply(try announce("c1", #","title":"Two""#), from: "root")
        child = try #require(transcript.subagent(id: "c1"))
        #expect(child.title == "Two")
        #expect(child.description == "Role")
        #expect(child.cwd == "/a")
        #expect(child.additionalDirectories == ["/b"])
        #expect(child.state == .running)
        #expect(child.canCancel)

        transcript.apply(try announce("c1", #","description":null,"cwd":null,"additionalDirectories":[],"capabilities":null,"state":null"#), from: "root")
        child = try #require(transcript.subagent(id: "c1"))
        #expect(child.title == "Two")
        #expect(child.description == nil)
        #expect(child.cwd == nil)
        #expect(child.additionalDirectories == [])
        #expect(!child.canCancel)
        #expect(child.state == nil)

        // A capability object replaces the whole set; one without `cancel` permits nothing.
        transcript.apply(try announce("c1", #","capabilities":{"cancel":{}}"#), from: "root")
        transcript.apply(try announce("c1", #","capabilities":{}"#), from: "root")
        #expect(transcript.subagent(id: "c1")?.canCancel == false)
        // A later announcement does not move it.
        transcript.apply(try announce("c9"), from: "root")
        transcript.apply(try announce("c1"), from: "c9")
        #expect(transcript.subagent(id: "c1")?.parentSessionId == nil)
    }

    // MARK: Linking and presentation

    @Test func aSessionReferenceLinksTheCallThatCameFirst() throws {
        var transcript = rooted()
        transcript.apply(try call("launch", toolName: "Task"))
        transcript.apply(try announce("c1", #","state":{"state":"running"}"#), from: "root")
        transcript.apply(try linking("launch", to: "c1"))
        transcript.apply(try call("x"), from: "c1")

        let child = try #require(transcript.subagent(id: "c1"))
        #expect(child.toolCallId == "launch")
        #expect(child.workID == "launch")
        #expect(transcript.subagent(forToolCall: "launch")?.id == "c1")
        #expect(transcript.mainItems.map(\.id) == ["tool:launch"])
        #expect(transcript.steps(ofToolCall: "launch").map(\.id) == ["subagent:c1/tool:x"])
        #expect(transcript.stepCalls()["launch"]?.map(\.toolCallId) == ["x"])
    }

    @Test func aCallInTheSameUpdateAsItsReferenceLinksToo() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1"), from: "root")
        transcript.apply(try call("spawn", session: "c1"))
        let child = try #require(transcript.subagent(id: "c1"))
        #expect(child.toolCallId == "spawn")
        // Its own id: the owner heard of it before any call.
        #expect(child.workID == "c1")
        #expect(transcript.mainItems.map(\.id) == ["tool:spawn"])
    }

    @Test func aLaterCallThatOnlyReferencesTheChildLeavesItsStandIn() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1", #","title":"Investigator","state":{"state":"running"}"#), from: "root")
        transcript.apply(text("Waiting on it."))
        transcript.apply(try call("wait", session: "c1"))
        transcript.apply(try call("x"), from: "c1")

        #expect(transcript.subagent(id: "c1")?.toolCallId == nil)
        #expect(transcript.mainItems.map(\.id) == ["tool:subagent:c1", "message-0", "tool:wait"])
        let (_, steps) = transcript.presentation()
        #expect(steps["subagent:c1"]?.map(\.id) == ["subagent:c1/tool:x"])
        #expect(steps["wait"] == nil)
    }

    @Test func aStandInTakesTheChildsTitleStateAndReplies() throws {
        var transcript = rooted()
        transcript.apply(text("Delegating."))
        transcript.apply(try announce("c1", #","title":"Investigator","state":{"state":"running"}"#), from: "root")
        transcript.apply(try update(#"{"sessionUpdate":"session_message","messageId":"out","senderSessionId":"root","recipientSessionId":"c1","content":[{"type":"text","text":"Find the bug"}]}"#), from: "root")
        transcript.apply(try update(#"{"sessionUpdate":"session_message","messageId":"in","senderSessionId":"root","recipientSessionId":"c1","content":[{"type":"text","text":"Find the bug"}]}"#), from: "c1")
        transcript.apply(text("Meanwhile."))

        var standIn = try #require(transcript.mainItems[1].toolCallValue)
        #expect(transcript.mainItems.map(\.id) == ["message-0", "tool:subagent:c1", "message-1"])
        #expect(standIn.title == "Investigator")
        #expect(standIn.startsSubagent)
        #expect(standIn.status == .inProgress)
        #expect(standIn.rawInput?["prompt"] == "Find the bug")
        #expect(transcript.transcript(ofSubagent: "c1")?.sessionMessages.map(\.content.text) == ["Find the bug"])

        transcript.apply(try update(#"{"sessionUpdate":"session_message_chunk","messageId":"reply","content":{"type":"text","text":"Found "}}"#), from: "root")
        transcript.apply(try update(#"{"sessionUpdate":"session_message_chunk","messageId":"reply","content":{"type":"text","text":"it."}}"#), from: "root")
        transcript.apply(try update(#"{"sessionUpdate":"session_message","messageId":"reply","senderSessionId":"c1","recipientSessionId":"root"}"#), from: "root")
        transcript.apply(try state("c1", #"{"state":"idle","stopReason":"end_turn"}"#), from: "root")
        standIn = try #require(transcript.mainItems[1].toolCallValue)
        #expect(standIn.status == .completed)
        #expect(standIn.content.contains(.content(.text("Found it."))))
        #expect(standIn.content.first == .session(sessionId: "c1"))

        transcript.apply(try state("c1", #"{"state":"idle","stopReason":"error","error":{"code":-32000,"message":"Auth"}}"#), from: "root")
        #expect(transcript.mainItems[1].toolCallValue?.status == .failed)
    }

    @Test func aProtocolChildWinsOverClaudesStepsOfTheSameCall() throws {
        var transcript = rooted()
        transcript.apply(try call("launch", toolName: "Agent"))
        transcript.apply(try call("meta-1", status: "completed", toolName: "Read", parent: "launch"))
        transcript.apply(try announce("c1", #","state":{"state":"running"}"#), from: "root")
        transcript.apply(try linking("launch", to: "c1"))
        transcript.apply(try call("meta-2", toolName: "Read", parent: "launch"))
        transcript.apply(try call("x"), from: "c1")

        #expect(transcript.mainItems.map(\.id) == ["tool:launch"])
        #expect(transcript.steps(ofToolCall: "launch").map(\.id) == ["subagent:c1/tool:x"])
        // Listed once, by the child.
        #expect(transcript.backgroundWork.map(\.toolCallId) == ["subagent:c1"])
        #expect(transcript.subagent(forToolCall: "subagent:c1")?.workID == "launch")
    }

    @Test func claudesStepsAloneStillGroupUnderTheirCall() throws {
        var transcript = rooted()
        transcript.apply(try call("launch", toolName: "Agent"))
        transcript.apply(try call("m1", toolName: "Read", parent: "launch"))
        transcript.apply(try call("orphan", toolName: "Read", parent: "never-came"))
        transcript.apply(text("Done"))

        #expect(transcript.mainItems.map(\.id) == ["tool:launch", "tool:orphan", "message-0"])
        #expect(transcript.steps(ofToolCall: "launch").map(\.id) == ["tool:m1"])
        #expect(transcript.backgroundWork.map(\.toolCallId) == ["launch"])
    }

    @Test func withoutSubagentsTheItemsComeBackAsTheyAre() {
        var transcript = rooted()
        transcript.apply(text("Hi"))
        #expect(transcript.mainItems == transcript.items)
        #expect(transcript.presentation().steps.isEmpty)
    }

    // MARK: Running and ending

    @Test func runningFollowsTheReportedStateOrTheLinkingCall() throws {
        var transcript = rooted()
        transcript.apply(try call("launch"))
        transcript.apply(try announce("c1"), from: "root")
        transcript.apply(try linking("launch", to: "c1"))
        var child = try #require(transcript.subagent(id: "c1"))
        #expect(transcript.isRunning(child), "unreported, and its call is unfinished")

        transcript.apply(try update(#"{"sessionUpdate":"tool_call_update","toolCallId":"launch","status":"completed"}"#))
        child = try #require(transcript.subagent(id: "c1"))
        #expect(!transcript.isRunning(child))

        transcript.apply(try state("c1", #"{"state":"requires_action"}"#), from: "root")
        child = try #require(transcript.subagent(id: "c1"))
        #expect(transcript.isRunning(child))

        transcript.apply(try state("c1", #"{"state":"unknown"}"#), from: "root")
        child = try #require(transcript.subagent(id: "c1"))
        #expect(!transcript.isRunning(child))
    }

    @Test func theTurnsEndDoesNotCancelARunningChild() throws {
        var transcript = rooted()
        transcript.apply(try call("launch"))
        transcript.apply(try call("other"))
        transcript.apply(try announce("c1", #","state":{"state":"running"}"#), from: "root")
        transcript.apply(try linking("launch", to: "c1"))
        transcript.apply(try call("x"), from: "c1")
        transcript.endTurn(.endTurn)

        #expect(transcript.toolCall(id: "other")?.status == .cancelled)
        #expect(transcript.toolCall(id: "launch")?.status == .inProgress)
        #expect(transcript.toolCall(id: "x", in: "c1")?.status == .inProgress)
        #expect(transcript.backgroundWork.map(\.toolCallId) == ["subagent:c1"])

        // Its own cancellation is what ends its calls.
        transcript.apply(try state("c1", #"{"state":"idle","stopReason":"cancelled"}"#), from: "root")
        #expect(transcript.toolCall(id: "x", in: "c1")?.status == .cancelled)
        #expect(transcript.backgroundWork.isEmpty)
    }

    @Test func theReplaysEndLeavesNoChildRunning() throws {
        var transcript = rooted()
        transcript.beginReplay()
        transcript.apply(try announce("c1", #","capabilities":{"cancel":{}},"state":{"state":"running"}"#), from: "root")
        transcript.apply(try call("x"), from: "c1")
        transcript.apply(.userMessageChunk(ContentChunk(content: .text("Go"))), from: "c1")
        #expect(transcript.transcript(ofSubagent: "c1")?.isReplaying == true)
        transcript.endReplay()

        let child = try #require(transcript.subagent(id: "c1"))
        #expect(child.state == nil)
        #expect(!child.canCancel)
        #expect(!transcript.isRunning(child))
        #expect(transcript.backgroundWork.isEmpty)
        #expect(transcript.transcript(ofSubagent: "c1")?.isReplaying == false)
        #expect(transcript.toolCall(id: "x", in: "c1")?.status == .cancelled)
        #expect(transcript.transcript(ofSubagent: "c1")?.items.last?.message?.text == "Go")

        // What the agent says after the replay counts.
        transcript.apply(try announce("c1", #","capabilities":{"cancel":{}},"state":{"state":"running"}"#), from: "root")
        #expect(transcript.subagent(id: "c1")?.canCancel == true)
    }

    @Test func theProcessEndingLeavesAChildsWorkUnknown() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1", #","capabilities":{"cancel":{}},"state":{"state":"running"}"#), from: "root")
        transcript.apply(try announce("c2", #","state":{"state":"idle","stopReason":"end_turn"}"#), from: "root")
        transcript.endBackgroundWork()
        #expect(transcript.subagent(id: "c1")?.state == .unknown)
        #expect(transcript.subagent(id: "c1")?.canCancel == false)
        #expect(transcript.subagent(id: "c2")?.state == .idle(stopReason: .endTurn, error: nil))
        #expect(transcript.backgroundWork.isEmpty)
    }

    @Test func questionsOfAChildAreRecordedInItsTranscript() throws {
        var transcript = rooted()
        transcript.apply(try announce("c1"), from: "root")
        let id = transcript.appendQuestion(message: "Which?", toolCallId: nil, in: "c1")
        #expect(id == "subagent:c1/question-0")
        transcript.setQuestionOutcome(.declined, id: id)
        #expect(transcript.question(id: id)?.outcome == .declined)
        #expect(transcript.items.isEmpty)
    }

    @Test func aMessageChunkBeforeItsUpsertStartsTheMessage() throws {
        var transcript = rooted()
        transcript.apply(try update(#"{"sessionUpdate":"session_message_chunk","messageId":"m","content":{"type":"text","text":"Hi"}}"#))
        transcript.apply(try update(#"{"sessionUpdate":"session_message","messageId":"m","senderSessionId":"x"}"#))
        #expect(transcript.sessionMessages.map(\.content.text) == ["Hi"])
        #expect(transcript.sessionMessages.first?.senderSessionId == "x")
        transcript.apply(try update(#"{"sessionUpdate":"session_message","messageId":"m","content":[]}"#))
        #expect(transcript.sessionMessages.first?.content.text == "")
        #expect(transcript.items.isEmpty)
    }
}
