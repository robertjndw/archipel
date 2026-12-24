import Foundation
import Testing
@testable import RemoteKit

@Suite struct FrameTests {
    @Test func survivesBeingSplitAtEveryByte() throws {
        let frames = [
            Frame(type: .data, flags: 1, channel: 7, payload: Data("hello".utf8)),
            Frame(type: .eof, channel: 9),
            Frame(type: .dataAt, channel: 0xFFFF_FFFE, payload: Data(repeating: 0x78, count: 300)),
        ]
        let bytes = try frames.reduce(Data()) { try $0 + $1.encoded() }
        for cut in 0...bytes.count {
            var decoder = FrameDecoder()
            var seen: [Frame] = []
            for part in [bytes.prefix(cut), bytes.suffix(from: cut)] {
                decoder.feed(part)
                while let frame = try decoder.next() { seen.append(frame) }
            }
            #expect(seen == frames)
        }
    }

    /// The layout the helper reads, byte for byte.
    @Test func layout() throws {
        let bytes = try Frame(type: .signal, flags: 2, channel: 0x0102_0304, payload: Data([15])).encoded()
        #expect(Array(bytes) == [0x26, 2, 0, 0, 4, 3, 2, 1, 1, 0, 0, 0, 15])
    }

    @Test func refusesAnOversizedLengthBeforeItsPayloadArrives() {
        var decoder = FrameDecoder()
        decoder.feed(Data([0x20, 0, 0, 0, 1, 0, 0, 0, 1, 0, 4, 0]))
        #expect(throws: RemoteError.self) { try decoder.next() }
        #expect(throws: RemoteError.tooLarge) { try Frame(type: .data, channel: 1, payload: Data(count: Frame.maxPayload + 1)).encoded() }
    }

    @Test func skipsUnknownTypes() throws {
        var decoder = FrameDecoder()
        decoder.feed(Data([0xEE, 0, 0, 0, 3, 0, 0, 0, 2, 0, 0, 0, 0x61, 0x62]))
        decoder.feed(try Frame(type: .eof, channel: 3).encoded())
        #expect(try decoder.next()?.type == .eof)
        #expect(try decoder.next() == nil)
    }

    @Test func randomBytesNeverTrap() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<300 {
            var decoder = FrameDecoder()
            decoder.feed(Data((0..<200).map { _ in UInt8.random(in: 0...255, using: &random) }))
            while let frame = try? decoder.next() { #expect(frame.payload.count <= Frame.maxPayload) }
        }
    }

    @Test func findsTheMarkerBehindChatterWhereverItIsSplit() throws {
        let stream = Data("Welcome!\n\0ARCHIPEL-REM".utf8) + MarkerScanner.preamble + Data("rest".utf8)
        for cut in 0...stream.count {
            var scanner = MarkerScanner(MarkerScanner.preamble)
            // A scanner is done once it has found the marker, so what follows is added to the find.
            if let rest = try scanner.feed(stream.prefix(cut)) {
                #expect((rest + stream.suffix(from: cut)).text == "rest")
            } else {
                #expect(try scanner.feed(stream.suffix(from: cut))?.text == "rest")
            }
        }
    }

    @Test func givesUpOnChatterThatNeverEnds() throws {
        var scanner = MarkerScanner(MarkerScanner.preamble)
        let chunk = Data(repeating: 0x61, count: 64 * 1024)
        for _ in 0..<16 { #expect(try scanner.feed(chunk) == nil) }
        #expect(throws: RemoteError.self) { try scanner.feed(chunk) }
    }

    @Test func queueKeepsItsOrderAcrossCompaction() {
        var queue = FIFO<Int>()
        var expected: [Int] = []
        for round in 0..<200 {
            queue.append(contentsOf: (0..<7).map { round * 7 + $0 })
            expected += (0..<7).map { round * 7 + $0 }
            queue.dropFirst(5)
            expected.removeFirst(5)
            #expect(Array(queue.slice(from: 1, count: 4)) == Array(expected.dropFirst().prefix(4)))
            #expect(queue.count == expected.count)
        }
        queue.dropFirst(10_000)
        #expect(queue.isEmpty && queue.popFirst() == nil)
    }
}

@Suite struct FlowTests {
    @Test func creditIsCapped() {
        var credit = Credit()
        for _ in 0..<5 { credit.grant(.max) }
        #expect(credit.available == Credit.limit)
    }

    @Test func aPeerThatIgnoresItsWindowIsCaught() throws {
        var window = ReceiveWindow(size: 100)
        try window.receive(100)
        #expect(throws: RemoteError.self) { try window.receive(1) }
    }

    @Test func bothSidesStayInStepAndNeverDeadlock() throws {
        var window = ReceiveWindow(size: 1000)
        var credit = Credit()
        credit.grant(1000)
        var held = 0
        for _ in 0..<20_000 {
            let sent = min(Int.random(in: 0..<700), credit.available)
            credit.spend(sent)
            try window.receive(sent)
            held += sent
            #expect(held <= 1000)
            let taken = Int.random(in: 0...held)
            held -= taken
            if let grant = window.consume(taken) { credit.grant(grant) }
            if held == 0 { #expect(credit.available > 0) }
        }
    }

    @Test func whatIsStillHeldCountsAgainstTheNextConnection() throws {
        var window = ReceiveWindow(size: 100, held: 70)
        #expect(window.open == 30)
        try window.receive(30)
        #expect(window.consume(70) == 70)
    }

    @Test func inputIsKeptUntilConfirmedAndSentAgain() throws {
        var box = Outbox(limit: 100)
        box.append(Data("abcdef".utf8))
        #expect(box.next(atMost: 10) == nil)
        try box.resume(at: 0)
        #expect(box.next(atMost: 4)?.bytes.text == "abcd")
        try box.acknowledge(2)
        #expect(box.next(atMost: 10)?.at == 4)
        // The connection dies. The session got up to 3.
        try box.resume(at: 3)
        let piece = box.next(atMost: 10)
        let again = try #require(piece)
        #expect(again.at == 3 && again.bytes.text == "def")
        #expect(box.room == 97)
    }

    @Test func typingContinuesAfterAnotherWindowTyped() throws {
        var box = Outbox(limit: 100)
        try box.resume(at: 10)
        box.append(Data("sent".utf8))
        _ = box.next(atMost: 10)
        box.append(Data("unsent".utf8))
        try box.resume(at: 50)
        let piece = box.next(atMost: 100)
        let next = try #require(piece)
        #expect(next.at == 50 && next.bytes.text == "unsent")
    }

    @Test func impossibleConfirmationsAreRefused() throws {
        var box = Outbox(limit: 100)
        try box.resume(at: 5)
        box.append(Data("abc".utf8))
        _ = box.next(atMost: 1)
        #expect(throws: RemoteError.self) { try box.acknowledge(7) }
        #expect(throws: RemoteError.self) { try box.acknowledge(.max) }
        #expect(throws: RemoteError.self) { try box.resume(at: 4) }
    }
}
