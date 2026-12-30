import Foundation

/// Turns a raw model reply into the exact form a suggestion is shown in, or nil when the reply is not
/// usable. A small model wraps answers in quotes and fences, adds labels, apologizes or rambles; anything
/// that cannot be cleaned into the expected shape is dropped rather than shown cut in half.
enum SuggestionSanitizer {
    static let maxBranchWords = 5
    static let maxCommitLength = 72
    static let maxTitleLength = 40
    static let maxAttentionLength = 120

    static func branchName(_ raw: String) -> String? {
        guard var line = firstLine(raw), !isRefusal(line) else { return nil }
        line = removingLabel(line, ["branch name", "branch"])
        line = unquoted(line)
        // A reply like `feature/fix-login` carries its own prefix; the app adds the user's prefix itself.
        if let slash = line.lastIndex(of: "/") {
            line = String(line[line.index(after: slash)...])
        }
        let words = slugWords(line)
        // More words than a branch name has means the model wrote a sentence, not a name.
        guard !words.isEmpty, words.count <= maxBranchWords * 2 else { return nil }
        return words.prefix(maxBranchWords).joined(separator: "-")
    }

    static func commitMessage(_ raw: String) -> String? {
        guard var line = firstLine(raw), !isRefusal(line) else { return nil }
        line = removingLabel(line, ["commit message", "commit"])
        line = unquoted(line)
        guard let message = limited(line, to: maxCommitLength) else { return nil }
        // Trimmed after the cut too, which can end on a sentence inside the message.
        let trimmed = trimmingTrailing(message, from: ".")
        return trimmed.isEmpty ? nil : trimmed
    }

    static func sessionTitle(_ raw: String) -> String? {
        guard var line = firstLine(raw), !isRefusal(line) else { return nil }
        line = removingLabel(line, ["title"])
        line = plainText(line)
        line = unquoted(line)
        // Checked again once markdown is gone, which can hide an opening like "**Sorry**".
        guard !isRefusal(line), let title = limited(line, to: maxTitleLength) else { return nil }
        // Trimmed after the cut, which can end on punctuation from the middle of the sentence.
        let trimmed = trimmingTrailing(title, from: ".,;:!?")
        return trimmed.isEmpty ? nil : trimmed
    }

    static func attentionLine(_ raw: String) -> String? {
        guard var line = firstLine(raw), !isRefusal(line) else { return nil }
        line = removingLabel(line, ["summary"])
        line = plainText(line)
        line = unquoted(line)
        guard !isRefusal(line) else { return nil }
        return limited(line, to: maxAttentionLength)
    }

    // MARK: Shared steps

    /// The first line that can be the answer, trimmed: not empty, not a code fence marker, no
    /// thinking a model put into its reply, and no "Here is a commit message:" with more after it.
    static func firstLine(_ raw: String) -> String? {
        let answer = raw.replacing(/^\s*<think(ing)?>.*?(<\/think(ing)?>|\z)/.dotMatchesNewlines().ignoresCase(), with: "")
        let lines = answer.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
        return lines.dropLast().first { !introducesNextLine($0) } ?? lines.last
    }

    private static func introducesNextLine(_ line: String) -> Bool {
        trimmingTrailing(line, from: "*_").hasSuffix(":")
    }

    private static let refusalOpenings = [
        "sorry", "i'm sorry", "i am sorry", "i apologize", "i can", "i cannot", "i can't", "i'm unable",
        "i am unable", "i'm not able", "unfortunately", "as an ai", "as a language model",
    ]

    static func isRefusal(_ line: String) -> Bool {
        let folded = unquoted(line).lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
        return refusalOpenings.contains { opening in
            guard folded.hasPrefix(opening) else { return false }
            // "I can" must be followed by a word break, so a title like "Icandy shop" survives.
            let rest = folded.dropFirst(opening.count)
            return rest.first.map { !$0.isLetter } ?? true
        }
    }

    /// Drops a leading `Label:` the model sometimes echoes back from the instructions.
    static func removingLabel(_ line: String, _ labels: [String]) -> String {
        for label in labels {
            let prefix = label + ":"
            if line.lowercased().hasPrefix(prefix) {
                return line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            }
        }
        return line
    }

    private static let quotePairs: [(Character, Character)] = [
        ("\"", "\""), ("'", "'"), ("`", "`"), ("\u{201C}", "\u{201D}"), ("\u{2018}", "\u{2019}"),
        ("\u{00AB}", "\u{00BB}"),
    ]

    /// Strips matching quotes or backticks around the whole line, repeatedly for nested ones.
    static func unquoted(_ line: String) -> String {
        var line = line.trimmingCharacters(in: .whitespaces)
        while line.count >= 2, quotePairs.contains(where: { line.first == $0.0 && line.last == $0.1 }) {
            line = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return line
    }

    static func trimmingTrailing(_ line: String, from characters: String) -> String {
        var line = Substring(line)
        while let last = line.last, characters.contains(last) || last.isWhitespace || last == "\u{2026}" {
            line = line.dropLast()
        }
        return String(line)
    }

    /// Keeps `line` if it fits in `limit`, cuts it at the last word that fits if it runs a little over,
    /// and gives up if it runs far over: a reply twice the asked length is not the asked-for thing.
    static func limited(_ line: String, to limit: Int) -> String? {
        let line = line.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty, line.count <= limit * 2 else { return nil }
        guard line.count > limit else { return line }
        let cut = line.prefix(limit + 1)
        let words: Substring
        if let space = cut.lastIndex(where: \.isWhitespace) {
            words = cut[..<space]
        } else {
            words = cut.prefix(limit)
        }
        let result = words.trimmingCharacters(in: .whitespaces)
        return result.isEmpty ? nil : result
    }

    /// Lowercase ASCII words for a slug. Accents are folded first so "Café" becomes "cafe" instead of "caf",
    /// and camelCase is split so "fixLoginCrash" keeps its three words.
    static func slugWords(_ text: String) -> [String] {
        let folded = text.applyingTransform(.toLatin, reverse: false)?
            .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil) ?? text
        var words: [String] = []
        var current = ""
        var previous: Character?
        for character in folded {
            let isWordCharacter = character.isASCII && (character.isLetter || character.isNumber)
            if !isWordCharacter {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else {
                if character.isUppercase, let previous, previous.isLowercase, !current.isEmpty {
                    words.append(current)
                    current = ""
                }
                current.append(Character(character.lowercased()))
            }
            previous = character
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    /// Markdown markers removed from one line: headings, list bullets, quotes, emphasis, inline code and
    /// links (which keep their text).
    static func plainText(_ line: String) -> String {
        var text = line
        text = text.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        text = text.replacingOccurrences(of: #"^\s*(#{1,6}\s+|>\s*|[-*+]\s+|\d+[.)]\s+)"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(\*\*|__|~~|`)"#, with: "", options: .regularExpression)
        // Single `*` or `_` only count as emphasis next to a word, so snake_case and `a * b` survive.
        text = text.replacingOccurrences(of: #"(?<![\w*])[*_](?=\S)([^*_]+?)(?<=\S)[*_](?![\w*])"#, with: "$1", options: .regularExpression)
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
