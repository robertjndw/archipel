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

    private static let special: Set<Unicode.Scalar> = ["]", "[", "^", "-"]

    /// Between brackets grep knows no escapes. What is special there is told by its place instead.
    private static func set(_ scalars: [Unicode.Scalar], _ index: inout Int) throws(ToolFailure) -> String {
        var isNegated = false
        if index < scalars.count, scalars[index] == "^" {
            isNegated = true
            index += 1
        }
        var body = ""
        var found: Set<Unicode.Scalar> = []
        let start = index
        func add(_ scalar: Unicode.Scalar) {
            if special.contains(scalar) { found.insert(scalar) } else { body.unicodeScalars.append(scalar) }
        }
        while index < scalars.count {
            if scalars[index] == "]", index > start {
                index += 1
                let has = { (scalar: Unicode.Scalar) in found.contains(scalar) ? String(scalar) : "" }
                // A caret goes behind something else, or it would negate.
                if body.isEmpty, found.contains("^"), !isNegated, found.isDisjoint(with: ["]", "["]) { return found.contains("-") ? "[-^]" : "\\^" }
                // An opening bracket goes where none of `.`, `:` and `=` can follow, with which it would
                // begin a name.
                return "[" + (isNegated ? "^" : "") + has("]") + body + has("[") + has("^") + has("-") + "]"
            }
            if scalars[index] == "[", index + 1 < scalars.count, scalars[index + 1] == ":",
               let end = scalars[(index + 1)...].firstIndex(of: "]"), scalars[end - 1] == ":" {
                body.unicodeScalars.append(contentsOf: scalars[index...end])
                index = end + 1
                continue
            }
            // Two of them are operators in ripgrep, and would only be characters here.
            if ["&", "~", "-"].contains(scalars[index]), index > start, index + 2 < scalars.count, scalars[index + 1] == scalars[index], scalars[index + 2] != "]" {
                throw ToolFailure("\(scalars[index])\(scalars[index]) between brackets is not supported in this pattern. Write \\\(scalars[index]) for the character itself.")
            }
            guard var low = try member(scalars, &index) else {
                body += classes[scalars[index - 1]]!
                continue
            }
            guard index + 1 < scalars.count, scalars[index] == "-", scalars[index + 1] != "]", scalars[index + 1] != "-" else {
                add(low)
                continue
            }
            index += 1
            guard var high = try member(scalars, &index), low <= high else { throw ToolFailure("A range between brackets has to go from one character to a later one.") }
            // The ends of a range cannot be told by their place, so what is special there is taken out
            // of it.
            while low < high, special.contains(low) {
                add(low)
                low = Unicode.Scalar(low.value + 1)!
            }
            while low < high, special.contains(high) {
                add(high)
                high = Unicode.Scalar(high.value - 1)!
            }
            if low == high { add(low) } else { body.unicodeScalars.append(contentsOf: [low, "-", high]) }
        }
        throw ToolFailure("A [ in the pattern has no matching ]. Write \\[ for the character itself.")
    }

    /// One character between brackets. Nil for the name of a class such as `\w`.
    private static func member(_ scalars: [Unicode.Scalar], _ index: inout Int) throws(ToolFailure) -> Unicode.Scalar? {
        let scalar = scalars[index]
        index += 1
        // A set inside of a set in ripgrep.
        if scalar == "[" { throw ToolFailure("A [ between brackets is not supported in this pattern. Write \\[ for the character itself.") }
        guard scalar == "\\", index < scalars.count else { return scalar }
        let escaped = scalars[index]
        index += 1
        if classes[escaped] != nil { return nil }
        switch escaped {
        case "t": return "\t"
        case "n", "r": throw oneLine
        case _ where escaped.properties.isAlphabetic: throw ToolFailure("\\\(escaped) is not supported between brackets.")
        default: return escaped
        }
    }
}
