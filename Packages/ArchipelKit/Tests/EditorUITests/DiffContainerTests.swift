import AppKit
import GitKit
import Testing
@testable import EditorUI

/// `count` unchanged lines with an added one in the middle, and more added at the top.
private func document(_ count: Int = 400, change: String = "needle", prepended: [String] = []) -> DiffDocument {
    var lines = prepended.map { GitDiffLine(.added, $0) } + (1...count).map { GitDiffLine(.context, "line \($0)") }
    lines.insert(GitDiffLine(.added, change), at: prepended.count + count / 2)
    return DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
        GitDiffHunk(oldStart: 1, oldCount: count, newStart: 1, newCount: lines.count, lines: lines),
    ]))
}

@MainActor
struct DiffContainerTests {
    private let size = NSRect(x: 0, y: 0, width: 600, height: 300)
    private let root = URL(filePath: "/repo")

    private func show(
        _ document: DiffDocument, in view: DiffContainerView, version: Int = 1, showsAllLines: Bool = false,
        presentation: DiffPresentation = .inline, metrics: EditorMetrics = .actualSize, comments: [ReviewComment] = []
    ) {
        view.configure(
            document: document, version: version, presentation: presentation, showsAllLines: showsAllLines, highlights: nil, metrics: metrics, comments: comments
        )
    }

    private func lay(_ view: DiffContainerView) {
        view.frame = size
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }

    private func top(_ view: DiffContainerView) -> Int { view.visibleRows.lowerBound }

    private func scroll(_ view: DiffContainerView, toItem item: Int) throws {
        let clip = try #require(view.pane(showingOld: false)?.enclosingScrollView?.contentView)
        clip.setBoundsOrigin(NSPoint(x: 0, y: CGFloat(item) * (view.layoutState?.metrics.lineHeight ?? 0)))
    }

    @Test func aDiffComesBackAtItsPlaceWithItsFoldsOpen() throws {
        let state = DiffViewState()
        let first = DiffContainerView(viewState: state)
        show(document(), in: first)
        lay(first)
        first.pane(showingOld: false)?.onExpandFold?(0)
        try scroll(first, toItem: 120)
        #expect(top(first) == 120)
        first.saveViewState()

        let second = DiffContainerView(viewState: state)
        show(document(), in: second)
        // SwiftUI lays it out once without a size, and may take it away again before it has one.
        second.layout()
        second.saveViewState()
        show(document(), in: second)
        lay(second)
        #expect(top(second) == 120)
        #expect(second.layoutState?.items == first.layoutState?.items)
    }

    @Test func zoomingKeepsTheLineAtTheTop() throws {
        let view = DiffContainerView()
        show(document(), in: view, showsAllLines: true)
        lay(view)
        try scroll(view, toItem: 120)
        show(document(), in: view, showsAllLines: true, metrics: .at(1.5))
        #expect(view.layoutState?.metrics.zoom == 1.5)
        #expect(top(view) == 120)
    }

    private func commenting(_ store: ReviewCommentStore) -> DiffCommentContext {
        DiffCommentContext(store: store, root: root, path: "f", staged: false, comments: store.comments(in: root))
    }

    @Test func aCommentInAFoldIsShownAndCanBeScrolledTo() throws {
        let store = ReviewCommentStore()
        let comment = ReviewComment(path: "f", staged: false, side: .new, line: 38, lineText: "line 38", body: "why")
        store.add(comment, in: root)
        store.follow(document(), path: "f", staged: false, in: root)
        let view = DiffContainerView()
        show(document(prepended: ["x", "y"]), in: view)
        DiffReveal.request(comment)
        view.configureComments(commenting(store))
        #expect(view.layoutState?.items.contains(.row(39)) == true)
        lay(view)
        // Two lines came in above it since the comment was made.
        #expect(view.visibleRows.contains(39))
        let pane = try #require(view.pane(showingOld: false))
        #expect(pane.selectedRange?.start == DiffTextPosition(row: 39, column: 0))
        #expect(pane.landingCue?.frame.minY == pane.places(row: 39, columns: 0..<1).first?.rect.minY)
    }

    /// The second text is not in the file, so that comment stays on its number while lines move past.
    @Test(arguments: [("line 38", true), ("rewritten", false)])
    func newVersionsLeaveNoLinesUnfoldedBehindAComment(text: String, follows: Bool) throws {
        let store = ReviewCommentStore()
        store.add(ReviewComment(path: "f", staged: false, side: .new, line: 38, lineText: text, body: "why"), in: root)
        store.follow(document(), path: "f", staged: false, in: root)
        let view = DiffContainerView()
        var added = 0
        for version in 1...3 {
            let document = document(prepended: (0..<added).map { "new \($0)" })
            // The new version reaches the view first, then the store follows it.
            show(document, in: view, version: version, comments: store.comments(in: root))
            view.configureComments(commenting(store))
            store.follow(document, path: "f", staged: false, in: root)
            view.configureComments(commenting(store))
            #expect(store.comments(in: root).map(\.line) == [follows ? 38 + added : 38])

            let fresh = DiffContainerView()
            show(document, in: fresh, comments: store.comments(in: root))
            #expect(view.layoutState?.items == fresh.layoutState?.items)
            added += 10
        }
    }

    @Test func findGoesThroughBothSidesAndOpensTheFoldOfAHit() throws {
        let view = DiffContainerView()
        show(document(change: "line 7 again"), in: view, presentation: .sideBySide)
        lay(view)
        let text = DiffFindText(rows: try #require(view.layoutState).rows, document: try #require(view.layoutState).document)
        // An unchanged line is there once, though both sides show it.
        #expect(text.string.components(separatedBy: "line 7\n").count == 2)

        let finder = DiffFinder(container: view)
        let hit = (text.string as NSString).range(of: "line 120\n")
        #expect(view.pane(showingOld: false)?.places(row: 119, columns: 0..<8).isEmpty == true)
        finder.scrollRangeToVisible(NSRange(location: hit.location, length: 8))
        finder.selectedRanges = [NSValue(range: NSRange(location: hit.location, length: 8))]
        #expect(view.visibleRows.contains(119))
        #expect(view.pane(showingOld: false)?.selectedText == "line 120")
        #expect(finder.firstSelectedRange == NSRange(location: hit.location, length: 8))
        #expect(finder.rects(forCharacterRange: NSRange(location: hit.location, length: 8))?.count == 1)
    }

    @Test func theFindCommandOpensABarAboveTheDiff() throws {
        let view = DiffContainerView()
        show(document(), in: view)
        lay(view)
        let pane = try #require(view.pane(showingOld: false))
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        #expect(pane.responds(to: #selector(NSResponder.performTextFinderAction(_:))))
        pane.performTextFinderAction(item)
        #expect(view.isFindBarVisible)
        lay(view)
        let bar = try #require(view.findBarView)
        #expect(bar.frame.height > 0 && pane.enclosingScrollView?.frame.minY == bar.frame.maxY)

        view.performFind(.hideFindInterface)
        lay(view)
        #expect(!view.isFindBarVisible && pane.enclosingScrollView?.frame.minY == 0)
    }

    @Test func aRemovedLineIsFoundOnTheOldSide() throws {
        let document = DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
            GitDiffHunk(oldStart: 1, oldCount: 3, newStart: 1, newCount: 2, lines: [
                GitDiffLine(.context, "a"), GitDiffLine(.removed, "b"), GitDiffLine(.removed, "c"), GitDiffLine(.added, "B"),
            ]),
        ]))
        let text = DiffFindText(rows: document.sideBySide, document: document)
        #expect(text.string == "a\nb\nB\nc")
        #expect(text.place(of: NSRange(location: 6, length: 1))?.line == DiffFindText.Line(start: 6, length: 1, row: 2, isOld: true))
        #expect(text.offset(row: 1, isOld: false, column: 1) == 5)
        #expect(text.offset(row: 1, isOld: true, column: 0) == 2)
        #expect(text.offset(row: 9, isOld: true, column: 0) == 7)
        // The new side has nothing in row 2, so a place there is the line after it.
        #expect(text.offset(row: 0, isOld: true, column: 1) == 1)
    }
}
