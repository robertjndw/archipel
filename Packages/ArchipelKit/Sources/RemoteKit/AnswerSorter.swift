import Foundation

/// Tells what the terminal answered from what the user typed. Both come out of the same pty.
///
/// Behind output that asks something goes a question of our own, a marker: the state of a private
/// mode that does not exist, which Ghostty answers with that number and a zero. It answers in order,
/// so whatever looks like an answer and comes before the marker's belongs to the program's question.
///
/// Knows no clock and does no I/O. Whoever uses it says what time it is and calls `tick` at `deadline`.
struct AnswerSorter: Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Action: Equatable {
        case typed(Data)
        case answer(TerminalQuestion, Data)
    }

    /// How long the terminal has. Being too early does little harm: what comes later still reaches
    /// the program, only as typed text.
    static let patience: Duration = .seconds(1)
    /// Ghostty writes long answers in pieces of 64 bytes, which arrive right after another. A lone
    /// Escape that nothing follows for this long is the key.
    static let keyDelay: Duration = .milliseconds(100)
    /// How long the answer to a marker we gave up on is still kept from the machine.
    static let memory: Duration = .seconds(10)
    /// More of them than Ghostty could have before it. A machine that asks on and on only gets here
    /// if nothing answers.
    static let openLimit = 256
    /// An answer longer than this is let through as typed instead of being kept.
    private static let pendingLimit = 16 * 1024
    private static let markers: ClosedRange<UInt16> = 50_000...59_999
    private static let escape: UInt8 = 0x1B

    private struct Open {
        /// Several when the output did not come to rest between them. They can't be told apart then.
        var questions: [TerminalQuestion]
        /// Nil until the marker could be written.
        var marker: UInt16?
        var answer = Data()
        /// What a session no longer takes as an answer. The program gets it all the same.
        var excess = Data()
        let deadline: Instant
    }

    private let patience: Duration
    private var output = TerminalOutput()
    private var marker: UInt16
    private var open = FIFO<Open>()
    private var retired: [UInt16: Instant] = [:]
    /// The beginning of a sequence, waiting for the rest.
    private var pending = Data()
    /// How much of it was already passed on, because it might have been a key.
    private var released = 0
    private var pendingSince: Instant?

    init(firstMarker: UInt16 = .random(in: markers), patience: Duration = AnswerSorter.patience) {
        marker = firstMarker
        self.patience = patience
    }

    var hasOpenQuestions: Bool { !open.isEmpty }

    var deadline: Instant? {
        let key = released < pending.count && !isSurelyAnAnswer ? pendingSince.map { $0 + Self.keyDelay } : nil
        return [open.first?.deadline, key, retired.values.min()].compactMap { $0 }.min()
    }

    // MARK: Output

    /// What to write to the terminal for a piece of output.
    mutating func write(_ bytes: Data, question: TerminalQuestion?, now: Instant) -> (bytes: Data, actions: [Action]) {
        var piece = [UInt8](bytes)
        var result = Data()
        var at = 0
        if waitsForGround {
            at = output.pass(&piece, from: 0, untilGround: true)
            result += piece[..<at]
            if output.isGround { mark(&result) }
        }
        let rest = at
        _ = output.pass(&piece, from: rest)
        result += piece[rest...]
        var actions: [Action] = []
        if let question {
            if waitsForGround {
                open.updateLast { $0.questions.append(question) }
            } else {
                if open.count == Self.openLimit { giveUp(now, &actions) }
                open.append(Open(questions: [question], deadline: now + patience))
                if output.isGround { mark(&result) }
            }
        }
        return (result, actions)
    }

    private var waitsForGround: Bool { open.last.map { $0.marker == nil } ?? false }

    private mutating func mark(_ result: inout Data) {
        let number = marker
        marker = number == Self.markers.upperBound ? Self.markers.lowerBound : number + 1
        retired[number] = nil
        open.updateLast { $0.marker = number }
        result += Data("\u{1B}[?\(number)$p".utf8)
    }

    // MARK: Input

    mutating func read(_ bytes: Data, now: Instant) -> [Action] {
        var actions: [Action] = []
        pending.append(bytes)
        while !pending.isEmpty, hasOpenQuestions || !retired.isEmpty {
            let (piece, count) = Self.first(in: pending)
            switch piece {
            case .unfinished where pending.count <= Self.pendingLimit:
                pendingSince = now
                return actions
            case .unfinished, .typed:
                release(count, &actions)
            case .answer:
                // Part of it went out as a key. The rest has to follow the same way.
                guard released == 0, hasOpenQuestions else { release(count, &actions); continue }
                let answer = pending.prefix(count)
                open.updateFirst { first in
                    let isFull = !first.excess.isEmpty || first.answer.count + count > SessionChannel.answerLimit
                    if isFull { first.excess += answer } else { first.answer += answer }
                }
                drop(count)
            case let .mode(number):
                if retired.removeValue(forKey: number) != nil {
                    drop(count)
                } else if let index = open.firstIndex(where: { $0.marker == number }) {
                    drop(count)
                    for _ in 0...index { close(&actions) }
                } else {
                    release(count, &actions)
                }
            }
        }
        if !pending.isEmpty { release(pending.count, &actions) }
        return actions
    }

    /// To be called at `deadline`, or any time.
    mutating func tick(_ now: Instant) -> [Action] {
        var actions: [Action] = []
        retired = retired.filter { $0.value > now }
        while let first = open.first, first.deadline <= now { giveUp(now, &actions) }
        if !hasOpenQuestions, retired.isEmpty {
            if !pending.isEmpty { release(pending.count, &actions) }
        } else if let pendingSince, now >= pendingSince + Self.keyDelay, released < pending.count, !isSurelyAnAnswer {
            Self.add(pending.dropFirst(released), to: &actions)
            released = pending.count
        }
        return actions
    }

    /// No key begins like this, so it may be the marker's and is not let go.
    private var isSurelyAnAnswer: Bool { pending.starts(with: [Self.escape, UInt8(ascii: "["), UInt8(ascii: "?")]) }

    private mutating func giveUp(_ now: Instant, _ actions: inout [Action]) {
        if let marker = open.first?.marker { retired[marker] = now + Self.memory }
        close(&actions)
    }

    private mutating func close(_ actions: inout [Action]) {
        guard let done = open.popFirst() else { return }
        for (index, question) in done.questions.enumerated() {
            actions.append(.answer(question, index == 0 ? done.answer : Data()))
        }
        if !done.excess.isEmpty { Self.add(done.excess, to: &actions) }
    }

    private mutating func release(_ count: Int, _ actions: inout [Action]) {
        let fresh = pending.prefix(count).dropFirst(released)
        if !fresh.isEmpty { Self.add(fresh, to: &actions) }
        // Whatever was let go of early is at the front, and can be more than this first part.
        let left = max(released - count, 0)
        drop(count)
        released = left
    }

    private mutating func drop(_ count: Int) {
        pending = Data(pending.dropFirst(count))
        released = 0
        pendingSince = nil
    }

    private static func add(_ bytes: Data, to actions: inout [Action]) {
        if case let .typed(before) = actions.last {
            actions[actions.count - 1] = .typed(before + bytes)
        } else {
            actions.append(.typed(Data(bytes)))
        }
    }

    // MARK: Sequences

    private enum Piece { case typed, answer, unfinished, mode(UInt16) }

    /// The first thing in `data` and its length. Never empty for anything but `unfinished`, whose
    /// length is all there is.
    private static func first(in data: Data) -> (Piece, Int) {
        data.withUnsafeBytes { bytes in
            guard bytes[0] == escape else { return (.typed, bytes.firstIndex(of: escape) ?? bytes.count) }
            guard bytes.count > 1 else { return (.unfinished, bytes.count) }
            switch bytes[1] {
            case UInt8(ascii: "["): return control(bytes)
            case UInt8(ascii: "]"): return string(bytes) { isDigit($0) || $0 == UInt8(ascii: "l") || $0 == UInt8(ascii: "L") }
            case UInt8(ascii: "P"): return string(bytes) { isDigit($0) || UInt8(ascii: "<")...UInt8(ascii: "?") ~= $0 || $0 == UInt8(ascii: "!") }
            case UInt8(ascii: "_"): return string(bytes) { isDigit($0) || $0 == UInt8(ascii: "G") }
            default: return (.typed, 1)
            }
        }
    }

    private static func control(_ bytes: UnsafeRawBufferPointer) -> (Piece, Int) {
        var at = 2
        while at < bytes.count, 0x30...0x3F ~= bytes[at] { at += 1 }
        let parameters = bytes[2..<at]
        while at < bytes.count, 0x20...0x2F ~= bytes[at] { at += 1 }
        let intermediates = bytes[(2 + parameters.count)..<at]
        guard at < bytes.count else { return (.unfinished, at) }
        guard 0x40...0x7E ~= bytes[at] else { return (.typed, at) }
        let count = at + 1
        switch (parameters.first, bytes[at]) {
        case (UInt8(ascii: "?"), UInt8(ascii: "y")) where intermediates.elementsEqual([UInt8(ascii: "$")]):
            let parts = String(decoding: parameters.dropFirst(), as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[1] == "0", let number = UInt16(parts[0]), markers.contains(number) else { return (.answer, count) }
            return (.mode(number), count)
        // Ghostty encodes no key like this, and the mouse only with `<`.
        case (UInt8(ascii: "?"), _), (UInt8(ascii: ">"), _), (UInt8(ascii: "="), _): return (.answer, count)
        // Cursor position, status, size, and a mode that is not private. F3 with a modifier, which
        // other terminals send as the first, is a `~` in Ghostty.
        case (.some, UInt8(ascii: "R")), (.some, UInt8(ascii: "n")), (.some, UInt8(ascii: "t")), (.some, UInt8(ascii: "y")): return (.answer, count)
        default: return (.typed, count)
        }
    }

    /// OSC, DCS and APC, which Option and one of `]P_` begin like as well. `isStart` tells by the
    /// next byte.
    private static func string(_ bytes: UnsafeRawBufferPointer, _ isStart: (UInt8) -> Bool) -> (Piece, Int) {
        guard bytes.count > 2 else { return (.unfinished, bytes.count) }
        guard isStart(bytes[2]) else { return (.typed, 1) }
        var at = 3
        while at < bytes.count {
            switch bytes[at] {
            case 0x07 where bytes[1] == UInt8(ascii: "]"): return (.answer, at + 1)
            case escape:
                guard at + 1 < bytes.count else { return (.unfinished, bytes.count) }
                return bytes[at + 1] == UInt8(ascii: "\\") ? (.answer, at + 2) : (.typed, at)
            case ..<0x20: return (.typed, at)
            default: at += 1
            }
        }
        return (.unfinished, bytes.count)
    }

    private static func isDigit(_ byte: UInt8) -> Bool { UInt8(ascii: "0")...UInt8(ascii: "9") ~= byte }
}
