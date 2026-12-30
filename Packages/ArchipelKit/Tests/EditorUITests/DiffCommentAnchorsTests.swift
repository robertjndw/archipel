import Foundation
import GitKit
import Testing
@testable import EditorUI

private func comment(
    _ path: String, _ line: Int, side: ReviewComment.Side = .new, staged: Bool = false, code: String = "code", _ body: String = "fix"
) -> ReviewComment {
    ReviewComment(path: path, staged: staged, side: side, line: line, lineText: code, body: body)
}

struct DiffCommentAnchoringTests {
    /// Old: a b c d. New: a B d e. Rows side by side: a | b/B | c/- | d | -/e.
    private let document = DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
        GitDiffHunk(oldStart: 10, oldCount: 4, newStart: 10, newCount: 4, lines: [
            GitDiffLine(.context, "a"),
            GitDiffLine(.removed, "b"),
            GitDiffLine(.removed, "c"),
            GitDiffLine(.added, "B"),
            GitDiffLine(.context, "d"),
            GitDiffLine(.added, "e"),
        ]),
    ]))

    private func anchors(_ rows: [DiffRow], _ role: DiffPaneRole) -> [String?] {
        rows.map { row in
            DiffCommentAnchoring.anchor(for: row, role: role, in: document).map { "\($0.anchor.side.rawValue)\($0.anchor.line) \($0.text)" }
        }
    }

    @Test func sideBySideOldPaneAnchorsContextOnTheNewSide() {
        #expect(anchors(document.sideBySide, .old) == ["new10 a", "old11 b", "old12 c", "new12 d", nil])
    }

    @Test func sideBySideNewPane() {
        #expect(anchors(document.sideBySide, .new) == ["new10 a", "new11 B", nil, "new12 d", "new13 e"])
    }

    @Test func unifiedMapsRemovedRowsToTheOldSide() {
        #expect(anchors(document.unified, .unified) == ["new10 a", "old11 b", "old12 c", "new11 B", "new12 d", "new13 e"])
    }

    @Test func marksOnlyVisibleRowsWithComments() {
        let anchors: Set = [DiffLineAnchor(side: .new, line: 12), DiffLineAnchor(side: .old, line: 11), DiffLineAnchor(side: .new, line: 99)]
        let items = DiffFolding.allRows(document.sideBySide)
        #expect(DiffCommentAnchoring.markedItems(items, rows: document.sideBySide, role: .old, document: document, anchors: anchors) == [1, 3])
        #expect(DiffCommentAnchoring.markedItems(items, rows: document.sideBySide, role: .new, document: document, anchors: anchors) == [3])
        #expect(DiffCommentAnchoring.markedItems(items, rows: document.sideBySide, role: .new, document: document, anchors: []) == [])
    }

    @Test func aCommentWhoseLineNowReadsDifferentlyIsStale() {
        let comments = [
            comment("f", 12, code: "d"),
            // Made on old line 11 when it still read "x"; the number now shows "b".
            comment("f", 11, side: .old, code: "x"),
            comment("f", 13, code: "e"),
        ]
        let items = DiffFolding.allRows(document.sideBySide)
        #expect(DiffCommentAnchoring.staleItems(items, rows: document.sideBySide, role: .old, document: document, comments: comments) == [1])
        #expect(DiffCommentAnchoring.staleItems(items, rows: document.sideBySide, role: .new, document: document, comments: comments) == [])
        #expect(DiffCommentAnchoring.staleItems(items, rows: document.unified, role: .unified, document: document, comments: []) == [])
    }

    @Test func commentsInsideAFoldHaveNoMarker() {
        var lines = (1...20).map { GitDiffLine(.context, "\($0)") }
        lines.insert(GitDiffLine(.added, "new"), at: 10)
        let document = DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
            GitDiffHunk(oldStart: 1, oldCount: 20, newStart: 1, newCount: 21, lines: lines),
        ]))
        let items = DiffFolding.items(for: document.unified)
        // Line 2 is folded away, line 11 is the addition, and line 8 is visible context.
        let anchors = Set([2, 8, 11].map { DiffLineAnchor(side: .new, line: $0) })
        let marked = DiffCommentAnchoring.markedItems(items, rows: document.unified, role: .unified, document: document, anchors: anchors)
        #expect(marked.sorted().map { items[$0] } == [.row(7), .row(10)])
        let expanded = DiffFolding.expanding(items, at: 0)
        #expect(DiffCommentAnchoring.markedItems(expanded, rows: document.unified, role: .unified, document: document, anchors: anchors).count == 3)
    }

    private func lines(_ count: Int, change: String = "new", prepended: [String] = []) -> DiffDocument {
        var lines = prepended.map { GitDiffLine(.added, $0) } + (1...count).map { GitDiffLine(.context, "line \($0)") }
        lines.insert(GitDiffLine(.added, change), at: prepended.count + count / 2)
        return DiffDocument(diff: GitFileDiff(oldPath: "f", newPath: "f", status: .modified, hunks: [
            GitDiffHunk(oldStart: 1, oldCount: count, newStart: 1, newCount: lines.count, lines: lines),
        ]))
    }

    @Test func aCommentFollowsItsLineWhenThereIsOnlyOneLikeIt() {
        let document = lines(40, prepended: ["x", "}", "}"])
        func moved(_ line: Int, _ text: String, side: ReviewComment.Side = .new, unique: Bool? = true) -> Int? {
            var made = comment("f", line, side: side, code: text, "why")
            made.lineIsUnique = unique
            return DiffCommentAnchoring.movedLine(of: made, in: document)
        }
        #expect(moved(38, "line 37") == 41)
        // Still there, rewritten, or one of several: the comment stays where it is.
        #expect(moved(1, "x") == nil)
        #expect(moved(38, "gone") == nil)
        #expect(moved(38, "}") == nil)
        #expect(moved(38, "") == nil)
        // The old side did not change.
        #expect(moved(37, "line 37", side: .old) == nil)
        // There were others like it, or nobody knows.
        #expect(moved(38, "line 37", unique: false) == nil)
        #expect(moved(38, "line 37", unique: nil) == nil)
    }

    @MainActor @Test func theStoreMovesTheCommentsOfTheFileItIsShown() {
        let store = ReviewCommentStore()
        let root = URL(filePath: "/repo")
        store.add(comment("f", 38, code: "line 37", "first"), in: root)
        store.add(comment("f", 39, code: "rewritten", "second"), in: root)
        store.add(comment("f", 38, staged: true, code: "line 37", "staged"), in: root)
        store.add(comment("g", 38, code: "line 37", "other"), in: root)
        store.follow(lines(40), path: "f", staged: false, in: root)
        store.follow(lines(40, prepended: ["x", "y", "z"]), path: "f", staged: false, in: root)
        #expect(store.comments(in: root).map { "\($0.path)\($0.line) \($0.body)" } == ["f38 staged", "f39 second", "f41 first", "g38 other"])
    }

    @MainActor @Test func aCommentDoesNotJumpToAnotherLineThatReadsTheSame() {
        func added(_ lines: String...) -> DiffDocument {
            DiffDocument(diff: GitFileDiff(oldPath: nil, newPath: "f", status: .added, hunks: [
                GitDiffHunk(oldStart: 0, oldCount: 0, newStart: 1, newCount: lines.count, lines: lines.map { GitDiffLine(.added, $0) }),
            ]))
        }
        let store = ReviewCommentStore()
        let root = URL(filePath: "/repo")
        store.add(comment("f", 2, code: "return nil", "throw here"), in: root)
        // Alone at first, then joined by another, then rewritten.
        for document in [
            added("a", "return nil", "b"),
            added("a", "return nil", "b", "c", "return nil"),
            added("a", "throw X", "b", "c", "return nil"),
            added("a", "throw X", "b", "return nil"),
        ] {
            store.follow(document, path: "f", staged: false, in: root)
            #expect(store.comments(in: root).map(\.line) == [2])
        }
    }

    @Test func aCommentedLineIsTakenOutOfItsFold() throws {
        let document = lines(40)
        let rows = document.unified
        let items = DiffFolding.items(for: rows)
        let commented = DiffCommentAnchoring.rows(showing: [DiffLineAnchor(side: .new, line: 8)], in: rows, unified: true, document: document)
        #expect(commented == [7])
        let unfolded = try #require(DiffFolding.unfolding(commented, in: items, rows: rows))
        #expect(unfolded.prefix(3) == [.fold(0..<7), .row(7), .fold(8..<17)])
        #expect(DiffFolding.unfolding(commented, in: unfolded, rows: rows) == nil)
    }
}
