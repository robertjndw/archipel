import Foundation
import Testing
@testable import RemoteKit

private let start = ContinuousClock.now
private func question(_ number: Int) -> TerminalQuestion { TerminalQuestion(attachment: 1, position: UInt64(number)) }
/// `^` is Escape, and `§` is `^`.
private func bytes(_ text: String) -> Data { Data(text.replacing("^", with: "\u{1B}").replacing("§", with: "^").utf8) }

/// Typed text as one, since how it is cut does not matter.
private struct Outcome: Equatable {
    var typed = Data()
    var answers: [String] = []

    mutating func add(_ actions: [AnswerSorter.Action]) {
        for action in actions {
            switch action {
            case let .typed(bytes): typed += bytes
            case let .answer(question, bytes): answers.append("\(question.position):" + bytes.text)
            }
        }
    }
}

private extension AnswerSorter {
    mutating func ask(_ text: String = "?", _ number: Int = 1, now: Instant = start) -> String {
        write(bytes(text), question: question(number), now: now).bytes.text
    }
}

struct AnswerSorterTests {
    // MARK: Where the marker goes

    @Test func theMarkerFollowsAQuestion() {
        var sorter = AnswerSorter(firstMarker: 59_999)
        #expect(sorter.write(bytes("hello"), question: nil, now: start).bytes == bytes("hello"))
        #expect(sorter.ask("^[6n") == bytes("^[6n^[?59999$p").text)
        #expect(sorter.ask("^[c") == bytes("^[c^[?50000$p").text)
    }

    /// Every place to cut a stream in two: the marker must come at the first moment nothing is open.
    @Test(arguments: [
        ("^[38;2;1", "m"), ("^", "[m"), ("^[", "H"), ("^[?25", "l"), ("^[ ", "q"), ("^(", "B"),
        ("^]0;titl\u{E9}", "\u{7}"), ("^]0;title", "^\\"), ("^]0;title^", "\\"), ("^P1$r", "q^\\"), ("^P+q54", "4e^\\"),
        ("^_Ga=q;AA", "AA^\\"), ("^Xsos", "^\\"), ("^§pm", "^\\"), ("^P:", "x^\\"), ("^[1;2", "\u{18}"), ("^]2;x", "\u{1A}"),
    ] as [(String, String)]) func theMarkerWaitsForTheEndOfASequence(_ first: String, _ second: String) {
        var sorter = AnswerSorter(firstMarker: 50_000)
        #expect(sorter.ask(first) == bytes(first).text)
        #expect(sorter.write(bytes(second + "more"), question: nil, now: start).bytes == bytes(second + "^[?50000$pmore"))
    }

    @Test(arguments: ["é", "€", "😀", "ࠀ", "퟿", "\u{10FFFF}"]) func theMarkerDoesNotSplitACharacter(_ character: String) {
        let all = Data(character.utf8)
        for cut in 1..<all.count {
            var sorter = AnswerSorter(firstMarker: 50_000)
            #expect(sorter.write(all.prefix(cut), question: question(1), now: start).bytes == all.prefix(cut))
            #expect(sorter.write(all.dropFirst(cut) + bytes("x"), question: nil, now: start).bytes == all.dropFirst(cut) + bytes("^[?50000$px"))
        }
    }

    @Test func aBrokenCharacterEndsWithTheNextByte() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.write(Data([0xE2, 0x82]), question: question(1), now: start)
        #expect(sorter.write(bytes("x"), question: nil, now: start).bytes == bytes("x^[?50000$p"))
        // Never valid, so nothing to wait for.
        #expect(sorter.write(Data([0xFF, 0xC0, 0x9B]), question: question(2), now: start).bytes == Data([0xFF, 0xC0, 0x9B]) + bytes("^[?50001$p"))
    }

    @Test func questionsWithoutRestBetweenThemShareAMarker() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        #expect(sorter.ask("^[6n^]0;a", 1) == bytes("^[6n^]0;a").text)
        #expect(sorter.ask("bc", 2) == "bc")
        #expect(sorter.ask("\u{7}^[c", 3) == bytes("\u{7}^[?50000$p^[c^[?50001$p").text)
        var outcome = Outcome()
        outcome.add(sorter.read(bytes("^[1;2R^[?50000;0$y^[?62c^[?50001;0$y"), now: start))
        #expect(outcome == Outcome(answers: ["1:" + bytes("^[1;2R").text, "2:", "3:" + bytes("^[?62c").text]))
    }

    // MARK: Files on this Mac

    @Test(arguments: [
        ("^_Ga=T,t=f;L2V0Yw==^\\", "^_Ga=T,t=x;L2V0Yw==^\\"), ("^_Gt=t,a=q;x^\\", "^_Gt=x,a=q;x^\\"),
        ("^_Gt=s;x^\\", "^_Gt=x;x^\\"), ("^_Gt=102;x^\\", "^_Gt=x02;x^\\"), ("^_Gt=d,t=f;x^\\", "^_Gt=d,t=x;x^\\"),
        // Ghostty takes all of these for APC.
        ("^XGt=f;x^\\", "^XGt=x;x^\\"), ("^§Gt=f;x^\\", "^§Gt=x;x^\\"),
        // Not touched: sent as data, in the data, and elsewhere.
        ("^_Ga=T,t=d,f=100;t=f,t=f^\\", "^_Ga=T,t=d,f=100;t=f,t=f^\\"), ("^_Gf=24,s=1;AAAA^\\", "^_Gf=24,s=1;AAAA^\\"),
        ("t=f,t=f ^]0;G,t=f\u{7}", "t=f,t=f ^]0;G,t=f\u{7}"), ("^_25a1;q;t=f^\\", "^_25a1;q;t=f^\\"),
    ] as [(String, String)]) func imagesCannotNameFiles(_ sent: String, _ shown: String) {
        let sent = bytes(sent)
        for cut in 0...sent.count {
            var sorter = AnswerSorter()
            let result = sorter.write(sent.prefix(cut), question: nil, now: start).bytes + sorter.write(sent.dropFirst(cut), question: nil, now: start).bytes
            #expect(result == bytes(shown))
        }
    }

    /// Ghostty skips these bytes inside of an APC, and the command around them stays the same.
    @Test func skippedBytesHideNoFile() {
        var sorter = AnswerSorter()
        let sent = bytes("^_Ga=T,t") + Data([0xA5]) + bytes("=") + Data([0xFF, 0x9F]) + bytes("f;x^\\")
        #expect(sorter.write(sent, question: nil, now: start).bytes == bytes("^_Ga=T,t") + Data([0xA5]) + bytes("=") + Data([0xFF, 0x9F]) + bytes("x;x^\\"))
    }

    // MARK: Input

    @Test func withoutAQuestionEverythingIsTyped() {
        var sorter = AnswerSorter()
        for text in ["^", "^[", "^[1;1R", "^[?62c", "^[?997;1n", "^[I", "^[<0;1;1M", "^P>|x^\\", "^[?50000;0$y"] {
            #expect(sorter.read(bytes(text), now: start) == [.typed(bytes(text))])
            #expect(sorter.deadline == nil)
        }
    }

    private static let answers = [
        "^[12;40R", "^[?12;40;1R", "^[?62;22;52c", "^[>1;10;0c", "^[0n", "^[?997;1n", "^[?2026;2$y", "^[4;2$y",
        "^]11;rgb:2828/2c2c/3434^\\", "^]10;rgb:ffff/ffff/ffff\u{7}", "^]4;255;rgb:eeee/eeee/eeee^\\", "^]52;c;^\\", "^]ltitle^\\",
        "^P>|ghostty 1.4.0^\\", "^P1$r0 q^\\", "^P1+r544e=787465726d^\\", "^P!|00000000^\\", "^P1!~ABCD^\\",
        "^_Gi=31;OK^\\", "^_25a1;s;1^\\", "^[?31u", "^[?0u", "^[4;600;800t", "^[8;24;80t", "^[48;24;80;600;800t", "^[>4;2m", "^[?60000;0$y",
    ]
    private static let keys = [
        "a", "hello world\r", "é", "😀", "^[A", "^OP", "^[1;5C", "^[13;2~", "^[97;5u", "^[27;5;9~", "^[I", "^[O", "^[<35;10;20M", "^[<0;1;1m",
        "^[M !!", "^[200~pasted [1;1R text^[201~", "^f", "^]x", "^Px", "^_x", "^§", "^^", "\u{7F}", "\u{3}",
    ]

    @Test func eachAnswerIsKnownByItsForm() {
        for answer in Self.answers {
            var sorter = AnswerSorter(firstMarker: 50_000)
            _ = sorter.ask()
            var outcome = Outcome()
            outcome.add(sorter.read(bytes(answer + "^[?50000;0$y"), now: start))
            #expect(outcome == Outcome(answers: ["1:" + bytes(answer).text]))
            #expect(sorter.deadline == nil)
        }
        for key in Self.keys {
            var sorter = AnswerSorter(firstMarker: 50_000)
            _ = sorter.ask()
            var outcome = Outcome()
            outcome.add(sorter.read(bytes(key + "^[?50000;0$y"), now: start))
            #expect(outcome == Outcome(typed: bytes(key), answers: ["1:"]))
        }
    }

    @Test func everySplitGivesTheSame() {
        let all = bytes("ab^[A^[1;1R^]11;rgb:28/2c/34^\\^^[?62;22c^Px\r^[I^[?50000;0$yzz^P>|g 1^\\^[<0;1;1M^[?50001;0$y^[?1u")
        let expected = Outcome(
            typed: bytes("ab^[A^^Px\r^[Izz^[<0;1;1M^[?1u"),
            answers: ["1:" + bytes("^[1;1R^]11;rgb:28/2c/34^\\^[?62;22c").text, "2:" + bytes("^P>|g 1^\\").text]
        )
        for first in 0...all.count {
            for second in first...all.count {
                var sorter = AnswerSorter(firstMarker: 50_000)
                _ = sorter.ask("?", 1)
                _ = sorter.ask("?", 2)
                var outcome = Outcome()
                for part in [all[..<first], all[first..<second], all[second...]] { outcome.add(sorter.read(Data(part), now: start)) }
                guard outcome == expected else {
                    Issue.record("cut at \(first) and \(second): \(outcome.typed.debugDescription) \(outcome.answers)")
                    return
                }
            }
        }
    }

    /// Random questions, answers and keys, cut at random, with the key delay passing now and then.
    @Test(arguments: 0..<200) func randomStreamsArriveWhole(_ seed: UInt64) {
        var random = Seeded(state: seed)
        var sorter = AnswerSorter(firstMarker: 59_990)
        var stream = Data()
        var expected = Outcome()
        for number in 1...20 {
            let marker = sorter.ask("?", number).dropFirst(4).dropLast(2)
            var answer = Data()
            for _ in 0..<Int.random(in: 0...6, using: &random) {
                if Bool.random(using: &random) {
                    let next = bytes(Self.answers.randomElement(using: &random)!)
                    answer += next
                    stream += next
                } else {
                    let key = bytes(Self.keys.randomElement(using: &random)!)
                    expected.typed += key
                    stream += key
                }
            }
            stream += bytes("^[?\(marker);0$y")
            expected.answers.append("\(number):" + answer.text)
        }
        var outcome = Outcome()
        while !stream.isEmpty {
            let part = stream.prefix(Int.random(in: 1...40, using: &random))
            stream = Data(stream.dropFirst(part.count))
            outcome.add(sorter.read(Data(part), now: start))
        }
        #expect(outcome == expected)
    }

    // MARK: When the marker does not come back

    @Test func aMissingMarkerIsGivenUpAndKeptAwayLater() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.ask("?", 1)
        #expect(sorter.deadline == start + AnswerSorter.patience)
        #expect(sorter.tick(start + .milliseconds(999)).isEmpty)
        let late = start + .seconds(1)
        #expect(sorter.tick(late) == [.answer(question(1), Data())])
        #expect(!sorter.hasOpenQuestions)
        // Late answers still reach the program, and the marker still does not.
        #expect(sorter.read(bytes("^[1;1R^[?50"), now: late) == [.typed(bytes("^[1;1R"))])
        #expect(sorter.read(bytes("000;0$yx"), now: late) == [.typed(bytes("x"))])
        #expect(sorter.deadline == nil)
    }

    @Test func whatArrivedBeforeGivingUpIsTheAnswer() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.ask("^[6n^P", 1)
        #expect(sorter.read(bytes("^[1;1R^]11;rg"), now: start).isEmpty)
        #expect(sorter.tick(start + .seconds(1)) == [.answer(question(1), bytes("^[1;1R")), .typed(bytes("^]11;rg"))])
        #expect(sorter.deadline == nil)
        // Its marker was never written, and does not go out now.
        #expect(sorter.write(bytes("q^\\"), question: nil, now: start).bytes == bytes("q^\\"))
    }

    @Test func aLaterMarkerSettlesEarlierQuestions() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        for number in 1...3 { _ = sorter.ask("?", number) }
        #expect(sorter.read(bytes("^[0n^[?50001;0$y"), now: start) == [.answer(question(1), bytes("^[0n")), .answer(question(2), Data())])
        #expect(sorter.hasOpenQuestions)
    }

    @Test func theNumberOfOpenQuestionsIsBounded() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        var actions: [AnswerSorter.Action] = []
        for number in 1...1000 { actions += sorter.write(bytes("?"), question: question(number), now: start).actions }
        #expect(actions == (1...(1000 - AnswerSorter.openLimit)).map { .answer(question($0), Data()) })
    }

    @Test func aLoneEscapeIsNotHeldForLong() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.ask()
        #expect(sorter.read(bytes("^"), now: start).isEmpty)
        let later = start + AnswerSorter.keyDelay
        #expect(sorter.deadline == later)
        #expect(sorter.tick(later) == [.typed(bytes("^"))])
        #expect(sorter.tick(later).isEmpty)
        // Nothing twice if it was the beginning of something after all, and still no marker.
        var other = sorter
        #expect(sorter.read(bytes("[1;1R"), now: later) == [.typed(bytes("[1;1R"))])
        #expect(other.read(bytes("[?50000;0$y"), now: later) == [.answer(question(1), Data())])
        #expect(sorter.read(bytes("^[?50000;0$y"), now: later) == [.answer(question(1), Data())])
    }

    @Test func aPieceOfTheMarkerIsNeverTakenForAKey() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.ask()
        #expect(sorter.read(bytes("^[?500"), now: start).isEmpty)
        #expect(sorter.tick(start + .milliseconds(500)).isEmpty)
        #expect(sorter.read(bytes("00;0$y"), now: start) == [.answer(question(1), Data())])
    }

    /// A palette is longer than what a session takes as one answer.
    @Test func aLongAnswerArrivesWholeAndInOrder() {
        var sorter = AnswerSorter(firstMarker: 50_000)
        _ = sorter.ask()
        let palette = bytes((0..<256).map { "^]4;\($0);rgb:ffff/ffff/ffff^\\" }.joined())
        let actions = sorter.read(palette + bytes("^[?50000;0$y"), now: start)
        guard actions.count == 2, case let .answer(_, answer) = actions[0], case let .typed(rest) = actions[1] else {
            Issue.record("\(actions.count) actions")
            return
        }
        #expect(answer.count <= SessionChannel.answerLimit && answer.count > 4000 && rest.first == 0x1B)
        #expect(answer + rest == palette)
    }

    @Test func aStringWithoutEndIsNotKeptForever() {
        var sorter = AnswerSorter()
        _ = sorter.ask()
        let text = bytes("^]52;c;" + String(repeating: "A", count: 100_000))
        var outcome = Outcome()
        for part in stride(from: 0, to: text.count, by: 64) { outcome.add(sorter.read(text.dropFirst(part).prefix(64), now: start)) }
        #expect(outcome.typed.count > 80_000)
        outcome.add(sorter.tick(start + .seconds(1)))
        outcome.add(sorter.tick(start + .seconds(20)))
        #expect(outcome.typed == text)
    }
}

/// SplitMix64, so that a failing seed fails again.
struct Seeded: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
