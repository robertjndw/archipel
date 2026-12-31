import AppKit
import Synchronization
import Testing
import TestSupport
@testable import EditorUI

@MainActor
struct CodeTextViewTests {
    private func buffer(_ text: String) -> TextBuffer {
        TextBuffer.previewSample(url: URL(filePath: "/tmp/sample.swift"), text: text)
    }

    /// Types the way a key press does: through the text view, which records its own undo step.
    private func type(_ text: String, in view: CodeScrollView) {
        view.textView.insertText(text, replacementRange: view.textView.selectedRange())
    }

    /// AppKit closes an undo group at the end of each event, which a test has none of.
    private func keyPress(_ buffer: TextBuffer, _ action: () -> Void) {
        buffer.undoManager.groupsByEvent = false
        buffer.undoManager.beginUndoGrouping()
        action()
        buffer.undoManager.endUndoGrouping()
    }

    @Test func undoSurvivesTheViewBeingReplaced() {
        let buffer = buffer("let a = 1\n")
        autoreleasepool {
            let first = CodeScrollView(buffer: buffer)
            first.textView.setSelectedRange(NSRange(location: 9, length: 0))
            type("2", in: first)
            // A tab switch or a Source/Preview toggle: SwiftUI drops the view and later makes a new one.
            first.detach()
        }
        #expect(buffer.text == "let a = 12\n")
        let second = CodeScrollView(buffer: buffer)
        #expect(buffer.undoManager.canUndo)
        buffer.undoManager.undo()
        #expect(buffer.text == "let a = 1\n")
        buffer.undoManager.redo()
        #expect(buffer.text == "let a = 12\n")

        // The new view records undo steps of its own that undo just as well.
        second.textView.setSelectedRange(NSRange(location: 0, length: 0))
        type("// ", in: second)
        buffer.undoManager.undo()
        #expect(buffer.text == "let a = 12\n")
        second.detach()
    }

    @Test func tabIndentsEverySelectedLineAsOneUndoStep() {
        let buffer = buffer("func a() {\n    one()\n\n    two()\n}\n")
        #expect(buffer.indentation == .spaces(4))
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        // From the start of "one()" to the end of "two()", plus its newline.
        view.textView.setSelectedRange(NSRange(location: 11, length: 21))
        keyPress(buffer) { view.textView.insertTab(nil) }
        // The blank line between them gets no trailing whitespace.
        #expect(buffer.text == "func a() {\n        one()\n\n        two()\n}\n")
        #expect(view.textView.selectedRange() == NSRange(location: 11, length: 28))

        keyPress(buffer) { view.textView.insertBacktab(nil) }
        keyPress(buffer) { view.textView.insertBacktab(nil) }
        #expect(buffer.text == "func a() {\none()\n\ntwo()\n}\n")

        buffer.undoManager.undo()
        #expect(buffer.text == "func a() {\n    one()\n\n    two()\n}\n")
        buffer.undoManager.undo()
        #expect(buffer.text == "func a() {\n        one()\n\n        two()\n}\n")
        buffer.undoManager.undo()
        #expect(buffer.text == "func a() {\n    one()\n\n    two()\n}\n")
    }

    @Test func tabWithinOneLineInsertsOneStep() {
        let buffer = buffer("a\tb\n\tc\n")
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        // A selection inside one line is replaced by the step, like typing; the line is not indented.
        view.textView.setSelectedRange(NSRange(location: 2, length: 1))
        keyPress(buffer) { view.textView.insertTab(nil) }
        #expect(buffer.text == "a\t\t\n\tc\n")
        #expect(view.textView.selectedRange() == NSRange(location: 3, length: 0))
        // One undo step takes back the step and brings back what it replaced.
        buffer.undoManager.undo()
        #expect(buffer.text == "a\tb\n\tc\n")

        view.textView.setSelectedRange(NSRange(location: 0, length: 0))
        keyPress(buffer) { view.textView.insertTab(nil) }
        #expect(buffer.text == "\ta\tb\n\tc\n")
    }

    @Test func tabWithOnlyTheNewlineSelectedKeepsItSelected() {
        let buffer = buffer("foo\nbar\n")
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.textView.setSelectedRange(NSRange(location: 3, length: 1))
        keyPress(buffer) { view.textView.insertTab(nil) }
        #expect(buffer.text == "\tfoo\nbar\n")
        #expect(view.textView.selectedRange() == NSRange(location: 4, length: 1))

        keyPress(buffer) { view.textView.insertBacktab(nil) }
        #expect(buffer.text == "foo\nbar\n")
        #expect(view.textView.selectedRange() == NSRange(location: 3, length: 1))
    }

    @Test func shiftTabOutdentsTheCaretLineAndKeepsTheCaretOnItsCharacter() {
        let buffer = buffer("if x {\n\t\ty()\n}\n")
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.textView.setSelectedRange(NSRange(location: 10, length: 0))
        view.textView.insertBacktab(nil)
        #expect(buffer.text == "if x {\n\ty()\n}\n")
        #expect(view.textView.selectedRange() == NSRange(location: 9, length: 0))
        // Nothing left to take away is not an edit.
        view.textView.setSelectedRange(NSRange(location: 0, length: 0))
        view.textView.insertBacktab(nil)
        #expect(buffer.text == "if x {\n\ty()\n}\n")
    }

    @Test func returnCarriesTheIndentationOfTheLine() {
        let buffer = buffer("    let a = 1\n")
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.textView.setSelectedRange(NSRange(location: 13, length: 0))
        view.textView.insertNewline(nil)
        #expect(buffer.text == "    let a = 1\n    \n")
        #expect(view.textView.selectedRange() == NSRange(location: 18, length: 0))
        buffer.undoManager.undo()
        #expect(buffer.text == "    let a = 1\n")

        // Splitting inside the indentation only carries what is before the caret.
        view.textView.setSelectedRange(NSRange(location: 2, length: 0))
        view.textView.insertNewline(nil)
        #expect(buffer.text == "  \n    let a = 1\n")
    }

    @Test func savingIntoAConflictIsRefused() {
        let buffer = TextBuffer.previewSample(url: URL(filePath: "/tmp/sample.swift"), text: "a\n", edit: "b", conflict: .changed)
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.textView.saveDocument(nil)
        #expect(buffer.refusedSaveCount == 1)
        #expect(buffer.isDirty)
    }

    private func colour(at index: Int, in view: CodeScrollView) -> NSColor? {
        view.textView.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
    }

    @Test func onlyTheTextAroundTheViewportIsColouredUntilItScrollsThere() async throws {
        let line = "let a = 1\n"
        let buffer = buffer(String(repeating: line, count: 4_000))
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()
        try await waitUntil("the text is coloured", timeout: .seconds(120)) { colour(at: 0, in: view) != nil }
        #expect(colour(at: 0, in: view) == EditorTheme.color(for: .keyword))
        let far = 3_000 * line.utf16.count
        #expect(colour(at: far, in: view) == nil)

        view.textView.scrollRangeToVisible(NSRange(location: far, length: 0))
        try await waitUntil("the text further down is coloured", timeout: .seconds(120)) { colour(at: far, in: view) != nil }
        #expect(colour(at: far, in: view) == EditorTheme.color(for: .keyword))
        #expect(colour(at: 0, in: view) != nil)
    }

    @Test func zoomingRestylesTheTextAndKeepsTheLineAtTheTop() throws {
        let line = "let a = 1\n"
        let buffer = buffer(String(repeating: line, count: 400))
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()
        let layout = try #require(view.textView.layoutManager)
        layout.ensureLayout(for: view.textView.textContainer!)
        view.textView.scroll(NSPoint(x: 0, y: 100 * EditorMetrics.actualSize.lineHeight))
        func top() -> Int {
            let y = view.contentView.documentVisibleRect.minY - view.textView.textContainerOrigin.y + 1
            return layout.characterIndex(for: NSPoint(x: 0, y: y), in: view.textView.textContainer!, fractionOfDistanceBetweenInsertionPoints: nil) / line.utf16.count
        }
        let before = top()
        #expect(before > 90)

        let large = EditorMetrics.at(1.5)
        view.use(large)
        #expect(abs(top() - before) <= 1)
        #expect(buffer.textStorage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == large.font)
        #expect(!buffer.isDirty && !buffer.undoManager.canUndo)

        // What an undo brings back is drawn at the size of now.
        view.textView.setSelectedRange(NSRange(location: 0, length: 3))
        keyPress(buffer) { view.textView.insertText("", replacementRange: NSRange(location: 0, length: 3)) }
        view.use(.actualSize)
        buffer.undoManager.undo()
        #expect(buffer.text.hasPrefix("let a"))
        #expect(buffer.textStorage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont == EditorMetrics.actualSize.font)
    }

    @Test(arguments: [("PLAN.md", true), ("notes.txt", true), ("main.swift", false)])
    func onlyProseIsWrapped(name: String, wraps: Bool) {
        let buffer = TextBuffer.previewSample(url: URL(filePath: "/tmp/\(name)"), text: String(repeating: "word ", count: 400) + "\nend")
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()
        let layout = view.textView.layoutManager!
        layout.ensureLayout(for: view.textView.textContainer!)
        #expect((view.textView.frame.maxX <= view.contentView.bounds.maxX) == wraps)
    }

    @Test func wrappingCanBeSwitchedWithoutLosingThePlace() throws {
        let lines = (1...300).map { $0 == 3 ? String(repeating: "word ", count: 400) : "line \($0)" }
        let buffer = TextBuffer.previewSample(url: URL(filePath: "/tmp/main.swift"), text: lines.joined(separator: "\n"))
        let view = CodeScrollView(buffer: buffer)
        defer { view.detach() }
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()
        let layout = try #require(view.textView.layoutManager)
        let container = try #require(view.textView.textContainer)
        func topLine() -> Int {
            let y = view.contentView.documentVisibleRect.minY - view.textView.textContainerOrigin.y
            return LineIndex(buffer.text).line(containing: layout.characterIndex(for: NSPoint(x: 0, y: y + 1), in: container, fractionOfDistanceBetweenInsertionPoints: nil))
        }
        layout.ensureLayout(for: container)
        view.textView.scroll(NSPoint(x: view.contentView.bounds.minX, y: 100 * EditorMetrics.actualSize.lineHeight + view.textView.textContainerOrigin.y))
        #expect(topLine() == 100)

        view.wrapsLines = true
        layout.ensureLayout(for: container)
        #expect(view.textView.frame.maxX <= view.contentView.bounds.maxX)
        #expect(!view.hasHorizontalScroller)
        #expect(topLine() == 100)

        view.wrapsLines = false
        layout.ensureLayout(for: container)
        #expect(view.textView.frame.maxX > view.contentView.bounds.maxX)
        #expect(topLine() == 100)
    }

    /// Replaces highlight.js: marks the whole text as a keyword and records what it was asked for.
    private final class Passes: Sendable {
        private let asked = Mutex<[String]>([])
        private let fails = Mutex(false)
        var texts: [String] { asked.withLock { $0 } }

        func fail(_ fails: Bool) { self.fails.withLock { $0 = fails } }

        var findRuns: SyntaxHighlighter.FindRuns {
            { text, _ in
                let fails = self.fails.withLock { $0 }
                // Must come last: the test continues as soon as it sees this and lets the next pass succeed.
                self.asked.withLock { $0.append(text) }
                if fails { return nil }
                return [HighlightRun(location: 0, length: text.utf16.count, scope: .keyword)]
            }
        }
    }

    private func sizedView(_ buffer: TextBuffer, _ passes: Passes) -> CodeScrollView {
        let view = CodeScrollView(buffer: buffer, findRuns: passes.findRuns)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        view.layoutSubtreeIfNeeded()
        return view
    }

    @Test func unchangedTextIsNotHighlightedAgain() async throws {
        let buffer = buffer("let a = 1\n")
        let passes = Passes()
        let first = sizedView(buffer, passes)
        try await waitUntil("the text is coloured", timeout: .seconds(120)) { colour(at: 0, in: first) != nil }
        first.detach()

        // Zooming changes the attributes but not the text.
        buffer.use(.at(1.5))
        let second = sizedView(buffer, passes)
        defer { second.detach() }
        try await waitUntil("the new view is coloured", timeout: .seconds(120)) { colour(at: 0, in: second) != nil }
        #expect(colour(at: 0, in: second) == EditorTheme.color(for: .keyword))
        #expect(passes.texts == ["let a = 1\n"])
    }

    @Test func everyEditIsHighlighted() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "CodeTextViewTests-\(UUID().uuidString).swift")
        try Data("let a = 1\n".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let buffer = TextBuffer(url: url) { _ in }
        await buffer.reload()
        let passes = Passes()
        let view = sizedView(buffer, passes)
        defer { view.detach() }
        func settle(_ text: String) async throws {
            #expect(buffer.text == text)
            try await waitUntil("\(text) is highlighted", timeout: .seconds(120)) { buffer.highlightRuns != nil }
            #expect(buffer.highlightRuns == [HighlightRun(location: 0, length: text.utf16.count, scope: .keyword)])
            #expect(passes.texts.last == text)
        }
        try await settle("let a = 1\n")

        view.textView.setSelectedRange(NSRange(location: 9, length: 0))
        keyPress(buffer) { type("2", in: view) }
        #expect(buffer.highlightRuns == nil)
        try await settle("let a = 12\n")

        buffer.undoManager.undo()
        #expect(buffer.highlightRuns == nil)
        try await settle("let a = 1\n")

        // Same length as before, so only the version differs.
        try Data("let b = 1\n".utf8).write(to: url)
        await buffer.reload()
        #expect(buffer.highlightRuns == nil)
        try await settle("let b = 1\n")
        #expect(passes.texts.count == 4)
    }

    @Test func editsWithoutAViewAreHighlightedByTheNextOne() async throws {
        let buffer = buffer("let a = 1\n")
        let passes = Passes()
        let first = sizedView(buffer, passes)
        try await waitUntil("the text is highlighted", timeout: .seconds(120)) { buffer.highlightRuns != nil }
        first.detach()
        buffer.textStorage.replaceCharacters(in: NSRange(location: 4, length: 1), with: "b")

        let second = sizedView(buffer, passes)
        defer { second.detach() }
        try await waitUntil("the new text is coloured", timeout: .seconds(120)) { colour(at: 0, in: second) != nil }
        #expect(passes.texts == ["let a = 1\n", "let b = 1\n"])
    }

    @Test func outdatedRunsAreDropped() {
        let buffer = buffer("let a = 1\n")
        let runs = [HighlightRun(location: 0, length: 3, scope: .keyword)]
        let version = buffer.textVersion
        buffer.textStorage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "s")
        buffer.keep(runs, for: version)
        #expect(buffer.highlightRuns == nil)
        buffer.keep(runs, for: buffer.textVersion)
        #expect(buffer.highlightRuns == runs)
    }

    @Test func aFailedPassIsRetriedByTheNextView() async throws {
        let buffer = buffer("let a = 1\n")
        let passes = Passes()
        passes.fail(true)
        let first = sizedView(buffer, passes)
        try await waitUntil("the text was looked at", timeout: .seconds(120)) { passes.texts.count == 1 }
        first.detach()
        passes.fail(false)
        let second = sizedView(buffer, passes)
        defer { second.detach() }
        try await waitUntil("the text is coloured", timeout: .seconds(120)) { colour(at: 0, in: second) != nil }
        #expect(passes.texts.count == 2)
    }
}
