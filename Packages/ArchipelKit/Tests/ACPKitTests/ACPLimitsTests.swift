@testable import ACPKit
import Foundation
import Synchronization
import Testing

private func text(_ text: String) -> SessionUpdate { .agentMessageChunk(ContentChunk(content: .text(text))) }

private func call(_ id: String, _ output: String, content: [ToolCallContent]? = nil) -> SessionUpdate {
    .toolCall(ToolCall(toolCallId: id, title: id, status: .completed, content: content ?? [.content(.text(output))], rawInput: ["command": .string(id)]))
}

struct ChatTranscriptLimitsTests {
    private func transcript(text: Int = 1000, total: Int = 100_000, subagents: Int = 5) -> ChatTranscript {
        var transcript = ChatTranscript(limits: ChatTranscriptLimits(text: text, total: total, subagents: subagents))
        transcript.sessionID = "s"
        return transcript
    }

    @Test func anEndlessMessageKeepsItsStartAndItsEnd() throws {
        var transcript = transcript()
        for number in 0..<5000 { transcript.apply(text("\(number) é "), from: "s") }
        let kept = try #require(transcript.items.first?.message?.text)
        #expect(kept.utf8.count < 1500 && kept.hasPrefix("0 é 1 é ") && kept.hasSuffix("4999 é "))
        #expect(kept.components(separatedBy: String.leftOutNote).count == 2)
        #expect(transcript.items.count == 1 && !transcript.isMissingBeginning)
    }

    @Test func endlessCommandOutputKeepsItsStartAndItsEnd() throws {
        var transcript = transcript()
        transcript.apply(call("a", ""), from: "s")
        for number in 0..<2000 {
            transcript.apply(.toolCallUpdate(ToolCallUpdate(toolCallId: "a", meta: ["terminal_output_delta": ["data": .string("\(number)\n")]])), from: "s")
        }
        let output = try #require(transcript.toolCall(id: "a")?.terminalOutput)
        #expect(output.utf8.count < 1500 && output.hasPrefix("0\n1\n") && output.hasSuffix("1999\n"))
    }

    /// What was said is worth more than what a command printed long ago.
    @Test func theOldestOutputGoesFirst() throws {
        var transcript = transcript(text: 50_000, total: 200_000)
        for number in 0..<20 {
            transcript.apply(text("reply \(number)"), from: "s")
            transcript.apply(call("c\(number)", String(repeating: "x", count: 20_000)), from: "s")
        }
        #expect(transcript.weight <= 200_000 && transcript.items.count == 40 && !transcript.isMissingBeginning)
        #expect(transcript.items.compactMap(\.message?.text) == (0..<20).map { "reply \($0)" })
        let first = try #require(transcript.toolCall(id: "c0")), last = try #require(transcript.toolCall(id: "c19"))
        #expect(first.content.first?.weight ?? 0 < 3000 && first.title == "c0" && first.rawInput == ["command": "c0"])
        #expect(last.content == [.content(.text(String(repeating: "x", count: 20_000)))])
    }

    @Test func thenTheOldestMessages() throws {
        var transcript = transcript()
        for number in 0..<1000 {
            transcript.apply(text("m\(number)"), from: "s")
            transcript.apply(call("c\(number)", "o"), from: "s")
        }
        #expect(transcript.isMissingBeginning && transcript.weight <= 100_000 && transcript.items.count > 20)
        // What points at an item still finds it.
        #expect(transcript.lastAgentText == "m999" && transcript.toolCall(id: "c999")?.title == "c999" && transcript.toolCall(id: "c0") == nil)
        transcript.apply(.toolCallUpdate(ToolCallUpdate(toolCallId: "c998", title: "new")), from: "s")
        #expect(transcript.items.compactMap(\.toolCallValue).filter { $0.title == "new" }.map(\.toolCallId) == ["c998"])
        #expect(Set(transcript.items.map(\.id)).count == transcript.items.count)
    }

    @Test func plansAndMessagesBetweenAgentsAreBounded() {
        var transcript = transcript()
        for number in 0..<2000 {
            transcript.apply(.planUpdate(.markdown(planId: "p\(number)", content: String(repeating: "x", count: 900), path: nil)), from: "s")
            transcript.apply(.sessionMessageChunk(SessionMessageChunk(messageId: "m\(number)", content: .text("hello"))), from: "s")
        }
        #expect(transcript.weight <= 100_000)
        #expect(transcript.plans.last?.id == "p1999" && transcript.activePlanID == "p1999" && transcript.sessionMessages.last?.messageId == "m1999")
    }

    @Test func subagentsAreBoundedInNumberSizeAndDepth() throws {
        var transcript = transcript(subagents: 3)
        func announce(_ id: String, by parent: String) { transcript.apply(.subagent(SubagentUpdate(sessionId: id, state: .set(.running))), from: parent) }
        for id in ["a", "b", "c", "d"] { announce(id, by: "s") }
        #expect(transcript.subagents.map(\.id) == ["a", "b", "c"])
        #expect(transcript.apply(text("x"), from: "d") == .dropped)
        for number in 0..<500 {
            for id in ["a", "b", "c"] { transcript.apply(call("\(id)\(number)", String(repeating: "x", count: 900)), from: id) }
        }
        #expect(transcript.weight <= 100_000)
        #expect(transcript.toolCall(id: "c499", in: "c")?.title == "c499")
        _ = transcript.presentation()

        // Each inside the one before, for an agent on this Mac as well: they are gone through by recursion.
        var deep = ChatTranscript()
        deep.sessionID = "s"
        var parent = "s"
        for number in 0..<20_000 {
            deep.apply(.subagent(SubagentUpdate(sessionId: "n\(number)", state: .set(.running))), from: parent)
            parent = "n\(number)"
        }
        #expect(deep.subagents.count == ChatTranscript.subagentDepth)
        _ = (deep.presentation(), deep.backgroundWork)
    }

    @Test func anOrdinaryLongChatLosesNothing() {
        var limited = ChatTranscript(limits: .remote)
        var whole = ChatTranscript()
        (limited.sessionID, whole.sessionID) = ("s", "s")
        for number in 0..<3000 {
            for update in [text("Reply \(number). " + String(repeating: "word ", count: 200)), call("c\(number)", String(repeating: "line\n", count: 1000))] {
                limited.apply(update, from: "s")
                whole.apply(update, from: "s")
            }
        }
        #expect(limited.items == whole.items && !limited.isMissingBeginning)
    }
}

struct ACPLimitsTests {
    private func message(_ update: String) -> Data {
        Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s","update":\#(update)}}"#.utf8 + [0x0A])
    }

    @Test func longTextsAreShortenedOnTheWayIn() async throws {
        let (transport, agent) = InMemoryTransport.pair()
        let client = ACPClient(transport: transport, limits: .remote)
        var events = client.events.makeAsyncIterator()
        let long = String(repeating: "x", count: 3 << 20)
        try agent.sendRaw(message(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a\#(long)z"}}"#))
        guard case let .agentMessageChunk(chunk) = await events.next()?.update, let text = chunk.content.text else { Issue.record("no text"); return }
        #expect(text.utf8.count < 1 << 21 && text.hasPrefix("ax") && text.hasSuffix("xz") && text.contains(String.leftOutNote))
        #expect(await events.next() == .read(bytes: message(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a\#(long)z"}}"#).count))
        client.handled(.max / 2)

        // A picture is not cut, and a command says where something is missing.
        try agent.sendRaw(message(#"{"sessionUpdate":"tool_call","toolCallId":"t","title":"\#(long)","rawInput":{"command":"\#(long)"},"content":[{"type":"content","content":{"type":"image","data":"\#(long)","mimeType":"image/png"}},{"type":"diff","path":"/a","oldText":"\#(long)","newText":"\#(long)"}]}"#))
        guard case let .toolCall(call) = await events.next()?.update else { Issue.record("no call"); return }
        #expect(call.content == [.content(.image(data: long, mimeType: "image/png")), .content(.text("/a\n" + .leftOutNote))])
        #expect(call.rawInput?["command"]?.stringValue?.contains(String.leftOutNote) == true && call.title.utf8.count < 1 << 21)
        _ = await events.next()

        // Nobody has names this long, and nothing is lost with them.
        try agent.sendRaw(message(#"{"sessionUpdate":"current_mode_update","currentModeId":"\#(long)"}"#))
        try agent.sendRaw(message(#"{"sessionUpdate":"session_info_update","title":"\#(String(repeating: "t", count: 10_000))"}"#))
        _ = await events.next()
        guard case let .sessionInfo(info) = await events.next()?.update else { Issue.record("no title"); return }
        #expect(info.title?.utf8.count ?? .max < 5000)
        await client.shutdown()
    }

    @Test func onlySoManyAndSoLargeRequestsWait() async throws {
        let (transport, end) = InMemoryTransport.pair()
        var limits = ACPLimits.local
        (limits.request, limits.openRequests) = (1000, 2)
        let client = ACPClient(transport: transport, limits: limits)
        let agent = FakeAgent(end)
        var inbox = agent.inbox.makeAsyncIterator()
        func ask(_ id: Int, title: String = "") throws {
            try end.sendRaw(Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"session/request_permission","params":{"sessionId":"s","toolCall":{"toolCallId":"t","title":"\#(title)"},"options":[]}}"#.utf8 + [0x0A]))
        }
        try ask(1, title: String(repeating: "x", count: 1000))
        #expect(try await inbox.response().id == .int(1))
        for id in 2...4 { try ask(id) }
        #expect(try await inbox.response().id == .int(4))
        #expect(await client.connection.openPermissionRequests == [.int(2), .int(3)])
        // There is room again once one is answered.
        await client.respond(toPermission: .int(2), with: .cancelled)
        _ = try await inbox.response()
        try ask(5)
        try await Task.sleep(for: .milliseconds(1))
        while await client.connection.openPermissionRequests != [.int(3), .int(5)] { try await Task.sleep(for: .milliseconds(1)) }
        await client.shutdown()
    }

    /// A transport that counts what was asked of it, as one on another machine sends no more than that.
    private final class PullingTransport: ACPTransport {
        let incoming: AsyncStream<Data>
        let pulled = Counter()

        init(_ chunk: Data) {
            incoming = AsyncStream { [pulled] in
                pulled.add()
                return chunk
            }
        }

        func send(_ line: Data) async throws {}
        func closeReason() async -> ACPCloseReason { .endOfStream }
        func close() async {}
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        func add() { value.withLock { $0 += 1 } }
        var count: Int { value.withLock { $0 } }
    }

    @Test func theAgentWaitsForWhoeverReads() async throws {
        let line = message(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(String(repeating: "x", count: 1000))"}}"#)
        let transport = PullingTransport(line)
        var limits = ACPLimits.local
        limits.unhandled = 10 * line.count
        let client = ACPClient(transport: transport, limits: limits)
        while transport.pulled.count < 11 { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.pulled.count == 11)
        // As much again for what was taken.
        var handled = 0
        for await event in client.events {
            guard case let .read(bytes) = event else { continue }
            client.handled(bytes)
            handled += 1
            if handled == 5 { break }
        }
        while transport.pulled.count < 16 { try await Task.sleep(for: .milliseconds(1)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(transport.pulled.count == 16)
        // Nothing is left waiting when it is over.
        await client.shutdown()
        #expect(await client.connection.closeReason == .closedByClient)
    }

    @Test func aPromptThatWaitsCanBeTakenBack() async throws {
        let client = ACPClient(continuing: ACPRecording())
        try await client.prompt(sessionId: "s", blocks: [.text("one")])
        #expect(await !client.withdrawPrompt(sessionId: "other"))
        #expect(await client.withdrawPrompt(sessionId: "s"))
        #expect(await !client.withdrawPrompt(sessionId: "s"))
        try await client.prompt(sessionId: "s", blocks: [.text("two")])
        let (transport, end) = InMemoryTransport.pair()
        let agent = FakeAgent(end)
        await client.attach(transport)
        var inbox = agent.inbox.makeAsyncIterator()
        let prompt = try await inbox.request("session/prompt")
        #expect(prompt.params["prompt"] == [["type": "text", "text": "two"]])
        #expect(await !client.withdrawPrompt(sessionId: "s"))
        await client.shutdown()
    }
}
