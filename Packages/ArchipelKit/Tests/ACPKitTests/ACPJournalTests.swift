@testable import ACPKit
import Foundation
import Testing

/// Lines of a conversation, as they go over the pipe.
private enum Lines {
    static func request(_ id: Int, _ method: String, _ params: String = "{}") -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"\#(method)","params":\#(params)}"#.utf8 + [0x0A])
    }

    static func answer(_ id: String, _ result: String = "{}") -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8 + [0x0A])
    }

    static func update(_ update: String, session: String = "s") -> Data {
        Data(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":\#(update)}}"#.utf8 + [0x0A])
    }

    static func text(_ text: String) -> Data { update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"\#(text)"}}"#) }

    static func permission(_ id: String, session: String = "s") -> Data {
        Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"session/request_permission","params":{"sessionId":"\#(session)","toolCall":{"toolCallId":"t"},"options":[{"optionId":"yes","name":"Yes","kind":"allow_once"}]}}"#.utf8 + [0x0A])
    }

    static let initialize = request(0, "initialize", #"{"protocolVersion":1,"clientCapabilities":{"elicitation":{"form":{}}}}"#)
    static let initialized = answer("0", #"{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}"#)
    static let newSession = request(1, "session/new", #"{"cwd":"/w","mcpServers":[]}"#)
    static let sessionOpened = answer("1", #"{"sessionId":"s"}"#)
    static func prompt(_ id: Int, _ text: String) -> Data { request(id, "session/prompt", #"{"sessionId":"s","prompt":[{"type":"text","text":"\#(text)"}]}"#) }
    static let start: [ACPRecording.Entry] = [.sent(initialize, nil), .received(initialized), .sent(newSession, nil), .received(sessionOpened)]
}

private func recording(_ entries: [ACPRecording.Entry]) -> ACPRecording {
    var recording = ACPRecording()
    recording.entries = entries
    return recording
}

struct ACPJournalTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "journal-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "chat.journal") }

    private func contents() throws -> ACPRecording { try #require(ACPJournal.open(at: url)).recording }

    /// Waits for a trim that some append started.
    private func trimmed(_ journal: ACPJournal) async throws {
        while journal.isTrimming { try await Task.sleep(for: .milliseconds(1)) }
    }

    private func write(_ entries: [ACPRecording.Entry], to journal: ACPJournal) {
        for entry in entries {
            switch entry {
            case let .received(bytes): #expect(journal.received(bytes))
            case let .sent(line, note): #expect(journal.sent(line, note: note))
            case let .note(key, data): journal.setNote(data, for: key)
            default: Issue.record("not something that is recorded")
            }
        }
    }

    @Test func keepsEverythingInOrderAndToItself() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries = Lines.start + [
            .note(key: "a", Data("queued".utf8)), .sent(Lines.prompt(2, "Hi"), ACPNote(data: Data("shown".utf8), clears: "a")),
            .received(Data("half a li".utf8)), .note(key: "b", Data()), .received(Data([0, 0x0A, 255])),
        ]
        let journal = try ACPJournal.create(at: url, agent: "agent-1")
        write(entries, to: journal)
        let (again, read) = try #require(ACPJournal.open(at: url))
        #expect(again.agent == "agent-1" && read.entries == entries && read.isComplete)
        #expect(read.receivedEnd == UInt64(Lines.initialized.count + Lines.sessionOpened.count + 12))
        #expect(read.sentStart == 0 && read.sentBytes == Lines.initialize + Lines.newSession + Lines.prompt(2, "Hi"))
        #expect(read.notes.map(\.key) == ["b"])
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test(arguments: [ACPMethod.sessionNew, ACPMethod.sessionLoad, ACPMethod.sessionResume]) func leavesOutTheTokensOfServers(_ method: String) throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let line = Lines.request(1, method, #"{"sessionId":"s","cwd":"/w","mcpServers":[{"name":"x","command":"/x","args":[],"env":[{"name":"KEY","value":"hunter2"}]}]}"#)
        let journal = try ACPJournal.create(at: url, agent: "a")
        write([.sent(line, nil)], to: journal)
        #expect(try Data(contentsOf: url).range(of: Data("hunter2".utf8)) == nil)
        let kept = try contents().sentBytes
        #expect(kept.count == line.count && kept.last == 0x0A)
        guard case let .request(_, sent, params) = try JSONRPCMessage.decode(kept) else { Issue.record("not a request"); return }
        #expect(sent == method && params?["sessionId"] == "s" && params?["mcpServers"] == [])
        // Anyone may talk about servers.
        let prompt = Lines.prompt(2, "mcpServers hunter2")
        write([.sent(prompt, nil)], to: journal)
        #expect(try contents().sentBytes == kept + prompt)
    }

    /// Cut anywhere, a journal is the one from before the record that was cut, and can be gone on with.
    @Test func aCutAnywhereLosesOnlyWhatWasNotWritten() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let entries: [ACPRecording.Entry] = [
            .sent(Lines.initialize, nil), .received(Lines.initialized), .note(key: "k", Data("x".utf8)), .sent(Lines.prompt(1, "Hi"), ACPNote(clears: "k")), .received(Data("tail".utf8)),
        ]
        let journal = try ACPJournal.create(at: url, agent: "a")
        var ends = [try Data(contentsOf: url).count]
        for entry in entries {
            write([entry], to: journal)
            ends.append(try Data(contentsOf: url).count)
        }
        journal.close()
        let whole = try Data(contentsOf: url)
        for length in 0...whole.count {
            try whole.prefix(length).write(to: url)
            guard let kept = ends.lastIndex(where: { $0 <= length }) else {
                #expect(ACPJournal.open(at: url) == nil)
                continue
            }
            let (cut, read) = try #require(ACPJournal.open(at: url))
            #expect(read.entries == Array(entries[..<kept]), "cut at \(length)")
            write([.received(Data("more".utf8))], to: cut)
            #expect(try contents().entries == Array(entries[..<kept]) + [.received(Data("more".utf8))], "cut at \(length)")
        }
    }

    /// What a power cut can leave: a file of the right length without its content.
    @Test func aDamagedRecordEndsIt() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try ACPJournal.create(at: url, agent: "a")
        write([.received(Data("one\n".utf8)), .received(Data("two\n".utf8)), .received(Data("three\n".utf8))], to: journal)
        var bytes = try Data(contentsOf: url)
        let two = try #require(bytes.firstRange(of: Data("two".utf8)))
        bytes.replaceSubrange(two, with: [0, 0, 0])
        try bytes.write(to: url)
        #expect(try contents().entries == [.received(Data("one\n".utf8))])
        try Data(repeating: 0, count: 4096).write(to: url)
        #expect(ACPJournal.open(at: url) == nil)
    }

    @Test func recordsNothingOnceClosedAndLeavesASuccessorAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try ACPJournal.create(at: url, agent: "first")
        first.close()
        #expect(!first.received(Data("x".utf8)) && !first.sent(Data("x".utf8)))
        first.setNote(Data("x".utf8), for: "x")
        #expect(try contents().entries.isEmpty)

        let second = try ACPJournal.create(at: url, agent: "second")
        let third = try ACPJournal.create(at: url, agent: "third")
        second.remove()
        #expect(ACPJournal.open(at: url)?.journal.agent == "third")
        third.remove()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func keepsToItsLimitAndWhatTheConnectionNeeds() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let limits = ACPJournal.Limits(size: 60_000, kept: 20_000)
        let journal = try ACPJournal.create(at: url, agent: "a", limits: limits)
        write(Lines.start, to: journal)
        write([
            .received(Lines.update(#"{"sessionUpdate":"session_info_update","title":"Old"}"#)),
            .received(Lines.update(#"{"sessionUpdate":"session_info_update","title":"New"}"#)),
            .sent(Lines.request(2, "session/set_mode", #"{"sessionId":"s","modeId":"plan"}"#), nil), .received(Lines.answer("2")),
            .note(key: "sent", Data("1".utf8)), .note(key: "waiting", Data("2".utf8)),
            .sent(Lines.prompt(3, "first"), ACPNote(clears: "sent")), .received(Lines.answer("3", #"{"stopReason":"end_turn"}"#)),
            .sent(Lines.prompt(4, "running"), nil),
            .received(Lines.permission(#""answered""#)), .sent(Lines.answer(#""answered""#, #"{"outcome":{"outcome":"cancelled"}}"#), nil),
            .received(Lines.permission(#""open""#)),
        ], to: journal)
        var sent = 0, received = 0
        for number in 0..<3000 {
            let line = Lines.text("n\(number) ")
            // In pieces that don't end where lines do.
            write([.received(line.prefix(30)), .received(line.dropFirst(30))], to: journal)
            received += line.count
            if number.isMultiple(of: 10) {
                let line = Lines.request(100 + number, "session/list")
                write([.sent(line, nil), .received(Lines.answer(String(100 + number)))], to: journal)
                sent += line.count
                received += Lines.answer(String(100 + number)).count
            }
            try await trimmed(journal)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? .max <= limits.size)
        }
        write([.received(Data("half".utf8))], to: journal)

        let read = try contents()
        #expect(!read.isComplete && read.notes.map(\.key) == ["waiting"])
        let texts = read.entries.compactMap { if case let .received(bytes) = $0 { bytes } else { nil } }.reduce(Data(), +)
        #expect(String(decoding: texts, as: UTF8.self).hasSuffix(#""n2999 "}}}}"# + "\nhalf"))
        // Positions still count from the very beginning.
        let before = Lines.start + [
            .received(Lines.update(#"{"sessionUpdate":"session_info_update","title":"Old"}"#)), .received(Lines.update(#"{"sessionUpdate":"session_info_update","title":"New"}"#)),
            .received(Lines.answer("2")), .received(Lines.answer("3", #"{"stopReason":"end_turn"}"#)), .received(Lines.permission(#""answered""#)), .received(Lines.permission(#""open""#)),
            .sent(Lines.request(2, "session/set_mode", #"{"sessionId":"s","modeId":"plan"}"#), nil), .sent(Lines.prompt(3, "first"), nil), .sent(Lines.prompt(4, "running"), nil),
            .sent(Lines.answer(#""answered""#, #"{"outcome":{"outcome":"cancelled"}}"#), nil),
        ]
        #expect(read.receivedEnd == recording(before).receivedEnd + UInt64(received + 4))
        #expect(read.sentStart + UInt64(read.sentBytes.count) == UInt64(recording(before).sentBytes.count + sent))

        let client = ACPClient(continuing: read)
        var iterator = client.events.makeAsyncIterator()
        let past = await events(from: &iterator) { if case .pastEnded = $0 { true } else { false } }
        #expect(past.last == .pastEnded(ACPPastEnd(unanswered: ["session/prompt"], isComplete: false)))
        #expect(await client.connection.openAgentRequests.map(\.id) == [.string("open")])
        let titles = past.compactMap { if case let .sessionInfo(info)? = $0.update { info.title } else { nil } }
        #expect(titles == ["New"])
        #expect(past.contains(.recorded(.modeSet(sessionId: "s", modeId: "plan"))))
        #expect(past.contains(.recorded(.sessionOpened(sessionId: "s", SessionSetup(), isNew: true))))
        let prompts = past.compactMap { if case let .recorded(.promptSent(prompt, _)) = $0 { prompt.prompt } else { nil } }
        #expect(prompts == [[.text("running")]])
        await client.shutdown()
    }

    /// It takes seconds for a big file, and whoever appends is the main thread or the agent's output.
    @Test func nobodyWaitsForATrim() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try ACPJournal.create(at: url, agent: "a", limits: .init(size: 20_000, kept: 5000))
        write(Lines.start, to: journal)
        ACPJournal.trimming.suspend()
        for number in 0..<400 { write([.received(Lines.text("n\(number) "))], to: journal) }
        journal.setNote(Data("kept".utf8), for: "note")
        #expect(journal.isTrimming)
        ACPJournal.trimming.resume()
        try await trimmed(journal)
        write([.received(Lines.text("last"))], to: journal)
        // Everything from after the trim began is there, and what was dropped is from before.
        let read = try contents()
        let text = String(decoding: read.entries.reduce(into: Data()) { if case let .received(bytes) = $1 { $0 += bytes } }, as: UTF8.self)
        #expect(!read.isComplete && !text.contains(#""n0 ""#) && read.notes.map(\.key) == ["note"])
        for number in 370..<400 { #expect(text.contains("\"n\(number) \"")) }
        #expect(text.hasSuffix(String(decoding: Lines.text("last"), as: UTF8.self)))
        let whole = (Lines.initialized + Lines.sessionOpened).count + (0..<400).reduce(0) { $0 + Lines.text("n\($1) ").count }
        #expect(read.receivedEnd == UInt64(whole + Lines.text("last").count))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["chat.journal"])
    }

    /// Nothing can be dropped from a single line, so it is given up rather than kept wrong.
    @Test func anEndlessLineMakesItUseless() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = try ACPJournal.create(at: url, agent: "a", limits: .init(size: 10_000, kept: 5000))
        for _ in 0..<100 {
            #expect(journal.received(Data(repeating: 65, count: 1000)))
            try await trimmed(journal)
        }
        #expect(ACPJournal.open(at: url) == nil)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int ?? .max < 1000)
    }
}

struct ACPContinuingTests {
    /// Continues `entries` and returns the events up to the end of the past.
    private func relive(_ entries: [ACPRecording.Entry]) async -> (ACPClient, AsyncStream<ACPEvent>.Iterator, [ACPEvent]) {
        let client = ACPClient(continuing: recording(entries))
        var iterator = client.events.makeAsyncIterator()
        let past = await events(from: &iterator) { if case .pastEnded = $0 { true } else { false } }
        return (client, iterator, past)
    }

    @Test func goesOnWhereItStopped() async throws {
        let prompt = PromptRequest(sessionId: "s", prompt: [.text("Go")])
        var (client, live, past) = await relive(Lines.start + [
            .sent(Lines.prompt(2, "Go"), ACPNote(data: Data("n".utf8), clears: "k")), .received(Lines.text("one") + Lines.permission("0")),
            .sent(Lines.answer("0", #"{"outcome":{"outcome":"selected","optionId":"yes"}}"#), nil),
            .received(Lines.permission("7") + Lines.text("two").prefix(20)),
        ])
        #expect(past.count == 9)
        guard case let .recorded(.initialized(response)) = past[0] else { Issue.record("\(past)"); return }
        #expect(response.agentCapabilities.loadSession)
        #expect(past[1] == .recorded(.sessionOpened(sessionId: "s", SessionSetup(), isNew: true)))
        #expect(past[2] == .recorded(.promptSent(prompt, note: Data("n".utf8))) && past[3] == .recorded(.noteCleared(key: "k")))
        #expect(past[6] == .recorded(.permissionAnswered(id: .int(0), .selected(optionId: "yes"))))
        #expect(past[8] == .pastEnded(ACPPastEnd(unanswered: ["session/prompt"], isComplete: true)))

        let (transport, end) = InMemoryTransport.pair()
        let agent = FakeAgent(end)
        // Before the pipe is there, which is when a user answers with the machine offline.
        #expect(await client.respond(toPermission: .int(7), with: .selected(optionId: "yes")))
        #expect(await !client.respond(toPermission: .int(0), with: .selected(optionId: "yes")))
        try end.sendRaw(Lines.text("two").dropFirst(20))
        await client.attach(transport, backlog: Lines.text("two").count - 20)
        #expect(await live.next()?.update == .agentMessageChunk(ContentChunk(content: .text("two"))))
        #expect(await live.next() == .caughtUp)
        // The first thing the agent hears is new: nothing recorded is said again.
        var inbox = agent.inbox.makeAsyncIterator()
        #expect(try await inbox.response().id == .int(7))
        try agent.respond(to: .int(2), result: ["stopReason": "end_turn"])
        #expect(await live.next()?.isPromptFinished == true)
        try await client.prompt(sessionId: "s", blocks: [.text("Next")])
        #expect(try await inbox.request("session/prompt").id == .int(3))
        await client.shutdown()
    }

    /// The app died after it got a request it answers by itself, before the answer was recorded.
    @Test func answersWhatWasLeftUnanswered() async throws {
        let unknown = Data(#"{"jsonrpc":"2.0","id":5,"method":"fs/read","params":{}}"#.utf8 + [0x0A])
        let refusal = Data(#"{"jsonrpc":"2.0","id":5,"error":{"code":-32601,"message":"no"}}"#.utf8 + [0x0A])
        for isAnswered in [false, true] {
            let (client, _, _) = await relive(Lines.start + [.received(unknown)] + (isAnswered ? [.sent(refusal, nil)] : []))
            let (transport, end) = InMemoryTransport.pair()
            let agent = FakeAgent(end)
            await client.attach(transport)
            try await client.prompt(sessionId: "s", blocks: [])
            var inbox = agent.inbox.makeAsyncIterator()
            if !isAnswered {
                let answer = try await inbox.response()
                #expect(answer.id == .int(5) && answer.result == .failure(JSONRPCError(code: -32601, message: "Method not found: fs/read")))
            }
            _ = try await inbox.request("session/prompt")
            await client.shutdown()
        }
    }

    @Test func anAnswerToARequestNobodyWaitsForAnyMoreStillCounts() async throws {
        var (client, live, past) = await relive(Lines.start + [
            .sent(Lines.request(2, "session/set_config_option", #"{"sessionId":"s","configId":"model","value":"big"}"#), nil),
            .sent(Lines.request(3, "session/list"), nil),
        ])
        #expect(past.last == .pastEnded(ACPPastEnd(unanswered: ["session/set_config_option", "session/list"], isComplete: true)))
        let (transport, end) = InMemoryTransport.pair()
        let agent = FakeAgent(end)
        await client.attach(transport)
        #expect(await live.next() == .caughtUp)
        try agent.respond(to: .int(3), result: [:])
        try agent.respond(to: .int(2), result: [:])
        #expect(await live.next() == .recorded(.configOptionSet(sessionId: "s", configId: "model", value: "big", options: [])))
        await client.shutdown()
    }

    /// Questions are only taken in the modes the recorded `initialize` offered.
    @Test func knowsWhatWasAdvertised() async throws {
        func question(_ id: Int, _ mode: String) -> Data {
            Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"elicitation/create","params":{"sessionId":"s","mode":"\#(mode)","elicitationId":"e","url":"https://a.b","message":"?","requestedSchema":{"type":"object","properties":{}}}}"#.utf8 + [0x0A])
        }
        let (client, _, _) = await relive(Lines.start + [.received(question(1, "form") + question(2, "url"))])
        #expect(await client.connection.openAgentRequests.map(\.id) == [.int(1)])
        await client.shutdown()
    }

    @Test func aReplayInItIsStillAReplay() async throws {
        let load = Lines.request(1, "session/load", #"{"sessionId":"s","cwd":"/w","mcpServers":[]}"#)
        let (client, _, past) = await relive([.sent(load, nil), .received(Lines.text("old") + Lines.answer("1"))])
        #expect(past.first == .replayStarted(sessionId: "s") && past.count == 4)
        #expect(past[2] == .sessionLoaded(sessionId: "s", result: .success(SessionSetup())))
        await client.shutdown()
        let (cut, _, half) = await relive([.sent(load, nil), .received(Lines.text("old"))])
        #expect(half.last == .pastEnded(ACPPastEnd(unanswered: ["session/load"], isComplete: true)))
        await cut.shutdown()
    }

    @Test func survivesAnythingInIt() async throws {
        let junk = [Data([0, 255, 10]), Data("{}\n[]\n\"x\"\n".utf8), Data(#"{"id":99,"result":{}}"#.utf8 + [10]), Data(#"{"id":{},"method":3}"#.utf8 + [10])]
        let (client, _, past) = await relive(junk.map { .received($0) } + junk.map { .sent($0, nil) } + Lines.start)
        #expect(past.last == .pastEnded(ACPPastEnd(unanswered: [], isComplete: true)))
        await client.shutdown()
    }
}
