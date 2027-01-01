import Foundation

/// What a terminal shows after some output, as far as the agents need it. The app reads the same from
/// Ghostty, which can't run in a package test.
struct TerminalScreen {
    private(set) var rows: [[Character]]
    private(set) var cursor = (row: 0, column: 0)
    /// The texts of desktop notifications (OSC 9).
    private(set) var notifications: [String] = []
    private let columns: Int
    private var saved = (row: 0, column: 0)
    private var region: ClosedRange<Int>
    /// The last column was written, and the next character goes to the next line.
    private var isAtEnd = false

    init(_ output: Data, columns: Int, rows count: Int) {
        self.columns = columns
        rows = Array(repeating: Array(repeating: " ", count: columns), count: count)
        region = 0...(count - 1)
        // A character that is cut off at the end is still on its way.
        read(Array(String(decoding: output, as: UTF8.self).unicodeScalars))
    }

    var text: String {
        rows.map { row in String(row[..<(row.lastIndex { $0 != " " }.map { $0 + 1 } ?? 0)]) }.joined(separator: "\n")
    }

    private mutating func read(_ input: [Unicode.Scalar]) {
        var index = 0
        while index < input.count {
            let scalar = input[index]
            index += 1
            switch scalar {
            case "\u{1B}": escape(input, &index)
            case "\r": move(column: 0)
            case "\n": lineFeed()
            case "\u{8}": move(column: cursor.column - 1)
            case "\t": move(column: (cursor.column / 8 + 1) * 8)
            case _ where scalar.value < 0x20 || scalar.value == 0x7F: break
            // Variation selectors and the like belong to the character before.
            case _ where scalar.properties.generalCategory == .nonspacingMark || scalar.properties.generalCategory == .format: break
            default: put(Character(scalar))
            }
        }
    }

    private mutating func put(_ character: Character) {
        if isAtEnd {
            cursor.column = 0
            lineFeed()
        }
        rows[cursor.row][cursor.column] = character
        isAtEnd = cursor.column == columns - 1
        if !isAtEnd { cursor.column += 1 }
    }

    private mutating func move(row: Int? = nil, column: Int? = nil) {
        if let row { cursor.row = min(max(row, 0), rows.count - 1) }
        if let column { cursor.column = min(max(column, 0), columns - 1) }
        isAtEnd = false
    }

    private mutating func lineFeed() {
        isAtEnd = false
        if cursor.row == region.upperBound { scroll(1) } else { cursor.row = min(cursor.row + 1, rows.count - 1) }
    }

    /// Up for a positive number. From `top`, or for the whole region.
    private mutating func scroll(_ count: Int, from top: Int? = nil) {
        let top = top ?? region.lowerBound
        guard region.contains(top) else { return }
        let blank = Array(repeating: Character(" "), count: columns)
        for _ in 0..<min(abs(count), region.upperBound - top + 1) {
            if count > 0 {
                rows.remove(at: top)
                rows.insert(blank, at: region.upperBound)
            } else {
                rows.remove(at: region.upperBound)
                rows.insert(blank, at: top)
            }
        }
    }

    private mutating func escape(_ input: [Unicode.Scalar], _ index: inout Int) {
        guard index < input.count else { return }
        let kind = input[index]
        index += 1
        switch kind {
        case "[": control(input, &index)
        case "]", "P", "_", "^", "X":
            var text = String.UnicodeScalarView()
            while index < input.count, input[index] != "\u{7}", input[index] != "\u{1B}" {
                text.append(input[index])
                index += 1
            }
            guard index < input.count else { return }
            index += input[index] == "\u{1B}" ? 2 : 1
            let string = String(text)
            // "9;4;" is the progress bar.
            if kind == "]", string.hasPrefix("9;"), !string.hasPrefix("9;4;") { notifications.append(String(string.dropFirst(2))) }
        case "(", ")": index += 1
        case "7": saved = cursor
        case "8": move(row: saved.row, column: saved.column)
        case "D": lineFeed()
        case "E":
            move(column: 0)
            lineFeed()
        case "M": if cursor.row == region.lowerBound { scroll(-1) } else { move(row: cursor.row - 1) }
        default: break
        }
    }

    private mutating func control(_ input: [Unicode.Scalar], _ index: inout Int) {
        var parameters = ""
        while index < input.count, !("@"..."~").contains(input[index]) {
            parameters.unicodeScalars.append(input[index])
            index += 1
        }
        guard index < input.count else { return }
        let final = input[index]
        index += 1
        // Private ones set modes, but for the other screen, which starts empty.
        guard parameters.first.map({ $0.isNumber || $0 == ";" }) ?? true else {
            if ["?1049", "?1047", "?47"].contains(parameters), final == "h" || final == "l" { erase(0..<rows.count) }
            return
        }
        let numbers = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) }
        func number(_ index: Int, or fallback: Int = 1) -> Int { index < numbers.count ? numbers[index] ?? fallback : fallback }
        let count = max(1, number(0))
        switch final {
        case "A": move(row: cursor.row - count)
        case "B", "e": move(row: cursor.row + count)
        case "C", "a": move(column: cursor.column + count)
        case "D": move(column: cursor.column - count)
        case "E": move(row: cursor.row + count, column: 0)
        case "F": move(row: cursor.row - count, column: 0)
        case "G", "`": move(column: count - 1)
        case "d": move(row: count - 1)
        case "H", "f": move(row: count - 1, column: max(1, number(1)) - 1)
        case "J":
            switch number(0, or: 0) {
            case 0:
                erase(cursor.row, from: cursor.column)
                erase((cursor.row + 1)..<rows.count)
            case 1:
                erase(0..<cursor.row)
                erase(cursor.row, to: cursor.column + 1)
            default: erase(0..<rows.count)
            }
        case "K":
            switch number(0, or: 0) {
            case 0: erase(cursor.row, from: cursor.column)
            case 1: erase(cursor.row, to: cursor.column + 1)
            default: erase(cursor.row)
            }
        case "L": scroll(-count, from: cursor.row)
        case "M": scroll(count, from: cursor.row)
        case "S": scroll(count)
        case "T": scroll(-count)
        case "X": erase(cursor.row, from: cursor.column, to: min(columns, cursor.column + count))
        case "P", "@":
            let blanks = Array(repeating: Character(" "), count: min(count, columns - cursor.column))
            if final == "P" {
                rows[cursor.row].removeSubrange(cursor.column..<(cursor.column + blanks.count))
                rows[cursor.row] += blanks
            } else {
                rows[cursor.row].insert(contentsOf: blanks, at: cursor.column)
                rows[cursor.row].removeLast(blanks.count)
            }
        case "r":
            let (top, bottom) = (count - 1, min(number(1, or: rows.count), rows.count) - 1)
            region = top < bottom ? top...bottom : 0...(rows.count - 1)
            move(row: 0, column: 0)
        case "s": saved = cursor
        case "u": move(row: saved.row, column: saved.column)
        default: break
        }
    }

    private mutating func erase(_ range: Range<Int>) { for row in range { erase(row) } }

    private mutating func erase(_ row: Int, from start: Int = 0, to end: Int? = nil) {
        for column in start..<(end ?? columns) { rows[row][column] = " " }
    }
}
