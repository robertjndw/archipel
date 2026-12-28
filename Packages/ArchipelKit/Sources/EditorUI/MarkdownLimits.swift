import cmark_gfm
import cmark_gfm_extensions
import Foundation

/// What is too much to show as Markdown. Anyone can write the text: an agent, or whoever wrote what
/// it read. swift-markdown and the views both go through a document by recursion, so a few thousand
/// `>` in a row are enough to use up the stack and take the whole app down.
///
/// The limits are far above anything written for a reader. Text beyond them is shown as it is.
enum MarkdownLimits {
    /// Levels of blocks and inlines together. A list takes two for each of its own.
    static let depth = 50
    /// More than one for every two bytes only comes from a table whose short rows are filled up.
    static let nodes = 150_000
    /// For text that is laid out by SwiftUI, and parsed again while it streams in.
    static let bytes = 256 << 10

    /// Whether `text` can be given to swift-markdown. Asks cmark, which it parses with itself and which
    /// needs no more stack for deep nesting. A file in the preview can have any number of nodes: the web
    /// view shows it, and only the depth can hurt.
    static func allow(_ text: String, nodes: Int = nodes) -> Bool {
        // Every level takes a character of its own.
        guard text.utf8.count > depth else { return true }
        cmark_gfm_core_extensions_ensure_registered()
        guard let parser = cmark_parser_new(CMARK_OPT_TABLE_SPANS) else { return false }
        defer { cmark_parser_free(parser) }
        // The same as swift-markdown's, or this would look at another tree.
        for name in ["table", "strikethrough", "tasklist"] {
            cmark_parser_attach_syntax_extension(parser, cmark_find_syntax_extension(name))
        }
        cmark_parser_feed(parser, text, text.utf8.count)
        guard let document = cmark_parser_finish(parser) else { return false }
        defer { cmark_node_free(document) }

        var node = document
        var (level, count) = (1, 1)
        while true {
            if let child = cmark_node_first_child(node) {
                node = child
                level += 1
            } else {
                while cmark_node_next(node) == nil {
                    guard level > 1, let parent = cmark_node_parent(node) else { return true }
                    node = parent
                    level -= 1
                }
                guard level > 1, let next = cmark_node_next(node) else { return true }
                node = next
            }
            count += 1
            guard level <= depth, count <= nodes else { return false }
        }
    }
}

extension MarkdownDocument {
    /// `source` as paragraphs without any markup, and where each starts.
    static func plain(_ source: String) -> (blocks: [MarkdownBlock], offsets: [Int]) {
        var blocks: [MarkdownBlock] = []
        var offsets: [Int] = []
        let utf8 = source.utf8
        var start: (index: String.Index, offset: Int)?
        var end = utf8.startIndex
        func finish() {
            guard let from = start else { return }
            blocks.append(MarkdownBlock(id: blocks.count, kind: .paragraph(AttributedString(String(source[from.index..<end])))))
            offsets.append(from.offset)
            start = nil
        }
        var line = utf8.startIndex
        var lineOffset = 0
        while line < utf8.endIndex {
            let lineEnd = utf8[line...].firstIndex { $0 == UInt8(ascii: "\n") || $0 == UInt8(ascii: "\r") } ?? utf8.endIndex
            if utf8[line..<lineEnd].allSatisfy({ $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }) {
                finish()
            } else {
                if start == nil { start = (line, lineOffset) }
                end = lineEnd
            }
            guard lineEnd < utf8.endIndex else { break }
            var next = utf8.index(after: lineEnd)
            if utf8[lineEnd] == UInt8(ascii: "\r"), next < utf8.endIndex, utf8[next] == UInt8(ascii: "\n") { next = utf8.index(after: next) }
            lineOffset += utf8.distance(from: line, to: next)
            line = next
        }
        finish()
        return (blocks, offsets)
    }
}
