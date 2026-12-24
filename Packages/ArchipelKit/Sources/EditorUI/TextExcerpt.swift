import SwiftUI
import UISupport

/// The part of a long text that is laid out at once.
///
/// A text view takes all it is given on the main thread: twenty thousand short paragraphs, which are
/// only 60 KB, hold up the app for a quarter of a minute. The rest comes page by page when the reader
/// asks. A page is far more than any reply somebody meant to be read.
public enum TextExcerpt {
    /// The weight of one page. Four units are what a paragraph costs, about a millisecond.
    static let page = 4000
    private static let bytesPerUnit = 25

    /// The start of `text` that fits on `pages`, or nil when all of it does.
    public static func start(of text: String, pages: Int) -> String? {
        let limit = page * pages
        // Not even with nothing but line breaks.
        guard text.utf8.count > limit, weight(of: text) > limit else { return nil }
        return start(of: text, within: limit)
    }

    static func weight(of text: String) -> Int {
        text.utf8.reduce(text.utf8.count / bytesPerUnit) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
    }

    static func weight(of text: AttributedString) -> Int {
        weight(of: String(text.characters)) + text.runs.count
    }

    static func start(of text: String, within limit: Int) -> String {
        var cost = Cost()
        return String(text[..<(cost.end(in: text, within: limit) ?? text.endIndex)])
    }

    static func start(of text: AttributedString, within limit: Int) -> AttributedString {
        var cost = Cost()
        for run in text.runs {
            cost.pieces += 1
            if let end = cost.end(in: text[run.range].characters, within: limit) { return AttributedString(text[..<end]) }
        }
        return text
    }

    private struct Cost {
        /// Runs and line breaks.
        var pieces = 0
        var bytes = 0

        /// Adds `text` and returns where it gets too much, or nil when it doesn't.
        mutating func end<Text: Collection<Character>>(in text: Text, within limit: Int) -> Text.Index? {
            for index in text.indices {
                let character = text[index]
                bytes += character.utf8.count
                if character.isNewline { pieces += 1 }
                guard pieces + bytes / TextExcerpt.bytesPerUnit <= limit else { return index }
            }
            return nil
        }
    }
}

extension MarkdownBlock {
    /// What it costs to lay out, see `TextExcerpt`.
    var weight: Int {
        switch kind {
        case let .paragraph(text), let .heading(_, text): 4 + TextExcerpt.weight(of: text)
        case let .codeBlock(_, code): 4 + TextExcerpt.weight(of: code)
        case let .blockQuote(blocks): blocks.reduce(4) { $0 + $1.weight }
        case let .unorderedList(items), let .orderedList(_, items): items.reduce(4) { $0 + $1.weight }
        case let .table(table): table.rows.reduce(4 + Self.weight(of: table.header)) { $0 + Self.weight(of: $1) }
        case .thematicBreak: 4
        }
    }

    fileprivate static func weight(of row: [AttributedString]) -> Int {
        row.reduce(1) { $0 + 1 + TextExcerpt.weight(of: $1) }
    }

    /// The start of a document that weighs at most `limit`, and whether that is all of it. `weights`
    /// are those of `blocks`, for whoever knows them already.
    static func start(of blocks: [MarkdownBlock], weights: [Int]? = nil, within limit: Int) -> (blocks: [MarkdownBlock], isWhole: Bool) {
        var left = limit
        for (index, block) in blocks.enumerated() {
            let weight = weights?[index] ?? block.weight
            guard weight > left else {
                left -= weight
                continue
            }
            return (Array(blocks[..<index]) + (block.start(within: left).map { [$0] } ?? []), false)
        }
        return (blocks, true)
    }

    /// As much of a block that is too heavy as fits.
    private func start(within limit: Int) -> MarkdownBlock? {
        let left = limit - 4
        guard left > 0 else { return nil }
        let start: Kind?
        switch kind {
        case let .paragraph(text): start = .paragraph(TextExcerpt.start(of: text, within: left))
        case let .heading(level, text): start = .heading(level: level, text: TextExcerpt.start(of: text, within: left))
        case let .codeBlock(language, code): start = .codeBlock(language: language, code: TextExcerpt.start(of: code, within: left))
        case let .blockQuote(blocks):
            let blocks = Self.start(of: blocks, within: left).blocks
            start = blocks.isEmpty ? nil : .blockQuote(blocks)
        case let .unorderedList(items):
            let items = MarkdownListItem.start(of: items, within: left)
            start = items.isEmpty ? nil : .unorderedList(items)
        case let .orderedList(number, items):
            let items = MarkdownListItem.start(of: items, within: left)
            start = items.isEmpty ? nil : .orderedList(start: number, items: items)
        case let .table(table): start = .table(table.start(within: left))
        case .thematicBreak: start = nil
        }
        return start.map { MarkdownBlock(id: id, kind: $0) }
    }
}

private extension MarkdownListItem {
    var weight: Int { blocks.reduce(4) { $0 + $1.weight } }

    static func start(of items: [MarkdownListItem], within limit: Int) -> [MarkdownListItem] {
        var left = limit
        var kept: [MarkdownListItem] = []
        for item in items {
            let weight = item.weight
            guard weight > left else {
                kept.append(item)
                left -= weight
                continue
            }
            let blocks = MarkdownBlock.start(of: item.blocks, within: left - 4).blocks
            if !blocks.isEmpty { kept.append(MarkdownListItem(id: item.id, checkbox: item.checkbox, blocks: blocks)) }
            break
        }
        return kept
    }
}

private extension MarkdownTable {
    func start(within limit: Int) -> MarkdownTable {
        let columns = max(1, min(alignments.count, limit / 4))
        var left = limit
        func cells(_ row: [AttributedString]) -> [AttributedString]? {
            let cells = Array(row.prefix(columns))
            let weight = MarkdownBlock.weight(of: cells)
            guard weight <= left else { return nil }
            left -= weight
            return cells
        }
        let header = cells(header) ?? self.header.prefix(columns).map { TextExcerpt.start(of: $0, within: max(1, limit / columns - 3)) }
        var rows: [[AttributedString]] = []
        for row in self.rows {
            guard let cells = cells(row) else { break }
            rows.append(cells)
        }
        return MarkdownTable(alignments: Array(alignments.prefix(columns)), header: header, rows: rows)
    }
}

/// Under a text that goes on.
public struct ShowMoreButton: View {
    private let action: () -> Void

    public init(action: @escaping () -> Void) { self.action = action }

    public var body: some View {
        Button("Show More", action: action)
            .buttonStyle(.link)
            .zoomedFont(.callout)
            .accessibilityHint("Shows more of this long text")
            .accessibilityIdentifier("text.showMore")
    }
}
