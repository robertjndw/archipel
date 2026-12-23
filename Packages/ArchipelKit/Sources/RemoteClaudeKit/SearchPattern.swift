import Foundation

/// Claude writes search patterns for ripgrep. The machine has `grep -E`, whose syntax differs in
/// details, and which takes some of ripgrep's for something else without saying so.
struct SearchPattern: Equatable, Sendable {
    var text: String
    var ignoresCase = false

    init(_ pattern: String) throws(ToolFailure) {
        var scalars = Array(pattern.unicodeScalars)
        if scalars.starts(with: "(?i)".unicodeScalars) {
            ignoresCase = true
            scalars.removeFirst(4)
        }
        guard !scalars.contains("\n") else { throw Self.oneLine }

        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            switch scalar {
            case "\\":
                guard index < scalars.count else { throw ToolFailure("The pattern ends with a backslash.") }
                result.append(contentsOf: try Self.escape(scalars[index]).unicodeScalars)
                index += 1
            case "[":
                result.append(contentsOf: try Self.set(scalars, &index).unicodeScalars)
            case "(" where index < scalars.count && scalars[index] == "?":
                guard index + 1 < scalars.count, scalars[index + 1] == ":" else {
                    throw ToolFailure("Lookaround, named groups and inline flags are not supported in this pattern. Use -i for case, or run another search tool with Bash.")
                }
                result.append("(")
                index += 2
            case "*", "+", "?", "}":
                result.append(scalar)
                // Lazy or not makes no difference to which lines match. In grep it would be a second
                // repetition.
                if index < scalars.count, scalars[index] == "?", scalar != "}" || Self.isRepetition(scalars[..<index]) { index += 1 }
            default: result.append(scalar)
            }
        }
        text = String(result)
    }

    private static let oneLine = ToolFailure("The search goes line by line, so a pattern cannot contain a line break. Use Bash for a match across lines.")

    private static func isRepetition(_ before: ArraySlice<Unicode.Scalar>) -> Bool {
        guard let open = before.lastIndex(of: "{") else { return false }
        return before[(open + 1)...].dropLast().allSatisfy { ("0"..."9").contains($0) || $0 == "," } && before.dropLast().last != "{"
    }

    private static let classes: [Unicode.Scalar: String] = ["d": "0-9", "w": "[:alnum:]_", "s": "[:space:]"]

    private static func escape(_ scalar: Unicode.Scalar) throws(ToolFailure) -> String {
        if let inside = classes[scalar] { return "[\(inside)]" }
        switch scalar {
        case "D", "W", "S": return "[^\(classes[Unicode.Scalar(scalar.value + 32)!]!)]"
        case "t": return "\t"
        case "n", "r": throw oneLine
        case "b", "B": return "\\\(scalar)"
        case "A": return "^"
        case "z": return "$"
        case ".", "[", "]", "{", "}", "(", ")", "*", "+", "?", "|", "^", "$", "\\": return "\\\(scalar)"
        case _ where scalar.properties.isAlphabetic || ("0"..."9").contains(scalar):
            throw ToolFailure("\\\(scalar) is not supported in this pattern.")
        default: return String(Character(scalar))
        }
    }

    /// Between brackets grep knows no escapes. What is special there is told by its place instead.
    private static func set(_ scalars: [Unicode.Scalar], _ index: inout Int) throws(ToolFailure) -> String {
        var isNegated = false
        if index < scalars.count, scalars[index] == "^" {
            isNegated = true
            index += 1
        }
        var body = ""
        var hasBracket = false, hasDash = false, hasCaret = false
        let start = index
        func add(_ scalar: Unicode.Scalar) {
            switch scalar {
            case "]": hasBracket = true
            case "-": hasDash = true
            case "^": hasCaret = true
            default: body.unicodeScalars.append(scalar)
            }
        }
        while index < scalars.count {
            let scalar = scalars[index]
            index += 1
            if scalar == "]", index - 1 > start {
                // A caret goes behind something else, or it would negate.
                if body.isEmpty, hasCaret, !isNegated, !hasBracket { return hasDash ? "[-^]" : "\\^" }
                return "[" + (isNegated ? "^" : "") + (hasBracket ? "]" : "") + body + (hasCaret ? "^" : "") + (hasDash ? "-" : "") + "]"
            }
            if scalar == "[", index < scalars.count, scalars[index] == ":",
               let end = scalars[index...].firstIndex(of: "]"), scalars[end - 1] == ":" {
                body.unicodeScalars.append(contentsOf: scalars[(index - 1)...end])
                index = end + 1
                continue
            }
            var item = scalar
            if scalar == "\\" {
                guard index < scalars.count else { break }
                item = scalars[index]
                index += 1
                if let inside = classes[item] {
                    body += inside
                    continue
                }
                switch item {
                case "t": item = "\t"
                case "n", "r": throw oneLine
                case _ where item.properties.isAlphabetic: throw ToolFailure("\\\(item) is not supported between brackets.")
                default: break
                }
            }
            if index + 1 < scalars.count, scalars[index] == "-", scalars[index + 1] != "]", scalars[index + 1] != "\\", scalars[index + 1] != "[", item != "]", item != "^" {
                body.unicodeScalars.append(contentsOf: [item, "-", scalars[index + 1]])
                index += 2
            } else {
                add(item)
            }
        }
        throw ToolFailure("A [ in the pattern has no matching ]. Write \\[ for the character itself.")
    }
}
