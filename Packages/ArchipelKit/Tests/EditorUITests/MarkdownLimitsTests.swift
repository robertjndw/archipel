import AppKit
import SwiftUI
import Testing
@testable import EditorUI

/// Nothing anyone writes may end the app or hold it up, and anything ordinary looks as it always did.
/// These run on the small stacks of the shared pool, where recursion hurts first.
struct MarkdownLimitsTests {
    nonisolated static let deep: [String: String] = [
        "quotes": String(repeating: ">", count: 20_000) + " x",
        "spaced quotes": String(repeating: "> ", count: 20_000) + "x",
        "lists": String(repeating: "- ", count: 20_000) + "x",
        "lists over lines": (0..<120).map { String(repeating: "  ", count: $0) + "- x\n" }.joined(),
        "quoted lists": String(repeating: "> - ", count: 5000) + "x",
        "emphasis": String(repeating: "*a **a ", count: 5000) + String(repeating: "** a*", count: 5000),
        "strikethrough": String(repeating: "*a ~~a ", count: 5000) + String(repeating: "a~~ a*", count: 5000),
        "links": String(repeating: "[", count: 5000) + "x" + String(repeating: "](/a)", count: 5000),
        "images": String(repeating: "![", count: 5000) + "x" + String(repeating: "](/a)", count: 5000),
        "in a table": "| a |\n|---|\n| " + String(repeating: "*a **a ", count: 2000) + String(repeating: "** a*", count: 2000) + " |\n",
    ]

    @Test(arguments: deep.keys.sorted()) func nestingIsHarmless(_ name: String) {
        let source = "# Title\n\n" + Self.deep[name]!
        let blocks = MarkdownDocument.parse(source)
        #expect(!blocks.isEmpty)
        #expect(MarkdownText.searchableText(of: source).joined().contains("x") || name.contains("emph") || name.contains("table") || name.contains("strike"))
        _ = MarkdownBlock.start(of: blocks, within: 100)
        _ = MarkdownHTML.render(source)
        _ = MarkdownHTML.codeBlocks(in: source)
    }

    @Test func whatIsTooDeepIsShownAsItIs() {
        let source = "One\nline\n\n" + String(repeating: ">", count: 3000) + " <b>\r\n \t\r\nEnd *here*\n"
        #expect(MarkdownDocument.parse(source).map(\.kind) == [
            .paragraph(AttributedString("One\nline")), .paragraph(AttributedString(String(repeating: ">", count: 3000) + " <b>")), .paragraph(AttributedString("End *here*")),
        ])
        #expect(MarkdownHTML.render(source) == "<pre><code>\(MarkdownHTML.escape(source))</code></pre>\n")
        #expect(MarkdownHTML.codeBlocks(in: source + "\n```swift\nlet a = 1\n```\n").isEmpty)
    }

    /// Deeper than anything written by hand, and Markdown all the same.
    @Test func nestingWithinReasonIsKept() {
        let depth = 20
        var kind = MarkdownDocument.parse(String(repeating: "> ", count: depth) + "*x*").first?.kind
        for _ in 0..<depth {
            guard case let .blockQuote(blocks) = kind else { Issue.record("not a quote"); return }
            kind = blocks.first?.kind
        }
        guard case let .paragraph(text) = kind else { Issue.record("no text"); return }
        #expect(text.runs.first?.inlinePresentationIntent == .emphasized)
        // In code none of this means anything.
        let code = String(repeating: ">", count: 5000) + "\n" + String(repeating: " ", count: 5000) + "x"
        #expect(MarkdownDocument.parse("```\n\(code)\n```").first?.kind == .codeBlock(language: nil, code: code))
        // The rules a table or a page of dashes is drawn with.
        #expect(MarkdownDocument.parse(String(repeating: "- ", count: 200)).first?.kind == .thematicBreak)
    }

    @Test func aHugeTextIsNotParsed() {
        let paragraph = "Some *words* here.\n\n"
        let source = String(repeating: paragraph, count: MarkdownLimits.bytes / paragraph.utf8.count + 1)
        #expect(MarkdownDocument.parse(source).last?.kind == .paragraph(AttributedString("Some *words* here.")))
        #expect(MarkdownDocument.parse(String(source.dropLast(paragraph.count))).last?.kind != .paragraph(AttributedString("Some *words* here.")))
    }

    /// A few bytes for each row, which cmark fills up to as many cells as the first has.
    @Test func aTableDoesNotGrowOutOfNothing() {
        let columns = 2000
        let source = "|" + String(repeating: "a|", count: columns) + "\n|" + String(repeating: "-|", count: columns) + "\n" + String(repeating: "|b\n", count: 2000)
        #expect(MarkdownBlock.pieceCount(of: MarkdownDocument.parse(source)) < 10)
    }

    /// Whatever the text turns into on the way, the reader of a stream sees what a full parse shows.
    @Test(arguments: [2, 7]) func streamingPastTheLimitsMatchesAFullParse(_ step: Int) {
        let texts = [
            "# Title\n\nSome *text*.\n\n" + String(repeating: ">", count: 60) + " deep\n\nMore *text*\n\n- a\n",
            "See [x].\n\n[x]: /a\n\n" + String(repeating: "> ", count: 60) + "deep\nand on\n\nMore",
        ]
        for text in texts {
            var parser = MarkdownStreamParser()
            let bytes = Array(text.utf8)
            for end in stride(from: step, through: bytes.count, by: step) {
                let prefix = String(decoding: bytes[..<end], as: UTF8.self)
                let streamed = parser.update(prefix)
                #expect(streamed == MarkdownDocument.parse(prefix), "after \(end) bytes")
                #expect(parser.weights == streamed.map(\.weight))
            }
        }
    }

    // MARK: What is laid out

    @Test func ordinaryRepliesAreShownWhole() {
        for source in StreamSamples.all {
            let blocks = MarkdownDocument.parse(source)
            let (start, isWhole) = MarkdownBlock.start(of: blocks, within: TextExcerpt.page)
            #expect(isWhole && start == blocks)
        }
        #expect(TextExcerpt.start(of: String(repeating: "word ", count: 10_000), pages: 1) == nil)
    }

    nonisolated static let flat: [String: String] = [
        "paragraphs": String(repeating: "word\n\n", count: 20_000),
        "items": String(repeating: "- word\n", count: 20_000),
        "one item": "- " + String(repeating: "word\n  ", count: 20_000),
        "rows": "| a | b |\n|---|---|\n" + String(repeating: "| c | d |\n", count: 10_000),
        "columns": "|" + String(repeating: "a|", count: 20_000) + "\n|" + String(repeating: "-|", count: 20_000) + "\n",
        "lines": String(repeating: "word\n", count: 20_000),
        "code": "```\n" + String(repeating: "word\n", count: 20_000) + "```",
        "one line": String(repeating: "word ", count: 40_000),
        "styles": String(repeating: "*a* `b` ", count: 20_000),
        "quote": String(repeating: "> word\n>\n", count: 20_000),
        "heading": "# " + String(repeating: "word ", count: 40_000),
    ]

    @Test(arguments: flat.keys.sorted()) func aPageIsBounded(_ name: String) {
        let blocks = MarkdownDocument.parse(Self.flat[name]!)
        let pages = [1, 2].map { MarkdownBlock.start(of: blocks, within: TextExcerpt.page * $0) }
        for (index, page) in pages.enumerated() {
            let weight = page.blocks.reduce(0) { $0 + $1.weight }
            let limit = TextExcerpt.page * (index + 1)
            #expect(!page.isWhole && weight <= limit + 8 && weight > limit / 2, "\(weight)")
        }
        #expect(MarkdownBlock.start(of: blocks, within: .max / 2).blocks == blocks)
    }

    @MainActor @Test(arguments: ["quotes", "lists", "quoted lists"]) func whatIsDeepCanBeLaidOut(_ name: String) {
        let view = NSHostingView(rootView: MarkdownText(Self.deep[name]!).frame(width: 600))
        #expect(view.fittingSize.height > 0)
        let nested = NSHostingView(rootView: MarkdownText(String(repeating: "> ", count: MarkdownLimits.depth - 3) + "x").frame(width: 600))
        #expect(nested.fittingSize.height > 0)
    }

    @Test func plainTextIsCutInTheSameWay() throws {
        let text = String(repeating: "wörd\n", count: 20_000)
        let start = try #require(TextExcerpt.start(of: text, pages: 1))
        #expect(text.hasPrefix(start) && TextExcerpt.weight(of: start) <= TextExcerpt.page && start.utf8.count > 10_000)
        #expect(try #require(TextExcerpt.start(of: text, pages: 2)).count > start.count)
        #expect(TextExcerpt.start(of: text, pages: 100) == nil)
    }
}
