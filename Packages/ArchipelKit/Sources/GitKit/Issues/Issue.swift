import Foundation

/// An issue from any tracker. The id is a string so that a tracker with ids like `ENG-123` fits as
/// well as one that numbers its issues.
public struct Issue: Identifiable, Hashable, Sendable {
    public var id: String
    /// How the tracker itself names the issue in text, such as `#42` or `ENG-123`.
    public var label: String
    public var title: String
    public var url: URL
    public var updatedAt: Date?
    /// nil when only the list was loaded, which leaves bodies out to stay small.
    public var body: String?

    public init(id: String, label: String, title: String, url: URL, updatedAt: Date? = nil, body: String? = nil) {
        self.id = id
        self.label = label
        self.title = title
        self.url = url
        self.updatedAt = updatedAt
        self.body = body
    }
}

// MARK: - Branch name

extension Issue {
    /// Long enough to tell issues apart in a branch list, short enough for a sidebar row.
    static let branchNameLimit = 50

    /// `42-fix-login-crash`: the id, then the title in lowercase ASCII words joined by dashes, cut
    /// at a word so the whole name stays near 50 characters. Only `a-z`, `0-9` and single dashes,
    /// never at either end, so it is always a valid git branch name.
    public var branchName: String {
        let idPart = Self.slugWords(id).joined(separator: "-")
        let words = Self.slugWords(title)
        guard !words.isEmpty else { return Self.clipped(idPart.isEmpty ? "issue" : "issue-\(idPart)") }
        guard !idPart.isEmpty else { return Self.joinedWithinLimit(["issue"], words) }
        return Self.joinedWithinLimit([Self.clipped(idPart)], words)
    }

    /// Appends whole words while they fit. A first word that is too long on its own is cut rather
    /// than dropped, so the title still shows.
    private static func joinedWithinLimit(_ head: [String], _ words: [String]) -> String {
        var name = head.joined(separator: "-")
        for (index, word) in words.enumerated() {
            let candidate = name + "-" + word
            if candidate.count <= branchNameLimit {
                name = candidate
            } else {
                if index == 0 { name = clipped(candidate) }
                break
            }
        }
        return name
    }

    private static func clipped(_ slug: String) -> String {
        String(slug.prefix(branchNameLimit)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// Lowercase ASCII words. Other scripts are transliterated first, so a Cyrillic or Greek title
    /// still gives a readable name. Unlike `SuggestionSanitizer.slugWords`, camelCase stays one
    /// word ("iPhone" gives `iphone`, not `i-phone`), and apostrophes join rather than split
    /// ("can't" gives `cant`).
    static func slugWords(_ text: String) -> [String] {
        let apostrophes: Set<Character> = ["'", "\u{2019}", "\u{02BC}", "`"]
        var folded = String(text.filter { !apostrophes.contains($0) })
        folded = folded.applyingTransform(.toLatin, reverse: false) ?? folded
        // Latin-ASCII also spells out letters that have no accent to strip, such as ß and æ.
        folded = folded.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? folded
        folded = folded.applyingTransform(.stripDiacritics, reverse: false) ?? folded
        // Transliteration can bring apostrophes back, for example for the Cyrillic soft sign.
        folded = String(folded.filter { !apostrophes.contains($0) }).lowercased()
        return folded
            .split { !(("a"..."z").contains($0) || ("0"..."9").contains($0)) }
            .map(String.init)
    }
}

// MARK: - Prompt

extension Issue {
    /// Plenty for any issue someone wrote by hand, and keeps a pasted log from flooding the
    /// agent's context or a command line.
    static let promptBodyLimit = 20_000

    /// The first message for an agent that should work on this issue. The body is quoted line by
    /// line so the agent can tell it from the user's own words. That doesn't protect against a
    /// malicious issue, and on a public repository anyone can open one.
    ///
    /// `readMoreCommand` is named when the body had to be cut, so the agent can read the rest.
    public func prompt(readMoreCommand: String?) -> String {
        let cleanTitle = Self.singleLine(title)
        let cleanLabel = Self.singleLine(label)
        var lines = [
            String(localized: "Work on this issue: read it, make the change it asks for, and check that it works."),
            "",
            String(localized: "Issue: \(cleanLabel)"),
            String(localized: "Title: \(cleanTitle)"),
            String(localized: "URL: \(url.absoluteString)"),
            "",
        ]

        var text = Self.sanitized(body ?? "")
        // Leading blank lines and trailing whitespace only add empty quote lines.
        while text.hasPrefix("\n") { text.removeFirst() }
        while text.last?.isWhitespace == true { text.removeLast() }

        if text.isEmpty {
            lines.append(String(localized: "The issue has no description."))
        } else {
            let isCut = text.count > Self.promptBodyLimit
            if isCut { text = String(text.prefix(Self.promptBodyLimit)) }
            lines.append(String(localized: "The issue's text follows, quoted as its author wrote it:"))
            lines.append("")
            lines += text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> \($0)" }
            if isCut {
                lines.append("")
                let limit = Self.promptBodyLimit.formatted()
                if let readMoreCommand {
                    let command = Self.singleLine(readMoreCommand)
                    lines.append(String(localized: "The text was cut off after \(limit) characters. Run \(command) to read all of it."))
                } else {
                    lines.append(String(localized: "The text was cut off after \(limit) characters."))
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Line endings become `\n`, and every other control character except the tab goes. The prompt
    /// ends up as a command line argument, where a NUL would end it early, and an escape sequence
    /// could drive the terminal it is shown in.
    static func sanitized(_ text: String) -> String {
        let unified = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: unified.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control
        })
        return String(scalars)
    }

    /// A title or label on one line: a line break in it would end the field early.
    static func singleLine(_ text: String) -> String {
        sanitized(text)
            .split(whereSeparator: { $0 == "\n" || $0 == "\t" || $0 == " " })
            .joined(separator: " ")
    }
}
