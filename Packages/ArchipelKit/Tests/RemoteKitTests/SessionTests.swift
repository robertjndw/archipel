@testable import ACPKit
import Foundation
import Synchronization
import TestSupport
import Testing
@testable import RemoteKit

private func terminal(window: Int = 32 * 1024, inputLimit: Int = 1 << 20) -> SessionChannel {
    SessionChannel(id: "t", kind: .terminal, window: window, inputLimit: inputLimit, size: TerminalSize(columns: 80, rows: 24))
}

private func stdio(window: Int = 32 * 1024, inputLimit: Int = 1 << 20, from start: UInt64 = 0) -> SessionChannel {
    SessionChannel(id: "s", kind: .stdio, window: window, inputLimit: inputLimit, from: start)
}

private extension FakeHelper {
    /// Lets the client in. Returns the channel and what it asked for.
    func accept(_ kind: String, window: Int = 1 << 18, inNext: UInt64 = 0) async throws -> (channel: UInt32, request: [String: Any]) {
        let frame = try await next(.attach)
        send(.attachOK, frame.channel, json: #"{"kind":"\#(kind)","window":\#(window),"in_next":\#(inNext),"out_end":0}"#)
        let request = try #require(try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
        return (frame.channel, request)
    }
}

@Suite(.timeLimit(.minutes(5))) struct SessionTests {
    @Test func stdioKeepsItsPlaceAcrossConnections() async throws {
        let session = stdio()
        let (first, one) = try await FakeHelper.link()
        session.attach(to: first)
        let (a, request) = try await one.accept("stdio")
        #expect(request["resume_from"] as? Int == 0 && request["size"] == nil)
        try await session.attached()
        one.send(.dataAt, a, .number(0, "hel"))
        #expect(await session.next()?.bytes.text == "hel")
        one.send(.dataAt, a, .number(3, "lo"))
        try await one.settled()
        first.close(.disconnected(""))

        let (second, two) = try await FakeHelper.link()
        session.attach(to: second)
        let (b, again) = try await two.accept("stdio")
        #expect(again["resume_from"] as? Int == 5)
        // Sent again although we have it, partly and as a whole.
        two.send(.dataAt, b, .number(0, "hello"))
        two.send(.dataAt, b, .number(4, "o world"))
        #expect(await session.next()?.bytes.text == "lo")
        #expect(await session.next()?.bytes.text == " world")
        #expect(session.end == nil)
    }

    /// Clearing it would lose where it is scrolled to and what is selected.
    @Test func aTerminalGoesOnWhereItWas() async throws {
        let session = terminal(window: 32 * 1024)
        func attach(_ reply: String) async throws -> (link: Link, helper: FakeHelper, channel: UInt32, from: Int?, window: Int?) {
            let (link, helper) = try await FakeHelper.link()
            session.attach(to: link)
            let frame = try await helper.next(.attach)
            helper.send(.attachOK, frame.channel, json: #"{"kind":"terminal","window":1000,"in_next":0,\#(reply)}"#)
            try await helper.settled()
            let request = try #require(try JSONSerialization.jsonObject(with: frame.payload) as? [String: Any])
            return (link, helper, frame.channel, request["resume_from"] as? Int, request["window"] as? Int)
        }
        let one = try await attach(#""screen":6,"out_end":100"#)
        #expect(one.from == 0)
        one.helper.send(.data, one.channel, Data("screen".utf8))
        one.helper.send(.data, one.channel, Data("abc".utf8))
        #expect(await session.next()?.bytes.text == "screen")
        try await one.helper.settled()
        one.link.close(.disconnected(""))

        // What was not shown yet is still good, and counts against the window.
        let two = try await attach(#""screen":0,"out_end":103"#)
        #expect(two.from == 103 && two.window == 32 * 1024 - 9)
        two.helper.send(.data, two.channel, Data("d?".utf8), flags: 1)
        #expect(await session.next()?.bytes.text == "abc")
        #expect(await session.next()?.question?.position == 2)
        two.helper.send(.data, two.channel, Data("late".utf8))
        try await two.helper.settled()
        two.link.close(.disconnected(""))

        // Missed too much. The rest goes, as the new screen has it, and its share of the window is given back.
        let three = try await attach(#""screen":4,"out_end":5000"#)
        #expect(three.from == 109)
        three.helper.send(.data, three.channel, Data("SCRE".utf8))
        #expect(await session.next()?.bytes.text == "SCRE")
        three.link.close(.disconnected(""))

        // Cut off in the middle of its screen.
        let four = try await attach(#""screen":8,"out_end":6000"#)
        #expect(four.from == 5000)
        four.helper.send(.data, four.channel, Data("half".utf8))
        #expect(await session.next()?.bytes.text == "half")
        four.link.close(.disconnected(""))

        // An older helper says nothing about it and starts over each time.
        let five = try await attach(#""out_end":0"#)
        #expect(five.from == 0)
        five.helper.send(.data, five.channel, Data("old".utf8))
        #expect(await session.next()?.bytes.text == "old")
        five.link.close(.disconnected(""))
        #expect(try await attach(#""out_end":0"#).from == 0)
    }

    @Test func aHoleInTheOutputEndsTheConnection() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = stdio()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        helper.send(.dataAt, channel, .number(7, "x"))
        #expect(try await link.ended() == .brokenProtocol("output is missing"))
        #expect(helper.isStopped)
    }

    /// A confirmation tells the session to forget, so it may only follow what the consumer is done with.
    @Test func confirmsOnlyWhatWasTaken() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = stdio()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        #expect(try await helper.next(.ack).payload == .number(UInt64(0)))
        helper.send(.dataAt, channel, .number(0, "abc"))
        #expect(await session.next()?.bytes.text == "abc")
        try await helper.settled()
        #expect(helper.sent(.ack).isEmpty)
        let waiting = Task { await session.next() }
        #expect(try await helper.next(.ack).payload == .number(UInt64(3)))
        waiting.cancel()
        #expect(await waiting.value == nil)
        #expect(session.end == nil)
    }

    @Test func allowsMoreOnlyForWhatWasTaken() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = terminal(window: 32 * 1024)
        session.attach(to: link)
        let (channel, request) = try await helper.accept("terminal")
        #expect(request["window"] as? Int == 32 * 1024)
        let chunk = Data(repeating: 0x61, count: 8 * 1024)
        for _ in 0..<4 { helper.send(.data, channel, chunk) }
        #expect(await session.next()?.bytes.count == chunk.count)
        #expect(await session.next()?.bytes.count == chunk.count)
        // One is done, the second is still being looked at.
        #expect(helper.sent(.window).isEmpty)
        #expect(await session.next()?.bytes.count == chunk.count)
        #expect(try await helper.next(.window).payload == .number(UInt32(16 * 1024)))
        // 8 KB in the inbox and 8 KB in hand, so 16 KB may come and not a byte more.
        helper.send(.data, channel, chunk + chunk)
        try await helper.settled()
        #expect(!link.isClosed)
        helper.send(.data, channel, Data([1]))
        #expect(try await link.ended() == .brokenProtocol("window exceeded"))
    }

    /// What was not taken yet stays in memory over a reconnect, so the new window has to be smaller.
    @Test func reconnectingDoesNotOpenASecondWindow() async throws {
        let session = stdio(window: 32 * 1024)
        let (first, one) = try await FakeHelper.link()
        session.attach(to: first)
        let (channel, _) = try await one.accept("stdio")
        one.send(.dataAt, channel, .number(UInt64(0)) + Data(count: 20 * 1024))
        try await one.settled()
        first.close(.disconnected(""))
        let (second, two) = try await FakeHelper.link()
        session.attach(to: second)
        let (_, request) = try await two.accept("stdio")
        #expect(request["window"] as? Int == 12 * 1024)
    }

    @Test func inputRespectsTheWindowAndIsSentAgain() async throws {
        let session = terminal()
        try session.send(Data("typed early".utf8))
        let (first, one) = try await FakeHelper.link()
        session.attach(to: first)
        let (a, _) = try await one.accept("terminal", window: 5, inNext: 100)
        // Someone typed 100 bytes before us, so ours count from there.
        #expect(try await one.next(.dataAt).payload == .number(100, "typed"))
        try await one.settled()
        #expect(one.sent(.dataAt).isEmpty)
        one.send(.window, a, .number(UInt32(3)))
        #expect(try await one.next(.dataAt).payload == .number(105, " ea"))
        one.send(.ack, a, .number(UInt64(102)))
        try await one.settled()
        first.close(.disconnected(""))
        try session.send(Data("!".utf8))

        // The session got one byte more than it managed to confirm.
        let (second, two) = try await FakeHelper.link()
        session.attach(to: second)
        _ = try await two.accept("terminal", inNext: 103)
        #expect(try await two.next(.dataAt).payload == .number(103, "ed early!"))
    }

    @Test func keptInputIsBounded() async throws {
        let session = stdio(inputLimit: 10)
        try session.send(Data("0123456".utf8))
        #expect(throws: RemoteError.inputFull) { try session.send(Data("789a".utf8)) }
        await #expect(throws: RemoteError.tooLarge) { try await session.sendWhenPossible(Data(count: 11)) }
        let waiting = Task { try await session.sendWhenPossible(Data("789a".utf8)) }
        let (link, helper) = try await FakeHelper.link()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        #expect(try await helper.next(.dataAt).payload == .number(0, "0123456"))
        helper.send(.ack, channel, .number(UInt64(1)))
        try await waiting.value
        #expect(try await helper.next(.dataAt).payload == .number(7, "789a"))
        session.closeInput()
        _ = try await helper.next(.eof)
        await #expect(throws: RemoteError.sessionEnded) { try await session.sendWhenPossible(Data("x".utf8)) }
    }

    @Test func answersCarryTheirPositionAndMayComeLate() async throws {
        let (first, one) = try await FakeHelper.link()
        let session = terminal()
        session.attach(to: first)
        let (a, _) = try await one.accept("terminal", window: 6)
        one.send(.data, a, Data("snapshot".utf8))
        one.send(.data, a, Data("where?".utf8), flags: 1)
        one.send(.data, a, Data("and?".utf8), flags: 1)
        #expect(await session.next()?.question == nil)
        let question = try #require(await session.next()?.question)
        let second = try #require(await session.next()?.question)
        // Input used up what the session allows, and an answer must not be cut in two.
        try session.send(Data("keys".utf8))
        try session.answer(question, with: Data("[1;1R".utf8))
        try session.answer(second, with: Data())
        try session.answer(question, with: Data("again".utf8))
        try await one.settled()
        #expect(one.sent(.data).isEmpty)
        one.send(.window, a, .number(UInt32(100)))
        let answer = try await one.next(.data)
        #expect(answer.flags == 1 && answer.payload == .number(14, "[1;1R"))
        #expect(try await one.next(.data).payload == .number(UInt64(18)))
        #expect(one.sent(.data).isEmpty)

        // After a reconnect the session has answered itself.
        one.send(.data, a, Data("?".utf8), flags: 1)
        let old = try #require(await session.next()?.question)
        first.close(.disconnected(""))
        let (link, two) = try await FakeHelper.link()
        session.attach(to: link)
        let (b, _) = try await two.accept("terminal")
        try await session.attached()
        two.send(.data, b, Data("??".utf8), flags: 1)
        let new = try #require(await session.next()?.question)
        try session.answer(old, with: Data("late".utf8))
        try session.answer(new, with: Data("ok".utf8))
        #expect(try await two.next(.data).payload == .number(2, "ok"))
    }

    @Test func deliversTheRestBeforeItEnds() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = stdio()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        helper.send(.dataAt, channel, .number(0, "last words"))
        helper.send(.exit, channel, json: #"{"signal":9,"out_end":10}"#)
        try await eventually("the end arrives") { session.end != nil }
        #expect(await session.next()?.bytes.text == "last words")
        #expect(await session.next() == nil)
        #expect(session.end == .exited(.signaled(9)))
    }

    @Test func reportsComeOnceAndInOrder() async throws {
        let session = terminal()
        let (first, one) = try await FakeHelper.link()
        session.attach(to: first)
        let (a, _) = try await one.accept("terminal")
        #expect(one.sent(.reportAck).isEmpty)
        let early = Task { await session.nextReport() }
        one.send(.report, a, .report(1, #"{"n":1}"#))
        #expect(await early.value == RemoteReport(source: "claude", payload: #"{"n":1}"#))
        #expect(try await one.next(.reportAck).payload == .number(UInt64(1)))
        // Numbers may skip. This one is not taken yet, and the next is cut off.
        one.send(.report, a, .report(4, #"{"n":4}"#))
        one.send(.report, a, .report(5, #"{"n":"#), flags: 1)
        try await one.settled()
        #expect(one.sent(.reportAck).isEmpty)
        first.close(.disconnected(""))

        let (second, two) = try await FakeHelper.link()
        session.attach(to: second)
        let (b, _) = try await two.accept("terminal")
        // In case the confirmation was lost with the connection.
        #expect(try await two.next(.reportAck).payload == .number(UInt64(1)))
        for number: UInt64 in [1, 4] { two.send(.report, b, .report(number, #"{"n":0}"#)) }
        two.send(.report, b, .report(5, #"{"n":"#), flags: 1)
        two.send(.report, b, .number(5, "5}"))
        #expect(await session.nextReport()?.payload.text == #"{"n":4}"#)
        #expect(await session.nextReport()?.payload.text == #"{"n":5}"#)
        #expect(try await two.next(.reportAck).payload == .number(UInt64(4)))
        #expect(try await two.next(.reportAck).payload == .number(UInt64(5)))

        let waiting = Task { await session.nextReport() }
        waiting.cancel()
        #expect(await waiting.value == nil)
    }

    @Test func reportsFromBeforeTheEndAreStillTaken() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = stdio()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        helper.send(.report, channel, .report(1, "{}"))
        helper.send(.exit, channel, json: #"{"code":0,"out_end":0}"#)
        try await eventually("the end arrives") { session.end != nil }
        #expect(await session.nextReport() != nil)
        // Without it the next window would be told again.
        let ack = try await helper.next(.reportAck)
        #expect(ack.payload == .number(UInt64(1)) && ack.channel == channel)
        #expect(await session.nextReport() == nil)
    }

    /// The session still has them for whoever comes next, and they must not count twice.
    @Test func reportsNotTakenStayBehind() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = terminal()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("terminal")
        helper.send(.report, channel, .report(1, "{}"))
        try await helper.settled()
        session.detach()
        #expect(await session.nextReport() == nil)
        #expect(helper.sent(.reportAck).isEmpty)
    }

    @Test func keptReportsAreBounded() throws {
        var inbox = ReportInbox()
        for number in 1...1005 as ClosedRange<UInt64> { try inbox.receive(.report(number, "{}"), hasMore: false) }
        #expect(inbox.count == ReportInbox.countLimit)
        #expect(inbox.next() != nil && inbox.taken == 6)
        let big = Data(count: ReportInbox.reportLimit)
        for number in 2001...2006 as ClosedRange<UInt64> { try inbox.receive(.number(number) + big, hasMore: false) }
        #expect(inbox.count == 4)
        _ = inbox.next()
        #expect(inbox.taken == 2003)

        try inbox.receive(.number(UInt64(3000)) + big, hasMore: true)
        #expect(throws: RemoteError.brokenProtocol("report too large")) { try inbox.receive(.number(3000, "x"), hasMore: true) }
        #expect(throws: RemoteError.brokenProtocol("report")) { try inbox.receive(Data([1, 2]), hasMore: false) }
    }

    /// The payload may end up inside another message, so it has to be one object and nothing after it.
    @Test func onlyOneObjectIsAReport() async throws {
        let deep = #"{"a":"# + String(repeating: "[", count: 100_000)
        let utf16 = Data([1, 0x61]) + "{}".data(using: .utf16LittleEndian)!
        let bad = [Data(), Data([0]) + Data("{}".utf8), Data([200, 0x61]), Data([1, 0xFF]) + Data("{}".utf8), utf16]
            + ["", "[]", "1", "{", #"{},"session":"other","x":{}"#, deep].map { Data([1, 0x61]) + Data($0.utf8) }
        for blob in bad { #expect(RemoteReport(blob) == nil, "\(blob.prefix(40).text)") }

        // One of those is passed over, and does not end the waiting.
        let (link, helper) = try await FakeHelper.link()
        let session = terminal()
        session.attach(to: link)
        let (channel, _) = try await helper.accept("terminal")
        for (number, blob) in bad.enumerated() { helper.send(.report, channel, .number(UInt64(number + 1)) + blob) }
        helper.send(.report, channel, .report(100, #"{"good":true}"#))
        #expect(await session.nextReport()?.payload.text == #"{"good":true}"#)
        #expect(!link.isClosed)
    }

    @Test func theHookPathIsAPath() throws {
        func path(_ json: String) throws -> String? { try JSONDecoder().decode(RemoteSystem.self, from: Data(#"{"hook":\#(json)}"#.utf8)).hookPath }
        #expect(try path(#""/home/me/it's  mine/archipel-hook""#) == "/home/me/it's  mine/archipel-hook")
        for bad in ["null", "3", #""""#, #""archipel-hook""#, #""/a\nb""#, "\"/" + String(repeating: "a", count: 5000) + "\""] {
            #expect(try path(bad) == nil)
        }
    }

    @Test func tellsWhyItEnded() async throws {
        let cases: [(FrameType, String, RemoteSessionEnd)] = [
            (.detached, #"{"reason":"taken"}"#, .takenOver),
            (.err, #"{"code":"SessionDied"}"#, .lost(.refused(code: "SessionDied", message: ""))),
            (.err, "garbage", .lost(.refused(code: "Unknown", message: ""))),
            (.exit, #"{"code":"seven"}"#, .exited(.exited(255))),
        ]
        for (type, json, expected) in cases {
            let (link, helper) = try await FakeHelper.link()
            let session = terminal()
            session.attach(to: link)
            let (channel, _) = try await helper.accept("terminal")
            helper.send(type, channel, json: json)
            #expect(await session.next() == nil)
            #expect(session.end == expected)
            // Never comes back by itself: two windows would keep taking it from each other.
            session.attach(to: link)
            #expect(helper.sent(.attach).isEmpty)
            link.close(.disconnected(""))
        }
    }

    @Test func aRefusedAttachIsAnError() async throws {
        let (link, helper) = try await FakeHelper.link()
        let session = terminal()
        session.attach(to: link)
        helper.send(.err, try await helper.next(.attach).channel, json: #"{"code":"NoSuchSession"}"#)
        await #expect(throws: RemoteError.refused(code: "NoSuchSession", message: "")) { try await session.attached() }
    }

    @Test func asATransportForTheChat() async throws {
        let (link, helper) = try await FakeHelper.link()
        let stdio = RemoteStdio(id: "s", from: 0, window: 32 * 1024)
        let hasEnded = Mutex(false)
        let transport = RemoteStdioTransport(stdio) { _ in hasEnded.withLock { $0 = true } }
        stdio.channel.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        try await transport.send(Data("{}".utf8))
        #expect(try await helper.next(.dataAt).payload == .number(0, "{}\n"))
        helper.send(.dataAt, channel, .number(0, "[]\n"))
        helper.send(.exit, channel, json: #"{"code":3,"out_end":3}"#)
        var received = Data()
        for await chunk in transport.incoming { received += chunk }
        #expect(received.text == "[]\n")
        #expect(await transport.closeReason() == .exited(code: 3))
        await transport.close()
        #expect(hasEnded.withLock { $0 })
    }

    /// Whatever moment the app dies in, the journal has what the machine has.
    @Test func recordsBeforeItSendsAndConfirms() async throws {
        let folder = try ShortFolder()
        let url = folder.url.appending(path: "a.journal")
        let journal = try ACPJournal.create(at: url, agent: "s")
        let (link, helper) = try await FakeHelper.link()
        let stdio = RemoteStdio(id: "s", from: 0, window: 32 * 1024)
        let transport = RemoteStdioTransport(stdio, journal: journal) { _ in }
        stdio.channel.attach(to: link)
        let (channel, _) = try await helper.accept("stdio")
        let seen = Mutex<[String]>([])
        helper.watch { frame in
            let recording = ACPJournal.peek(at: url) ?? ACPRecording()
            switch frame.type {
            case .dataAt: seen.withLock { $0.append("sent \(recording.sentBytes.count)") }
            // Attaching confirms once more what was confirmed before, here nothing.
            case .ack where frame.payload != Data(count: 8): seen.withLock { $0.append("confirmed \(frame.payload.littleEndian(UInt64.self)!) of \(recording.receivedEnd)") }
            default: break
            }
        }
        try await transport.send(Data("{}".utf8))
        helper.send(.dataAt, channel, .number(0, "one"))
        helper.send(.dataAt, channel, .number(3, "two"))
        var incoming = transport.incoming.makeAsyncIterator()
        #expect(await incoming.next()?.text == "one")
        #expect(seen.withLock { $0 } == ["sent 3"])
        #expect(await incoming.next()?.text == "two")
        #expect(seen.withLock { $0 } == ["sent 3", "confirmed 3 of 6"] || seen.withLock { $0 } == ["sent 3", "confirmed 3 of 3"])
        // Let go of in the middle: what comes now is neither recorded nor confirmed, and nothing is sent.
        helper.send(.dataAt, channel, .number(6, "three"))
        try await eventually("it is there") { stdio.channel.heldBytes == 8 }
        transport.detach()
        #expect(await incoming.next() == nil)
        await #expect(throws: ACPTransportClosed.self) { try await transport.send(Data("[]".utf8)) }
        #expect(seen.withLock { $0.count } == 2 && helper.sent(.dataAt).count == 1)
        let recording = try #require(ACPJournal.open(at: url)?.recording)
        #expect(recording.receivedEnd == 6 && recording.sentBytes.text == "{}\n")
        #expect(await transport.closeReason() == .closedByClient)
    }

    @Test func lettingGoOrLosingItToAnotherWindowEndsNothing() async throws {
        for isTaken in [false, true] {
            let (link, helper) = try await FakeHelper.link()
            let stdio = RemoteStdio(id: "s", from: 0, window: 32 * 1024)
            let hasEnded = Mutex(false)
            let transport = RemoteStdioTransport(stdio) { _ in hasEnded.withLock { $0 = true } }
            stdio.channel.attach(to: link)
            let (channel, _) = try await helper.accept("stdio")
            if isTaken { helper.send(.detached, channel, json: #"{"reason":"taken"}"#) } else { transport.detach() }
            for await _ in transport.incoming {}
            await transport.close()
            #expect(!hasEnded.withLock { $0 } && transport.isOver)
            #expect(await transport.waitUntilClosed(for: .seconds(5)))
        }
    }

    /// Input of an earlier run: the part the session has is not sent again, wherever that ends.
    @Test func goesOnInTheMiddleOfKnownInput() async throws {
        for (has, sent) in [(10, "abcdef"), (13, "def"), (16, nil), (9, nil), (17, nil)] as [(UInt64, String?)] {
            let (link, helper) = try await FakeHelper.link()
            let session = SessionChannel(id: "s", kind: .stdio, window: 32 * 1024, inputLimit: 100, from: 5, knownInput: (10, Data("abcdef".utf8)))
            session.attach(to: link)
            let (_, request) = try await helper.accept("stdio", inNext: has)
            #expect(request["resume_from"] as? Int == 5)
            if (10...16).contains(has) {
                try await session.attached()
                if let sent { #expect(try await helper.next(.dataAt).payload == .number(has, sent)) } else { #expect(helper.sent(.dataAt).isEmpty) }
            } else {
                await #expect(throws: RemoteError.refused(code: "OutOfStep", message: "")) { try await session.attached() }
                #expect(!link.isClosed)
            }
            session.detach()
        }
    }
}

@Suite(.timeLimit(.minutes(5))) struct LinkTests {
    @Test func ignoresChannelsNobodyOpened() async throws {
        let (link, helper) = try await FakeHelper.link()
        for type in [FrameType.data, .dataAt, .exit, .attachOK, .window, .ack] { helper.send(type, 77, Data("junk".utf8)) }
        helper.send(.window, 0, Data())
        #expect(await link.isAnswering(within: .seconds(30)))
    }

    @Test func aSilentConnectionIsGivenUp() async throws {
        let (link, helper) = try await FakeHelper.link(idle: .milliseconds(200))
        helper.goSilent()
        #expect(try await link.ended() == .disconnected(""))
        let (other, quiet) = try await FakeHelper.link()
        quiet.goSilent()
        #expect(await other.isAnswering(within: .milliseconds(20)) == false)
    }

    @Test func aBrokenConnectionFailsWhatWaits() async throws {
        let (link, helper) = try await FakeHelper.link()
        let asking = Task { try await link.ask(.list, expecting: .listOK) }
        _ = try await helper.next(.list)
        helper.end()
        await #expect(throws: RemoteError.disconnected("Connection reset")) { try await asking.value }
        #expect(throws: RemoteError.notConnected) { try link.open(terminal(), .attach, Data()) }
    }

    @Test func anotherProtocolIsItsOwnError() async throws {
        let helper = FakeHelper()
        let link = Link(helper, hasSetup: false)
        try link.start()
        helper.send(.err, 0, json: #"{"code":"ProtocolMismatch","message":"2.0"}"#)
        #expect(try await link.ended() == .protocolMismatch("2.0"))
    }

    @Test func aHelperThatDoesNotRunIsItsOwnError() async throws {
        let helper = FakeHelper(greeting: Data())
        let link = Link(helper, hasSetup: false)
        try link.start()
        helper.end(WireEnd(status: 126, stderr: "sh: archipel-remote: Permission denied\n"))
        await #expect(throws: RemoteError.helperFailed("sh: archipel-remote: Permission denied")) { try await link.greet() }
    }

    @Test func listsWhatItCanRead() async throws {
        let json = #"{"sessions":[{"id":"a","kind":"terminal","title":"x\u001b]0;y","pwd":"/w","out_end":5,"out_held":99,"created":-1,"later":1},{"id":"../b","kind":"terminal"},{"id":"c","kind":"novel"},7,{"id":"d","kind":"stdio","code":3,"running":false,"out_end":18446744073709551615,"out_held":1,"meta":"{\"owner\":\"me\",\"note\":\"n\"}"}]}"#
        let sessions = try Wording.decode(SessionList.self, from: Data(json.utf8)).items.map { $0.session(owner: "me") }
        #expect(sessions.map(\.id) == ["a", "d"])
        #expect(sessions[0].title == "x ]0;y" && sessions[0].oldestOutput == 0 && !sessions[0].isOurs && sessions[0].exit == nil)
        #expect(sessions[1].isOurs && sessions[1].note == "n" && sessions[1].exit == .exited(3) && sessions[1].oldestOutput == .max - 1)
    }
}

@Suite(.timeLimit(.minutes(5))) struct CommandTests {
    private func start(_ link: Link, stdin: String = "", limit: Int = 1000, onOutput: (@Sendable (RemoteOutputStream, Data) async -> Void)? = nil) -> Task<RemoteOutput, any Error> {
        Task {
            try await CommandChannel.run(["x"], on: link, folder: "/w", environment: ["A": "1", "B": nil], stdin: Data(stdin.utf8), outputLimit: limit, onOutput: onOutput)
        }
    }

    @Test func keepsTheStreamsApartAndSendsOnlyWhatWasNamed() async throws {
        let (link, helper) = try await FakeHelper.link()
        let task = start(link, stdin: "input")
        let request = try await helper.next(.exec)
        let body = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
        #expect(Set(body.keys) == ["argv", "cwd", "env", "window"])
        #expect(body["env"] as? NSDictionary == ["A": "1", "B": NSNull()])
        #expect(try await helper.next(.data).payload.text == "input")
        _ = try await helper.next(.eof)
        helper.send(.execOK, request.channel, json: #"{"window":262144}"#)
        helper.send(.data, request.channel, Data("out".utf8))
        helper.send(.data, request.channel, Data("err".utf8), flags: 1)
        helper.send(.exit, request.channel, json: #"{"signal":15}"#)
        let output = try await task.value
        #expect(output.stdoutText == "out" && output.stderrText == "err" && output.status == 143)
    }

    @Test func cancellingStopsItAndReturnsAtOnce() async throws {
        let (link, helper) = try await FakeHelper.link()
        let task = start(link, limit: .max)
        let channel = try await helper.next(.exec).channel
        helper.send(.execOK, channel, json: #"{"window":3}"#)
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await helper.next(.signal).payload == Data([15]))
        // It may keep printing for a while, and would hang if its output were not read.
        for _ in 0..<8 { helper.send(.data, channel, Data(count: 16 * 1024)) }
        #expect(try await helper.next(.window).payload == .number(UInt32(128 * 1024)))
    }

    @Test func tooMuchOutputStopsIt() async throws {
        let (link, helper) = try await FakeHelper.link()
        let task = start(link, limit: 10)
        let channel = try await helper.next(.exec).channel
        helper.send(.data, channel, Data(count: 11))
        await #expect(throws: RemoteError.outputTooLarge(limit: 10)) { try await task.value }
        _ = try await helper.next(.signal)
    }

    @Test func streamingWaitsForTheConsumer() async throws {
        let (link, helper) = try await FakeHelper.link()
        let gate = Promise<Void>()
        let seen = Mutex(0)
        let task = start(link) { _, bytes in
            try? await gate.value()
            seen.withLock { $0 += bytes.count }
        }
        let channel = try await helper.next(.exec).channel
        for _ in 0..<16 { helper.send(.data, channel, Data(count: 16 * 1024)) }
        try await helper.settled()
        #expect(helper.sent(.window).isEmpty)
        gate.settle()
        _ = try await helper.next(.window)
        helper.send(.exit, channel, json: #"{"code":0}"#)
        #expect(try await task.value.stdout.isEmpty)
        #expect(seen.withLock { $0 } == 256 * 1024)
    }

    @Test func aLostConnectionFailsIt() async throws {
        let (link, helper) = try await FakeHelper.link()
        let task = start(link)
        _ = try await helper.next(.exec)
        helper.end()
        await #expect(throws: RemoteError.disconnected("Connection reset")) { try await task.value }
    }
}
