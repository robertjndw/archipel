import AppKit
@testable import ChatUI
import SwiftUI
import Testing

struct OutputTailTests {
    /// The expected result, computed by splitting the whole text.
    private func expected(_ text: String, maximumLines: Int) -> OutputTail.Result {
        let lines = LineDiff.splitLines(text)
        let shown = lines.suffix(maximumLines).map(LineDiff.shown)
        return OutputTail.Result(lines: shown, hiddenLines: lines.count - shown.count)
    }

    private func check(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for maximum in [0, 1, 2, 3, 7, 400] {
            let (tail, wanted) = (OutputTail.tail(of: text, maximumLines: maximum), expected(text, maximumLines: maximum))
            #expect(tail == wanted && tail.text.utf8.elementsEqual(wanted.text.utf8), "\(text.debugDescription), \(maximum) lines", sourceLocation: sourceLocation)
        }
    }

    @Test func countsLinesLikeSplittingDoes() {
        for text in ["", "\n", "\n\n", "\r\n", "\r", "\r\r\n", "\n\r", "a", "a\n", "a\r\nb\r\n", "\r\n\r\n", "a\u{2028}b\u{2029}", "\u{85}a\u{85}", "a\u{0B}b\u{0C}", "\u{301}\n\u{301}"] {
            check(text)
        }
        check((0..<1000).map { "line \($0)" }.joined(separator: "\r\n"))
        check(String(repeating: "é", count: 3000) + "\n" + String(repeating: "x", count: 2000) + "\nend")
    }

    @Test func countsLinesLikeSplittingDoesForRandomText() {
        // Includes characters that contain some of the bytes of a line break.
        let pieces = ["a", "\n", "\n", "\r", "\r\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}", "\u{A8}", "\u{C5}", "\u{2027}", "\u{202A}", "\u{301}", "🎉", "\t", "\u{2068}"]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            check((0..<Int.random(in: 0...20, using: &generator)).map { _ in pieces.randomElement(using: &generator)! }.joined())
        }
    }

    @Test func partsAddUpToTheWholeText() {
        for count in 1...130 {
            for hidden in [0, 1, 38, 39, 40, 41, 100] {
                for blank in [Set<Int>(), [0], [count - 1], [0, 1, count - 1], Set(0..<count)] {
                    let tail = OutputTail.Result(lines: (0..<count).map { blank.contains($0) ? "" : "line \($0)" }, hiddenLines: hidden)
                    let parts = tail.parts()
                    #expect(parts.map(\.text).joined(separator: "\n") == tail.text)
                    #expect(Set(parts.map(\.id)).count == parts.count)
                    #expect(parts.count == 1 || parts.allSatisfy { !$0.text.isEmpty })
                }
            }
        }
    }

    @Test func aNewLineChangesOnlyTheFirstAndTheLastPart() {
        func parts(_ count: Int) -> [OutputTail.Part] {
            OutputTail.tail(of: (0..<count).map { "line \($0)\n" }.joined()).parts()
        }
        let (before, after) = (parts(1010), parts(1011))
        #expect(before.count == 11 && before.map(\.id) == after.map(\.id))
        #expect(before.dropFirst().dropLast() == after.dropFirst().dropLast())
    }

    /// Nothing may move when the parts are replaced by a single text at the end of the command.
    @MainActor
    @Test(arguments: [0.8, 1, 1.1, 1.25, 1.33, 1.5, 2] as [CGFloat])
    func partsTakeTheRoomOfOneText(zoom: CGFloat) {
        let samples = ["Compiling a.swift", "", "日本語", "🎉 done and quite a bit more of a line", "\ttab", ""]
        let font = NSFont.monospacedSystemFont(ofSize: ChatMetrics.codeFontSize * zoom, weight: .regular)
        let spacing = max(0, ChatMetrics.codeLineHeight(zoom: zoom) - NSLayoutManager().defaultLineHeight(for: font))
        for (count, hidden) in [(1, 0), (40, 0), (41, 0), (400, 0), (400, 13), (400, 39)] {
            let tail = OutputTail.Result(lines: (0..<count).map { samples[$0 % samples.count] }, hiddenLines: hidden)
            func size(isGrowing: Bool) -> CGSize {
                let text = OutputText(tail: tail, isGrowing: isGrowing, lineSpacing: spacing).font(Font(font))
                return NSHostingView(rootView: text).fittingSize
            }
            #expect(size(isGrowing: true) == size(isGrowing: false), "\(count) lines after \(hidden)")
        }
    }
}
