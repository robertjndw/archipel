import AppKit
import GitKit
import Testing
@testable import EditorUI

@MainActor
struct DiffWrappingTests {
    private func pieces(_ text: String, _ columns: Int) throws -> [String] {
        let units = Array(text.utf16)
        return try #require(DiffWrapping.breaksInASCII(text, columns: columns)).map { String(decoding: units[$0], as: UTF16.self) }
    }

    @Test func linesBreakAfterASpace() throws {
        #expect(try pieces("let value = compute(x)", 12) == ["let value = ", "compute(x)"])
        // The space that no longer fits stays where the line ends.
        #expect(try pieces("0123456789 abc", 10) == ["0123456789 ", "abc"])
        #expect(try pieces("short", 10) == ["short"])
        #expect(try pieces("", 10) == [""])
    }

    @Test func aWordThatDoesNotFitBreaksAnywhereAndIndentationIsNoWord() throws {
        #expect(try pieces("0123456789abcdef", 10) == ["0123456789", "abcdef"])
        #expect(try pieces("    0123456789abcdef", 10) == ["    012345", "6789abcdef"])
        #expect(try pieces("\t\tab cd", 11) == ["\t\tab ", "cd"])
    }

    @Test func otherTextIsMeasured() {
        #expect(DiffWrapping.breaksInASCII("日本語", columns: 10) == nil)
        let text = String(repeating: "日本語テキスト ", count: 12)
        let width = EditorMetrics.actualSize.characterWidth * 20
        let breaks = DiffWrapping.breaks(in: text, width: width, metrics: .actualSize)
        #expect(breaks.count > 3)
        #expect(breaks.first?.lowerBound == 0 && breaks.last?.upperBound == text.utf16.count)
        #expect(zip(breaks, breaks.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    }

    /// One long added line between short ones. Its old side is empty.
    private static let words = (0..<60).map { "word\($0)" }.joined(separator: " ")
    private let document = DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
        GitDiffHunk(oldStart: 1, oldCount: 60, newStart: 1, newCount: 61, lines: (1...30).map { GitDiffLine(.context, "line \($0)") }
            + [GitDiffLine(.added, words)] + (31...60).map { GitDiffLine(.context, "line \($0)") }),
    ]))

    private func view(wraps: Bool, presentation: DiffPresentation = .sideBySide, width: CGFloat = 700) -> DiffContainerView {
        let view = DiffContainerView()
        show(in: view, wraps: wraps, presentation: presentation)
        lay(view, width: width)
        return view
    }

    private func show(in view: DiffContainerView, wraps: Bool, presentation: DiffPresentation = .sideBySide) {
        view.configure(document: document, version: 1, presentation: presentation, showsAllLines: true, highlights: nil, wrapsLines: wraps)
    }

    private func lay(_ view: DiffContainerView, width: CGFloat) {
        view.frame = NSRect(x: 0, y: 0, width: width, height: 300)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }

    @Test(arguments: [DiffPresentation.sideBySide, .inline])
    func aLongLineMakesItsRowTallerOnBothSides(presentation: DiffPresentation) throws {
        let view = view(wraps: true, presentation: presentation)
        let layout = try #require(view.layoutState)
        let height = layout.metrics.lineHeight
        #expect(layout.lineCount(ofItem: 30) > 1)
        #expect(layout.height(ofItem: 30) == CGFloat(layout.lineCount(ofItem: 30)) * height)
        #expect(layout.top(ofItem: 30) == 30 * height)
        #expect(layout.top(ofItem: 31) == 30 * height + layout.height(ofItem: 30))
        // Its last point still belongs to it, the next one to the row below.
        #expect(layout.item(at: layout.top(ofItem: 31) - 1) == 30)
        #expect(layout.item(at: layout.top(ofItem: 31)) == 31)
        #expect(layout.item(at: -1) < 0)
        #expect(layout.item(at: layout.top(ofItem: layout.items.count)) == layout.items.count)
        for isOld in [true, false] {
            let pane = try #require(view.pane(showingOld: isOld))
            let clip = try #require(pane.enclosingScrollView?.contentView)
            #expect(pane.frame.width == clip.bounds.width)
            #expect(pane.frame.height >= layout.top(ofItem: layout.items.count))
        }
    }

    @Test func theTextIsAllThereAndInsideThePane() throws {
        let view = view(wraps: true)
        let pane = try #require(view.pane(showingOld: false))
        let places = pane.places(row: 30, columns: 0..<Self.words.utf16.count)
        #expect(places.count == view.layoutState?.lineCount(ofItem: 30))
        #expect(places.first?.columns.lowerBound == 0 && places.last?.columns.upperBound == Self.words.utf16.count)
        #expect(zip(places, places.dropFirst()).allSatisfy { $0.columns.upperBound == $1.columns.lowerBound && $0.rect.maxY == $1.rect.minY })
        // A trailing space may hang over.
        #expect(places.allSatisfy { $0.rect.maxX <= pane.bounds.maxX + EditorMetrics.actualSize.characterWidth })
    }

    @Test func clicksFindTheirColumnOnEveryLine() throws {
        let view = view(wraps: true)
        let pane = try #require(view.pane(showingOld: false))
        let layout = try #require(view.layoutState)
        for column in [3, 90, 200, 330] {
            let place = try #require(pane.places(row: 30, columns: column..<(column + 1)).first)
            #expect(pane.textPosition(at: NSPoint(x: place.rect.minX + 1, y: place.rect.midY), in: layout) == DiffTextPosition(row: 30, column: column))
        }
        #expect(pane.textPosition(at: NSPoint(x: 10, y: layout.top(ofItem: 31) + 2), in: layout).row == 31)
    }

    @Test func turningItOnAndResizingKeepTheLineAtTheTop() throws {
        let view = view(wraps: false)
        let clip = try #require(view.pane(showingOld: false)?.enclosingScrollView?.contentView)
        clip.setBoundsOrigin(NSPoint(x: 200, y: 40 * EditorMetrics.actualSize.lineHeight))
        #expect(view.visibleRows.lowerBound == 40)
        show(in: view, wraps: true)
        view.layoutSubtreeIfNeeded()
        #expect(view.visibleRows.lowerBound == 40)
        #expect(clip.bounds.minX == 0)
        let before = view.layoutState?.lineCount(ofItem: 30)
        lay(view, width: 460)
        #expect(view.visibleRows.lowerBound == 40)
        #expect(try #require(view.layoutState).lineCount(ofItem: 30) > (before ?? 0))
        show(in: view, wraps: false)
        view.layoutSubtreeIfNeeded()
        #expect(view.visibleRows.lowerBound == 40)
        #expect(view.layoutState?.wrapsLines == false)
    }
}
