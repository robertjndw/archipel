import AppKit

/// The text Find goes through in a diff: every line once, in the order of the rows. An unchanged line
/// is the same on both sides and counts as the new one. Folded lines are in it too.
struct DiffFindText {
    struct Line: Hashable {
        /// UTF-16 offset in `string`.
        var start: Int
        var length: Int
        var row: Int
        var isOld: Bool
    }

    let string: String
    let lines: [Line]

    init(rows: [DiffRow], document: DiffDocument) {
        var texts: [String] = []
        var lines: [Line] = []
        var offset = 0
        func append(_ text: String, row: Int, isOld: Bool) {
            let length = text.utf16.count
            texts.append(text)
            lines.append(Line(start: offset, length: length, row: row, isOld: isOld))
            offset += length + 1
        }
        for (index, row) in rows.enumerated() {
            if row.isChange, let old = row.old { append(document.old.lines[old], row: index, isOld: true) }
            if let new = row.new { append(document.new.lines[new], row: index, isOld: false) }
        }
        string = texts.joined(separator: "\n")
        self.lines = lines
    }

    /// Index of the line that holds an offset, its newline included.
    func line(containing offset: Int) -> Int? {
        guard !lines.isEmpty, offset >= 0 else { return nil }
        var low = 0
        var high = lines.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lines[mid].start <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The line a range starts in and its columns there. What someone types into a find field has no
    /// newline, so a range that leaves the line is cut off at its end.
    func place(of range: NSRange) -> (line: Line, columns: Range<Int>)? {
        guard let index = line(containing: range.location) else { return nil }
        let line = lines[index]
        let start = min(range.location - line.start, line.length)
        return (line, start..<max(start, min(start + range.length, line.length)))
    }

    /// Where a position in one of the panes is in `string`. On filler it is the next line.
    func offset(row: Int, isOld: Bool, column: Int) -> Int {
        let first = lines.partitioningIndex { $0.row >= row }
        guard first < lines.count else { return string.utf16.count }
        var line = lines[first]
        if line.row == row, line.isOld != isOld, first + 1 < lines.count, lines[first + 1].row == row { line = lines[first + 1] }
        return line.start + (line.row == row ? min(column, line.length) : 0)
    }
}

private extension Array {
    /// The first index whose element satisfies `predicate`, given that all after it do too.
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}

/// Runs the standard find bar over a diff, the one the file editor's text view has.
@MainActor
final class DiffFinder: NSObject, @preconcurrency NSTextFinderClient {
    private let finder = NSTextFinder()
    private unowned let container: DiffContainerView
    private var text: (value: DiffFindText, layout: DiffLayout)?
    private var observation: NSKeyValueObservation?

    init(container: DiffContainerView) {
        self.container = container
        super.init()
        finder.client = self
        finder.findBarContainer = container
        finder.isIncrementalSearchingEnabled = true
        // The diff draws the hits itself. Dimming would cover one content view, and there are two.
        finder.incrementalSearchingShouldDimContentView = false
        observation = finder.observe(\.incrementalMatchRanges) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.showMatches() }
        }
    }

    func perform(_ action: NSTextFinder.Action) {
        guard finder.validateAction(action) else { return NSSound.beep() }
        finder.performAction(action)
    }

    /// Before the lines change: what was found is counted in the old ones.
    func textWillChange() {
        guard text != nil else { return }
        finder.noteClientStringWillChange()
        text = nil
    }

    /// The mark on the current hit is a window of its own and has to be moved along.
    func linesMoved() {
        finder.findIndicatorNeedsUpdate = true
    }

    private func showMatches() {
        var matches: [DiffFindText.Line: [Range<Int>]] = [:]
        if let text = currentText {
            for range in finder.incrementalMatchRanges {
                if let place = text.place(of: range.rangeValue), !place.columns.isEmpty { matches[place.line, default: []].append(place.columns) }
            }
        }
        container.showFindMatches(matches)
    }

    private var currentText: DiffFindText? {
        guard let layout = container.layoutState else { return nil }
        if let text, text.layout === layout { return text.value }
        let value = DiffFindText(rows: layout.rows, document: layout.document)
        text = (value, layout)
        return value
    }

    // MARK: NSTextFinderClient

    nonisolated override var isSelectable: Bool { true }
    var allowsMultipleSelection: Bool { false }
    var isEditable: Bool { false }
    var string: String { currentText?.string ?? "" }

    var firstSelectedRange: NSRange {
        guard let text = currentText else { return NSRange(location: 0, length: 0) }
        if let (range, isOld) = container.selectionForFind {
            let start = text.offset(row: range.start.row, isOld: isOld, column: range.start.column)
            let end = text.offset(row: range.end.row, isOld: isOld, column: range.end.column)
            return NSRange(location: start, length: max(0, end - start))
        }
        // Without a selection the search starts where the reader is.
        return NSRange(location: text.offset(row: container.visibleRows.lowerBound, isOld: false, column: 0), length: 0)
    }

    var selectedRanges: [NSValue] {
        get { [NSValue(range: firstSelectedRange)] }
        set {
            guard let range = newValue.first?.rangeValue, let place = currentText?.place(of: range) else { return }
            container.select(row: place.line.row, isOld: place.line.isOld, columns: place.columns)
        }
    }

    func scrollRangeToVisible(_ range: NSRange) {
        guard let place = currentText?.place(of: range) else { return }
        container.scrollToVisible(row: place.line.row, isOld: place.line.isOld, columns: place.columns)
    }

    var visibleCharacterRanges: [NSValue] {
        guard let text = currentText else { return [] }
        let rows = container.visibleRows
        let start = text.offset(row: rows.lowerBound, isOld: true, column: 0)
        let end = text.offset(row: rows.upperBound, isOld: true, column: 0)
        return [NSValue(range: NSRange(location: start, length: max(0, end - start)))]
    }

    func contentView(at index: Int, effectiveCharacterRange outRange: NSRangePointer) -> NSView {
        guard let text = currentText, let index = text.line(containing: index) else { return container }
        let line = text.lines[index]
        outRange.pointee = NSRange(location: line.start, length: line.length + (index + 1 < text.lines.count ? 1 : 0))
        return container.pane(showingOld: line.isOld) ?? container
    }

    func rects(forCharacterRange range: NSRange) -> [NSValue]? {
        guard let place = currentText?.place(of: range), let pane = container.pane(showingOld: place.line.isOld) else { return nil }
        let rects = pane.places(row: place.line.row, columns: place.columns).map { NSValue(rect: $0.rect) }
        return rects.isEmpty ? nil : rects
    }

    /// The text inside the find indicator, which is yellow in dark mode as well.
    func drawCharacters(in range: NSRange, forContentView view: NSView) {
        guard let text = currentText, let place = text.place(of: range), let pane = view as? DiffPaneView,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        var attributes = DiffLineRenderer.baseAttributes(pane.metrics)
        attributes[NSAttributedString.Key(kCTForegroundColorAttributeName as String)] = NSColor.black.cgColor
        for (rect, columns) in pane.places(row: place.line.row, columns: place.columns) {
            let characters = NSAttributedString(
                string: (text.string as NSString).substring(with: NSRange(location: place.line.start + columns.lowerBound, length: columns.count)), attributes: attributes
            )
            DiffPaneView.draw(CTLineCreateWithAttributedString(characters), x: rect.minX, in: rect, context: context)
        }
    }
}
