import SwiftUI

/// A few lines of a code block, drawn as a separate text.
struct CodePart: Identifiable, Equatable, Sendable {
    /// Counted from the top, so it stays the same while the block grows.
    var id: Int
    var text: AttributedString
}

/// Splits a code block into parts while it is streaming in.
///
/// SwiftUI lays out a text as a whole on any change, and for a few hundred lines that takes longer than
/// the next chunk needs to arrive. With parts, only the last one is laid out again. Text selection can't
/// cross parts, so a finished block goes back to being a single text.
struct GrowingCode {
    static let linesPerPart = 40

    private var code = ""
    private var highlightedCode: String?
    /// The highlighting doesn't match the current code, but may match once more of it has arrived.
    private var hasStrayColors = false
    private var parts: [CodePart] = []

    /// The parts of `code`. Joined with line breaks they equal `displayed(code, highlighted:)`.
    mutating func update(_ code: String, highlighted: HighlightedCode?) -> [CodePart] {
        let known = self.code.utf8.count
        if !parts.isEmpty, !hasStrayColors, highlighted?.code == highlightedCode, code.utf8.starts(with: self.code.utf8),
           // Not if the new text extends the last character, for example with an accent.
           let end = code.utf8.index(code.startIndex, offsetBy: known).samePosition(in: code)
        {
            if code.utf8.count > known, let last = parts.popLast() {
                parts += Self.split(last.text + AttributedString(code[end...]), firstID: last.id)
            }
        } else {
            if let highlighted, let last = highlighted.parts.last, let rest = Self.uncolored(code, after: highlighted) {
                parts = highlighted.parts
                if !rest.isEmpty { parts = parts.dropLast() + Self.split(last.text + AttributedString(rest), firstID: last.id) }
            } else {
                parts = Self.split(Self.displayed(code, highlighted: highlighted), firstID: 0)
            }
            highlightedCode = highlighted?.code
            hasStrayColors = highlighted.map { Self.uncolored(code, after: $0) == nil } ?? false
        }
        self.code = code
        return parts
    }

    /// While a block streams in, the colours of the part that was already highlighted stay on
    /// and only the new text is plain, so the block does not flash between coloured and plain.
    static func displayed(_ code: String, highlighted: HighlightedCode?) -> AttributedString {
        guard let highlighted, let rest = uncolored(code, after: highlighted) else { return AttributedString(code) }
        return rest.isEmpty ? highlighted.text : highlighted.text + AttributedString(rest)
    }

    /// The part of `code` after the highlighted text. Nil if `code` doesn't start with that text.
    private static func uncolored(_ code: String, after highlighted: HighlightedCode) -> Substring? {
        guard code.utf8.starts(with: highlighted.code.utf8), let split = highlighted.code.endIndex.samePosition(in: code) else { return nil }
        return code[split...]
    }

    static func split(_ text: AttributedString, firstID: Int) -> [CodePart] {
        var parts: [CodePart] = []
        let characters = text.characters
        var start = characters.startIndex
        var lines = 0
        var index = start
        while index < characters.endIndex {
            let next = characters.index(after: index)
            if characters[index] == "\n" || characters[index] == "\r\n" {
                lines += 1
                // A lone empty line has a different height than one inside a text, so it never gets its own part.
                if lines == linesPerPart, next < characters.endIndex {
                    parts.append(CodePart(id: firstID + parts.count, text: AttributedString(text[start..<index])))
                    start = next
                    lines = 0
                }
            }
            index = next
        }
        parts.append(CodePart(id: firstID + parts.count, text: AttributedString(text[start...])))
        return parts
    }
}

/// Keeps the parts between updates without triggering any, like the parser of `MarkdownText`.
@MainActor
final class GrowingCodeBox {
    private var growing = GrowingCode()

    func parts(of code: String, highlighted: HighlightedCode?) -> [CodePart] {
        growing.update(code, highlighted: highlighted)
    }

    func clear() {
        growing = GrowingCode()
    }
}

/// Equatable, so unchanged parts are not laid out again.
struct CodePartView: View, Equatable {
    let text: AttributedString
    let piece: Int?

    var body: some View {
        HighlightedText(text, piece: piece)
            .zoomedFont(size: MarkdownMetrics.codeFontSize, design: .monospaced)
            .lineSpacing(MarkdownMetrics.codeLineSpacing)
            .fixedSize()
    }
}
