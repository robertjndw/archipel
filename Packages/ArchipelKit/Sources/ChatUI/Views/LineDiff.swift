import Foundation

/// One line of a unified diff.
struct DiffLine: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case context
        case added
        case removed
        /// Unchanged lines left out between two hunks.
        case gap
    }

    var id: Int
    var kind: Kind
    var text: String

    /// The line for VoiceOver, which does not see its tint or marker. Nil where there is nothing
    /// to read: the space between two hunks, and an unchanged blank line.
    var spokenText: String? {
        let isBlank = text.allSatisfy(\.isWhitespace)
        return switch kind {
        case .added: String(localized: "Added: \(isBlank ? String(localized: "blank line") : text)")
        case .removed: String(localized: "Removed: \(isBlank ? String(localized: "blank line") : text)")
        case .context: isBlank ? nil : text
        case .gap: nil
        }
    }
}

/// A line-based diff of two texts, for the small edits agents propose. Not a replacement for git:
/// it knows nothing of moves or whitespace, which is fine for showing one edit.
enum LineDiff {
    struct Stats: Equatable, Sendable {
        var added: Int
        var removed: Int
    }

    /// Above this many lines on either side the diff is not computed and the texts are shown as
    /// one removal and one addition. The difference is quadratic in the worst case, and an agent
    /// rewriting a generated file must not stall the transcript.
    static let maximumLines = 4000
    /// The search gives up above this many changed lines, since its memory grows with their square: 32 MB
    /// at this number. A diff that large isn't worth reading anyway.
    static let maximumChanges = 4000

    /// The unified diff from `old` to `new`, keeping `context` unchanged lines around each change.
    /// A nil `old` is a new file.
    static func lines(old: String?, new: String, context: Int = 3) -> [DiffLine] {
        trimmed(changes(old: old, new: new), context: context)
    }

    static func stats(old: String?, new: String) -> Stats {
        var stats = Stats(added: 0, removed: 0)
        for change in changes(old: old, new: new) {
            switch change.kind {
            case .added: stats.added += 1
            case .removed: stats.removed += 1
            case .context, .gap: break
            }
        }
        return stats
    }

    /// Lines as an editor counts them: a trailing newline ends the last line, it does not start
    /// another. Splitting on `isNewline` matters because "\r\n" is one Character and would not
    /// match "\n".
    static func splitLines(_ text: String) -> [Substring] {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    struct Change {
        var kind: DiffLine.Kind
        var text: Substring
    }

    private static func changes(old: String?, new: String) -> [Change] {
        changesAndPrecision(old: old, new: new).changes
    }

    /// The changes, and whether they are approximate because the texts were too long to compare.
    static func changesAndPrecision(old: String?, new: String) -> (changes: [Change], isApproximate: Bool) {
        let newLines = splitLines(new)
        guard let old else { return (newLines.map { Change(kind: .added, text: $0) }, false) }
        let oldLines = splitLines(old)
        guard oldLines.count <= maximumLines, newLines.count <= maximumLines else {
            return (oldLines.map { Change(kind: .removed, text: $0) } + newLines.map { Change(kind: .added, text: $0) }, true)
        }

        // Numbers are faster to compare than lines.
        var numbers: [Substring: Int32] = [:]
        func number(_ line: Substring) -> Int32 {
            if let known = numbers[line] { return known }
            let next = Int32(numbers.count)
            numbers[line] = next
            return next
        }
        let (oldNumbers, newNumbers) = (oldLines.map(number), newLines.map(number))
        // Most edits touch one place in the file, so skip what is equal at both ends.
        let start = zip(oldNumbers, newNumbers).prefix { $0 == $1 }.count
        let end = zip(oldNumbers[start...].reversed(), newNumbers[start...].reversed()).prefix { $0 == $1 }.count
        let (oldMiddle, newMiddle) = (start..<oldLines.count - end, start..<newLines.count - end)
        let found = changedLines(from: oldNumbers[oldMiddle], to: newNumbers[newMiddle])
        let (removed, inserted) = found ?? (Set(oldMiddle), Set(newMiddle))

        var result: [Change] = []
        result.reserveCapacity(max(oldLines.count, newLines.count) + removed.count)
        var (oldIndex, newIndex) = (0, 0)
        while oldIndex < oldLines.count || newIndex < newLines.count {
            // Removals first, so a changed line reads as "was, is" the way every diff shows it.
            if oldIndex < oldLines.count, removed.contains(oldIndex) {
                result.append(Change(kind: .removed, text: oldLines[oldIndex]))
                oldIndex += 1
            } else if newIndex < newLines.count, inserted.contains(newIndex) {
                result.append(Change(kind: .added, text: newLines[newIndex]))
                newIndex += 1
            } else if newIndex < newLines.count {
                result.append(Change(kind: .context, text: newLines[newIndex]))
                oldIndex += 1
                newIndex += 1
            } else {
                break
            }
        }
        return (result, found == nil)
    }

    /// The indices of the lines to remove and insert, as few as possible (Myers' algorithm). Nil above
    /// `maximumChanges`. The standard library's `difference(from:)` has no such limit and takes 256 MB for
    /// two files of `maximumLines` with nothing in common.
    private static func changedLines(from old: ArraySlice<Int32>, to new: ArraySlice<Int32>) -> (removed: Set<Int>, inserted: Set<Int>)? {
        let (oldCount, newCount) = (old.count, new.count)
        guard oldCount > 0, newCount > 0 else { return (Set(old.indices), Set(new.indices)) }
        guard abs(oldCount - newCount) <= maximumChanges else { return nil }
        let limit = min(oldCount + newCount, maximumChanges)
        /// How far into `old` each diagonal has got. Diagonal `k` is at index `limit + 1 + k` and has the
        /// pairs where the line in `old` is `k` further down than the one in `new`.
        var reached = [Int32](repeating: 0, count: 2 * limit + 3)
        /// `reached` before each step, to trace the path back. A step only looks at every other diagonal, so
        /// step `n` saves `n` values.
        var history: [Int32] = []
        func historyIndex(step: Int, diagonal: Int) -> Int { step * (step - 1) / 2 + (diagonal + step - 1) / 2 }

        var steps: Int?
        search: for step in 0...limit {
            for diagonal in stride(from: -step + 1, through: step - 1, by: 2) { history.append(reached[limit + 1 + diagonal]) }
            for diagonal in stride(from: -step, through: step, by: 2) {
                let isInsertion = diagonal == -step || (diagonal != step && reached[limit + diagonal] < reached[limit + 2 + diagonal])
                var x = Int(isInsertion ? reached[limit + 2 + diagonal] : reached[limit + diagonal] + 1)
                while x < oldCount, x - diagonal < newCount, old[old.startIndex + x] == new[new.startIndex + x - diagonal] { x += 1 }
                reached[limit + 1 + diagonal] = Int32(x)
                if x >= oldCount, x - diagonal >= newCount {
                    steps = step
                    break search
                }
            }
        }
        guard let steps else { return nil }

        var (removed, inserted) = (Set<Int>(), Set<Int>())
        var diagonal = oldCount - newCount
        for step in stride(from: steps, to: 0, by: -1) {
            func before(_ diagonal: Int) -> Int { Int(history[historyIndex(step: step, diagonal: diagonal)]) }
            if diagonal == -step || (diagonal != step && before(diagonal - 1) < before(diagonal + 1)) {
                diagonal += 1
                inserted.insert(new.startIndex + before(diagonal) - diagonal)
            } else {
                diagonal -= 1
                removed.insert(old.startIndex + before(diagonal))
            }
        }
        return (removed, inserted)
    }

    /// More of a line than this is of no use to a reader, and one can be a whole minified file.
    static let maximumLineLength = 2000

    static func shown(_ line: Substring) -> String {
        // A character takes at least a byte, and counting them all takes long.
        guard line.utf8.count > maximumLineLength, let end = line.index(line.startIndex, offsetBy: maximumLineLength, limitedBy: line.endIndex), end < line.endIndex else {
            return String(line)
        }
        return line[..<end] + "\u{2026}"
    }

    static func trimmed(_ changes: [Change], context: Int) -> [DiffLine] {
        var keep = [Bool](repeating: false, count: changes.count)
        for (index, change) in changes.enumerated() where change.kind != .context {
            for neighbour in max(0, index - context)...min(changes.count - 1, index + context) {
                keep[neighbour] = true
            }
        }

        var lines: [DiffLine] = []
        var skipped = false
        for (index, change) in changes.enumerated() {
            guard keep[index] else {
                skipped = true
                continue
            }
            // Only between hunks: what was left out before the first one needs no marker.
            if skipped, !lines.isEmpty {
                lines.append(DiffLine(id: lines.count, kind: .gap, text: ""))
            }
            skipped = false
            lines.append(DiffLine(id: lines.count, kind: change.kind, text: shown(change.text)))
        }
        return lines
    }
}

/// The end of long command output, which is where the result is.
enum OutputTail {
    struct Result: Equatable {
        var lines: [String]
        /// The lines as a single text, which is what Find searches.
        var text: String
        /// Lines left out at the start.
        var hiddenLines: Int

        var lineCount: Int { lines.count }

        init(lines: [String], hiddenLines: Int) {
            self.lines = lines
            self.hiddenLines = hiddenLines
            text = lines.joined(separator: "\n")
        }

        /// Splits the text into parts of `size` lines. The cuts are counted from the start of the whole output,
        /// not of the tail: the tail drops its first line whenever a new one arrives, so counting from there
        /// would change every part.
        func parts(of size: Int = 40) -> [Part] {
            var parts: [Part] = []
            var first = 0
            while first < lines.count {
                var id = (hiddenLines + first) / size
                // A lone empty line has a different height than one inside a text, so it never gets its own part.
                if lines[first].isEmpty, (hiddenLines + first + 1) % size == 0 { id += 1 }
                var end = min(lines.count, (id + 1) * size - hiddenLines)
                if end == lines.count - 1, lines[end].isEmpty { end += 1 }
                parts.append(Part(id: id, text: lines[first..<end].joined(separator: "\n")))
                first = end
            }
            return parts
        }
    }

    struct Part: Equatable, Identifiable {
        var id: Int
        var text: String
    }

    /// The last lines of `LineDiff.splitLines(text)`. Scans bytes from the end, because it runs again for
    /// every bit of output and the whole output can be megabytes.
    static func tail(of text: String, maximumLines: Int = 400) -> Result {
        var text = text
        let (ranges, hiddenLines) = text.withUTF8 { lastLines(in: $0, maximumLines: maximumLines) }
        let utf8 = text.utf8
        let lines = ranges.map { range in
            let start = utf8.index(utf8.startIndex, offsetBy: range.lowerBound)
            return LineDiff.shown(text[start..<utf8.index(start, offsetBy: range.count)])
        }
        return Result(lines: lines, hiddenLines: hiddenLines)
    }

    private static func lastLines(in bytes: UnsafeBufferPointer<UInt8>, maximumLines: Int) -> (ranges: [Range<Int>], hiddenLines: Int) {
        guard !bytes.isEmpty else { return ([], 0) }
        var ranges: [Range<Int>] = []
        /// End of the part that hasn't been scanned yet, nil when done. A line break at the very end closes the
        /// last line and doesn't start a new one.
        var end: Int? = bytes.count - lineBreakLength(before: bytes.count, in: bytes)
        while let lineEnd = end, ranges.count < maximumLines {
            var start = lineEnd
            var breakLength = 0
            while start > 0 {
                breakLength = lineBreakLength(before: start, in: bytes)
                if breakLength > 0 { break }
                start -= 1
            }
            ranges.append(start..<lineEnd)
            end = breakLength > 0 ? start - breakLength : nil
        }
        return (ranges.reversed(), end.map { lineBreakCount(in: UnsafeBufferPointer(rebasing: bytes[..<$0])) + 1 } ?? 0)
    }

    /// Length in bytes of the line break right before `end`, zero if there is none. Matches
    /// `Character.isNewline`, so "\r\n" counts as one and Unicode line breaks are included.
    private static func lineBreakLength(before end: Int, in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        guard end > 0 else { return 0 }
        switch bytes[end - 1] {
        case 0x0A: return end > 1 && bytes[end - 2] == 0x0D ? 2 : 1
        case 0x0B, 0x0C, 0x0D: return 1
        case 0x85: return end > 1 && bytes[end - 2] == 0xC2 ? 2 : 0
        case 0xA8, 0xA9: return end > 2 && bytes[end - 2] == 0x80 && bytes[end - 3] == 0xE2 ? 3 : 0
        default: return 0
        }
    }

    private static func lineBreakCount(in bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var count = 0
        var (previous, beforePrevious): (UInt8, UInt8) = (0, 0)
        for byte in bytes {
            if byte < 0x0E {
                if byte >= 0x0A, !(byte == 0x0A && previous == 0x0D) { count += 1 }
            } else if byte >= 0x80 {
                if byte == 0x85 && previous == 0xC2 || (byte == 0xA8 || byte == 0xA9) && previous == 0x80 && beforePrevious == 0xE2 { count += 1 }
            }
            (beforePrevious, previous) = (previous, byte)
        }
        return count
    }
}
