import AppKit
@testable import EditorUI
import SwiftUI
import Testing

struct GrowingCodeTests {
    /// Colors every other line, like a highlighter would.
    private func highlighted(_ code: String) -> HighlightedCode {
        var text = AttributedString()
        for (index, line) in code.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if index > 0 { text += AttributedString("\n") }
            var piece = AttributedString(line)
            if index.isMultiple(of: 2) { piece.swiftUI.foregroundColor = .red }
            text += piece
        }
        return HighlightedCode(code: code, text: text)
    }

    private func joined(_ parts: [CodePart]) -> AttributedString {
        parts.dropFirst().reduce(into: parts[0].text) { $0 += AttributedString("\n") + $1.text }
    }

    @Test func onlyTheLastPartChanges() {
        let code = (0..<100).map { "line \($0)" }.joined(separator: "\n")
        var growing = GrowingCode()
        let before = growing.update(code, highlighted: nil)
        let after = growing.update(code + " and more\n\nand more", highlighted: nil)
        #expect(before.map(\.id) == [0, 1, 2] && after.map(\.id) == [0, 1, 2])
        #expect(before.prefix(2) == after.prefix(2) && before[2] != after[2])
        #expect(joined(after) == AttributedString(code + " and more\n\nand more"))
    }

    @Test func anEmptyLineNeverGetsItsOwnPart() {
        let code = Array(repeating: "x", count: GrowingCode.linesPerPart).joined(separator: "\n")
        var growing = GrowingCode()
        #expect(growing.update(code + "\n", highlighted: nil).map { String($0.text.characters) } == [code + "\n"])
        #expect(growing.update(code + "\ny", highlighted: nil).map { String($0.text.characters) } == [code, "y"])
        #expect(growing.update("", highlighted: nil) == [CodePart(id: 0, text: AttributedString())])
    }

    /// The parts must not depend on how the code arrives or when its colors do.
    @Test(arguments: Array(UInt64(1)...30))
    func growingMatchesStartingOver(seed: UInt64) {
        var generator = SplitMix64(seed: seed)
        let chunks = ["a", "let b = 1", "\n", "\n", "\n\n\n", "  ", "e", "\u{301}", "\u{1F468}", "\u{200D}\u{1F469}", "\r\n", "x\ny\nz\n"]
        var growing = GrowingCode()
        var code = ""
        var colors: HighlightedCode?
        for step in 0..<150 {
            switch Int.random(in: 0..<20, using: &generator) {
            case 0: colors = highlighted(code)
            case 1: colors = highlighted(code + "later")
            case 2 where step > 100: code = String(code.prefix(code.count / 2))
            default: code += chunks.randomElement(using: &generator)!
            }
            // As it comes from the highlighter, which splits its text already.
            let split = colors.map { HighlightedCode(code: $0.code, text: $0.text, parts: GrowingCode.split($0.text, firstID: 0)) }
            let parts = growing.update(code, highlighted: step.isMultiple(of: 2) ? split : colors)
            var fresh = GrowingCode()
            #expect(parts == fresh.update(code, highlighted: colors))
            #expect(parts.map(\.id) == Array(parts.indices))
            #expect(parts.allSatisfy { !$0.text.characters.isEmpty } || parts.count == 1 || code.contains("\n\n"))
            if !code.contains("\r\n") { #expect(joined(parts) == GrowingCode.displayed(code, highlighted: colors)) }
        }
    }

    /// Nothing may move when the parts are replaced by a single text at the end of the block.
    @MainActor
    @Test(arguments: [0.8, 1, 1.1, 1.25, 1.33, 1.5, 2] as [CGFloat])
    func partsTakeTheRoomOfOneText(zoom: CGFloat) {
        let lines = ["let a = 1", "", "日本語 = 2", "    // 🎉 and quite a bit more of a line", "שלום", "\ttab", ""]
        for count in [1, 39, 40, 41, 80, 81, 95, 120] {
            let code = (0..<count).map { lines[$0 % lines.count] }.joined(separator: "\n")
            for code in [code, code + "\n"] {
                func size(isGrowing: Bool) -> CGSize {
                    let block = MarkdownCodeBlock(language: nil, code: code, piece: 0, isGrowing: isGrowing)
                    return NSHostingView(rootView: block.fixedSize().environment(\.contentZoom, zoom)).fittingSize
                }
                #expect(size(isGrowing: true) == size(isGrowing: false), "\(count) lines")
            }
        }
    }
}
