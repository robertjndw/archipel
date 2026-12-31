import AppKit
import CoreText
import SwiftUI
import UISupport

enum DiffPaneRole {
    case old, new, unified
}

/// What the panes and gutters of one diff draw from. Shared by reference so expanding a fold or
/// receiving highlights updates both sides at once.
@MainActor
final class DiffLayout {
    let document: DiffDocument
    let metrics: EditorMetrics
    let rows: [DiffRow]
    var items: [DiffDisplayItem] {
        didSet { tops = nil }
    }
    var oldRuns: [HighlightRun] = []
    var newRuns: [HighlightRun] = []
    let oldOffsets: [Int]
    let newOffsets: [Int]
    let oldWidth: CGFloat
    let newWidth: CGFloat
    let hunks: [DiffHunk]
    /// Row index to hunk index, for the row that carries a hunk's drag handle.
    let hunkLeadRows: [Int: Int]
    /// Nil while lines don't wrap. Every row is one line tall then.
    private var wrapping: DiffWrapping?
    private var columns: DiffColumns?
    /// The line each item starts at, and where the last one ends. Only filled while lines wrap.
    private var tops: [Int]?

    /// `unfolded` are unchanged lines to keep out of folds, carried over from the previous version.
    init(
        document: DiffDocument, unified: Bool, showsAllLines: Bool, unfolded: Set<DiffUnchangedLine> = [], metrics: EditorMetrics = .actualSize
    ) {
        self.document = document
        self.metrics = metrics
        let rows = unified ? document.unified : document.sideBySide
        self.rows = rows
        items = showsAllLines ? DiffFolding.allRows(rows)
            : DiffFolding.items(for: rows, keeping: DiffFolding.rows(showing: unfolded, in: rows, document: document))
        oldOffsets = document.old.lineOffsets()
        newOffsets = document.new.lineOffsets()
        oldWidth = DiffLineRenderer.width(of: document.old.lines, metrics: metrics)
        newWidth = DiffLineRenderer.width(of: document.new.lines, metrics: metrics)
        hunks = DiffHunks.hunks(in: document)
        hunkLeadRows = DiffHunks.leadRows(of: hunks, in: rows)
    }

    func side(_ isOld: Bool) -> (side: DiffSide, offsets: [Int], runs: [HighlightRun]) {
        isOld ? (document.old, oldOffsets, oldRuns) : (document.new, newOffsets, newRuns)
    }

    // MARK: Where the items are

    var wrapsLines: Bool { wrapping != nil }

    /// Wraps the lines at `widths`, or not at all when nil. Returns whether that changed anything.
    func wrap(at widths: DiffWrapping.Widths?) -> Bool {
        guard widths != wrapping?.widths else { return false }
        tops = nil
        guard let widths else {
            wrapping = nil
            return true
        }
        let columns = columns ?? DiffColumns(document)
        self.columns = columns
        wrapping = DiffWrapping(widths: widths, document: document, columns: columns, metrics: metrics)
        return true
    }

    /// How many lines tall an item is. The longer side of a row counts, so that both panes stay level.
    func lineCount(ofItem index: Int) -> Int {
        guard let wrapping, case .row(let row) = items[index] else { return 1 }
        // Works for inline too: a changed row has one side there, and an unchanged one is the same on both.
        let old = rows[row].old.flatMap { wrapping.breaks(ofLine: $0, isOld: true)?.count } ?? 1
        let new = rows[row].new.flatMap { wrapping.breaks(ofLine: $0, isOld: false)?.count } ?? 1
        return max(old, new)
    }

    private var lineTops: [Int] {
        if let tops { return tops }
        var tops = [0]
        tops.reserveCapacity(items.count + 1)
        for index in items.indices { tops.append(tops[index] + lineCount(ofItem: index)) }
        self.tops = tops
        return tops
    }

    /// Also for an item past the last one.
    func top(ofItem index: Int) -> CGFloat {
        guard wrapping != nil else { return CGFloat(index) * metrics.lineHeight }
        let tops = lineTops
        guard index < tops.count else { return CGFloat(tops[tops.count - 1] + index - tops.count + 1) * metrics.lineHeight }
        return CGFloat(tops[max(0, index)]) * metrics.lineHeight
    }

    func height(ofItem index: Int) -> CGFloat { top(ofItem: index + 1) - top(ofItem: index) }

    /// Negative above the first item, and past the end below the last.
    func item(at y: CGFloat) -> Int {
        let line = Int((y / metrics.lineHeight).rounded(.down))
        guard wrapping != nil, line >= 0 else { return line }
        let tops = lineTops
        guard line < tops[tops.count - 1] else { return items.count + line - tops[tops.count - 1] }
        var low = 0
        var high = items.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if tops[middle] <= line { low = middle } else { high = middle - 1 }
        }
        return low
    }

    /// A line as it is drawn, with its colours.
    func parts(ofLine index: Int, isOld: Bool) -> [DiffLinePart] {
        let (side, offsets, runs) = side(isOld)
        return DiffLineRenderer.parts(
            of: side.lines[index], lineStart: offsets[index], runs: runs, breaks: wrapping?.breaks(ofLine: index, isOld: isOld), metrics: metrics
        )
    }

    /// The line a pane shows for a row, and whether it comes from the old side.
    func line(for row: DiffRow, role: DiffPaneRole) -> (index: Int, isOld: Bool)? {
        switch role {
        case .old: row.old.map { ($0, true) }
        case .new: row.new.map { ($0, false) }
        case .unified: row.kind == .removed ? row.old.map { ($0, true) } : row.new.map { ($0, false) }
        }
    }
}

@MainActor
enum DiffLineRenderer {
    /// Drawing a minified 100k-character line costs more than it is worth; the rest is elided.
    static let maximumDrawnLength = 2_000
    static let textInset: CGFloat = 8

    static func ctLine(_ text: String, lineStart: Int, runs: [HighlightRun], metrics: EditorMetrics) -> CTLine {
        CTLineCreateWithAttributedString(attributed(text, lineStart: lineStart, runs: runs, metrics: metrics))
    }

    /// `breaks` are the lines it wraps to, nil for a line drawn as one.
    static func parts(of text: String, lineStart: Int, runs: [HighlightRun], breaks: [Range<Int>]?, metrics: EditorMetrics) -> [DiffLinePart] {
        let string = attributed(text, lineStart: lineStart, runs: runs, metrics: metrics)
        guard let breaks, breaks.count > 1 else {
            return [DiffLinePart(line: CTLineCreateWithAttributedString(string), range: 0..<string.length, isLast: true)]
        }
        let typesetter = CTTypesetterCreateWithAttributedString(string)
        return breaks.map { range in
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: range.lowerBound, length: range.count))
            return DiffLinePart(line: line, range: range, isLast: range.upperBound == string.length)
        }
    }

    /// The text to draw, and its length without the ellipsis.
    static func drawn(_ text: String) -> (text: String, length: Int) {
        guard text.utf16.count > maximumDrawnLength else { return (text, text.utf16.count) }
        var end = text.utf16.index(text.utf16.startIndex, offsetBy: maximumDrawnLength)
        end = end.samePosition(in: text.unicodeScalars) ?? text.unicodeScalars.index(before: end)
        let start = String(text[..<end])
        return (start + "\u{2026}", start.utf16.count)
    }

    private static func attributed(_ text: String, lineStart: Int, runs: [HighlightRun], metrics: EditorMetrics) -> NSAttributedString {
        let (display, length) = drawn(text)
        let string = NSMutableAttributedString(string: display, attributes: baseAttributes(metrics))
        let colorKey = NSAttributedString.Key(kCTForegroundColorAttributeName as String)

        var index = firstRun(endingAfter: lineStart, in: runs)
        while index < runs.count {
            let run = runs[index]
            let start = max(run.location, lineStart) - lineStart
            if start >= length { break }
            let end = min(run.location + run.length - lineStart, length)
            if end > start {
                string.addAttribute(colorKey, value: EditorTheme.color(for: run.scope).cgColor, range: NSRange(location: start, length: end - start))
            }
            index += 1
        }
        return string
    }

    static func baseAttributes(_ metrics: EditorMetrics) -> [NSAttributedString.Key: Any] {
        [
            .font: metrics.font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.textColor.cgColor,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle(metrics),
        ]
    }

    /// CoreText's own paragraph style, since it does not read NSParagraphStyle's tab interval.
    private static func paragraphStyle(_ metrics: EditorMetrics) -> CTParagraphStyle {
        if let shared = paragraphStyles[metrics.zoom] { return shared }
        var interval = metrics.characterWidth * CGFloat(EditorTheme.tabWidth)
        let stops = [CTTextTab]() as CFArray
        let style = withUnsafeBytes(of: &interval) { intervalBytes in
            withUnsafeBytes(of: stops) { stopsBytes in
                let settings = [
                    CTParagraphStyleSetting(spec: .defaultTabInterval, valueSize: intervalBytes.count, value: intervalBytes.baseAddress!),
                    CTParagraphStyleSetting(spec: .tabStops, valueSize: stopsBytes.count, value: stopsBytes.baseAddress!),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
        paragraphStyles[metrics.zoom] = style
        return style
    }

    private static var paragraphStyles: [CGFloat: CTParagraphStyle] = [:]

    static func firstRun(endingAfter offset: Int, in runs: [HighlightRun]) -> Int {
        var low = 0
        var high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].location + runs[mid].length <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Widest line, estimated from character counts and then measured exactly for the longest few,
    /// which catches wide characters without laying out every line.
    static func width(of lines: [String], metrics: EditorMetrics) -> CGFloat {
        // Kept sorted widest first and capped, so a whole-file diff costs one pass instead of a sort.
        let measured = 12
        var longest: [(width: CGFloat, index: Int)] = []
        longest.reserveCapacity(measured + 1)
        for (index, line) in lines.enumerated() {
            var columns = 0
            for unit in line.utf16 { columns += unit == 9 ? EditorTheme.tabWidth : 1 }
            let width = CGFloat(min(columns, maximumDrawnLength + 1)) * metrics.characterWidth
            guard longest.count < measured || width > longest[measured - 1].width else { continue }
            let position = longest.firstIndex { $0.width < width } ?? longest.count
            longest.insert((width, index), at: position)
            if longest.count > measured { longest.removeLast() }
        }
        var widest = longest.first?.width ?? 0
        for candidate in longest {
            let line = ctLine(lines[candidate.index], lineStart: 0, runs: [], metrics: metrics)
            widest = max(widest, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        }
        return (widest + textInset * 2 + 40).rounded(.up)
    }
}

/// A flash over one row that fades by itself, in the color of the find indicator the code editor shows
/// for the same kind of jump. A view of its own, so the pane is not drawn again for every frame. It
/// scrolls with the rows and is invisible once the fade is over.
@MainActor
final class DiffLandingCue: NSView {
    private static let key = "landing"

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        alphaValue = 0
        autoresizingMask = .width
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Clicks are for the text under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func play() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.findHighlightColor.cgColor
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        // Not opaque, as the text is drawn under it.
        fade.fromValue = 0.5
        fade.toValue = 0
        fade.duration = 0.6
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(fade, forKey: Self.key)
    }

    func stop() {
        layer?.removeAnimation(forKey: Self.key)
    }
}

/// One column of diff text. Virtualized by drawing only the rows inside the dirty rect. `DiffLayout` finds
/// them with a division while every row is one line tall, and with a search while lines wrap.
@MainActor
final class DiffPaneView: NSView {
    let role: DiffPaneRole
    var layoutState: DiffLayout? {
        didSet {
            needsDisplay = true
            if oldValue !== layoutState {
                landingCue?.stop()
                // The rows a selection points at belong to the layout it was made in. While an agent
                // writes to the file a new layout arrives every few seconds, so a selection whose
                // lines are still there is carried over rather than lost each time.
                if let selection {
                    self.selection = oldValue.flatMap { old in layoutState.flatMap { DiffPaneText.carry(selection, from: old, to: $0, role: role) } }
                }
                accessibleText = nil
                NSAccessibility.post(element: self, notification: .valueChanged)
            }
        }
    }
    var onExpandFold: ((Int) -> Void)?
    /// The display item under the mouse, or nil when it leaves; drives the gutter's add button.
    var onHover: ((Int?) -> Void)?

    /// Where a selection began and where it now ends; the two are in either order.
    private var selection: (anchor: DiffTextPosition, head: DiffTextPosition)? {
        didSet {
            needsDisplay = true
            NSAccessibility.post(element: self, notification: .selectedTextChanged)
        }
    }
    private var isSelecting = false
    struct FindLine: Hashable {
        var row: Int
        var isOld: Bool
    }
    /// What the find bar found, by the line it is in.
    var findMatches: [FindLine: [Range<Int>]] = [:] {
        didSet { if findMatches != oldValue { needsDisplay = true } }
    }
    private(set) var landingCue: DiffLandingCue?
    /// Built when VoiceOver first asks, for the layout and folds of that moment.
    private var accessibleText: (text: DiffAccessibleText, items: Int)?

    init(role: DiffPaneRole) {
        self.role = role
        super.init(frame: .zero)
        // AppKit no longer clips views by default, and a ruler's dirty rect can reach into the text beside it.
        clipsToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    var metrics: EditorMetrics { layoutState?.metrics ?? .actualSize }

    var contentWidth: CGFloat {
        guard let layoutState else { return 0 }
        switch role {
        case .old: return layoutState.oldWidth
        case .new: return layoutState.newWidth
        case .unified: return max(layoutState.oldWidth, layoutState.newWidth)
        }
    }

    func updateSize() {
        guard let clip = superview as? NSClipView else { return }
        let size = NSSize(
            width: layoutState?.wrapsLines == true ? clip.bounds.width : max(contentWidth, clip.bounds.width),
            height: max((layoutState.map { $0.top(ofItem: $0.items.count) } ?? 0) + metrics.lineHeight, clip.bounds.height)
        )
        if frame.size != size { setFrameSize(size) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let layoutState else {
            super.mouseDown(with: event)
            return
        }
        let index = layoutState.item(at: point.y)
        if layoutState.items.indices.contains(index), case .fold = layoutState.items[index], !event.modifierFlags.contains(.shift) {
            onExpandFold?(index)
            return
        }
        window?.makeFirstResponder(self)
        // No rows means no position to put a selection at; the word and line paths below would
        // index a row that is not there.
        guard !layoutState.rows.isEmpty else { return }
        let position = textPosition(at: point, in: layoutState)
        isSelecting = true
        if event.modifierFlags.contains(.shift), let selection {
            self.selection = (selection.anchor, position)
            return
        }
        switch event.clickCount {
        case 2:
            let line = DiffPaneText.line(of: position.row, in: layoutState, role: role) ?? ""
            let word = DiffPaneText.word(in: line, at: position.column)
            selection = (DiffTextPosition(row: position.row, column: word.lowerBound), DiffTextPosition(row: position.row, column: word.upperBound))
        case 3...:
            selectLine(position.row, in: layoutState)
        default:
            selection = (position, position)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard isSelecting, let layoutState, !layoutState.rows.isEmpty, let selection else { return }
        let position = textPosition(at: convert(event.locationInWindow, from: nil), in: layoutState)
        if position != selection.head { self.selection = (selection.anchor, position) }
        autoscroll(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        isSelecting = false
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    /// The row and column under a point. Above or below the text it is the start or the end; on a
    /// fold, the first line it hides.
    func textPosition(at point: NSPoint, in layout: DiffLayout) -> DiffTextPosition {
        let item = layout.item(at: point.y)
        guard item >= 0, !layout.items.isEmpty else { return DiffTextPosition(row: 0, column: 0) }
        guard item < layout.items.count else {
            return DiffPaneText.end(of: layout, role: role) ?? DiffTextPosition(row: 0, column: 0)
        }
        switch layout.items[item] {
        case .fold(let range):
            return DiffTextPosition(row: range.lowerBound, column: 0)
        case .row(let rowIndex):
            guard let (lineIndex, isOld) = layout.line(for: layout.rows[rowIndex], role: role) else { return DiffTextPosition(row: rowIndex, column: 0) }
            let length = layout.side(isOld).side.lines[lineIndex].utf16.count
            let parts = layout.parts(ofLine: lineIndex, isOld: isOld)
            let part = parts[min(parts.count - 1, max(0, Int((point.y - layout.top(ofItem: item)) / metrics.lineHeight)))]
            let index = CTLineGetStringIndexForPosition(part.line, CGPoint(x: point.x - DiffLineRenderer.textInset, y: 0))
            // Past the elided end of a long line means all of it.
            let column = index == kCFNotFound || index >= DiffLineRenderer.maximumDrawnLength ? length : min(max(0, index), length)
            return DiffTextPosition(row: rowIndex, column: column)
        }
    }

    private func selectLine(_ row: Int, in layout: DiffLayout) {
        let end = row + 1 < layout.rows.count
            ? DiffTextPosition(row: row + 1, column: 0)
            : DiffTextPosition(row: row, column: DiffPaneText.line(of: row, in: layout, role: role)?.utf16.count ?? 0)
        selection = (DiffTextPosition(row: row, column: 0), end)
    }

    /// Nil columns select the whole line.
    func select(row: Int, columns: Range<Int>?) {
        guard let layoutState, layoutState.rows.indices.contains(row) else { return }
        guard let columns else { return selectLine(row, in: layoutState) }
        selection = (DiffTextPosition(row: row, column: columns.lowerBound), DiffTextPosition(row: row, column: columns.upperBound))
    }

    /// Points out the row a review comment led to. The selection there is grey until the pane has the
    /// keyboard, which is easy to miss between added and removed lines.
    func markLanding(on row: Int) {
        guard let layoutState, let item = layoutState.items.firstIndex(of: .row(row)) else { return }
        let cue = landingCue ?? DiffLandingCue()
        if landingCue == nil {
            landingCue = cue
            addSubview(cue)
        }
        cue.frame = NSRect(x: 0, y: layoutState.top(ofItem: item), width: bounds.width, height: layoutState.height(ofItem: item))
        cue.play()
    }

    func clearSelection() {
        if selection != nil { selection = nil }
    }

    /// Where columns of a row are drawn, one place per wrapped line. Empty while a fold hides the row.
    func places(row: Int, columns: Range<Int>) -> [(rect: NSRect, columns: Range<Int>)] {
        guard let layoutState, let item = layoutState.items.firstIndex(of: .row(row)),
              let (lineIndex, isOld) = layoutState.line(for: layoutState.rows[row], role: role)
        else { return [] }
        let top = layoutState.top(ofItem: item)
        let height = metrics.lineHeight
        return layoutState.parts(ofLine: lineIndex, isOld: isOld).enumerated().compactMap { index, part in
            guard let span = part.span(of: columns) else { return nil }
            let rect = NSRect(
                x: DiffLineRenderer.textInset + span.lowerBound, y: top + CGFloat(index) * height, width: span.upperBound - span.lowerBound, height: height
            )
            let shown = max(columns.lowerBound, part.range.lowerBound)..<(part.isLast ? columns.upperBound : min(columns.upperBound, part.range.upperBound))
            return (rect, shown)
        }
    }

    /// Start and end in order, or nil when nothing is selected.
    var selectedRange: (start: DiffTextPosition, end: DiffTextPosition)? {
        guard let selection, selection.anchor != selection.head else { return nil }
        return (min(selection.anchor, selection.head), max(selection.anchor, selection.head))
    }

    var selectedText: String {
        guard let layoutState, let range = selectedRange else { return "" }
        return DiffPaneText.text(from: range.start, to: range.end, in: layoutState, role: role)
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        // The selection turns from grey to the accent colour.
        needsDisplay = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Space pages through like a web page; no key binding sends a command for it.
        if event.charactersIgnoringModifiers == " ", flags.subtracting(.shift).isEmpty {
            flags.contains(.shift) ? scrollPageUp(nil) : scrollPageDown(nil)
            return
        }
        interpretKeyEvents([event])
    }

    /// The pane takes no text, so Tab and Shift-Tab move the keyboard focus on as they do between
    /// controls. Every key goes through `interpretKeyEvents`, which turns them into these commands
    /// instead of letting the window handle them.
    override func insertTab(_ sender: Any?) {
        window?.selectNextKeyView(self)
    }

    override func insertBacktab(_ sender: Any?) {
        window?.selectPreviousKeyView(self)
    }

    /// Hosts without an Edit menu (the editor demo) still copy and select all.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags == [.command] else { return super.performKeyEquivalent(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c" where selectedRange != nil:
            copy(nil)
            return true
        case "a":
            selectAll(nil)
            return true
        default:
            return super.performKeyEquivalent(with: event)
        }
    }

    override func performTextFinderAction(_ sender: Any?) {
        guard let container = enclosingScrollView?.superview as? DiffContainerView, let tag = (sender as? any NSValidatedUserInterfaceItem)?.tag,
              let action = NSTextFinder.Action(rawValue: tag)
        else { return }
        container.performFind(action)
    }

    @objc func copy(_ sender: Any?) {
        let text = selectedText
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        guard let layoutState, let end = DiffPaneText.end(of: layoutState, role: role) else { return }
        selection = (DiffTextPosition(row: 0, column: 0), end)
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): selectedRange != nil
        case #selector(selectAll(_:)): layoutState?.rows.isEmpty == false
        default: true
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if selectedRange != nil { selection = nil } else { super.cancelOperation(sender) }
    }

    override func moveUp(_ sender: Any?) { scrollBy(y: -metrics.lineHeight) }
    override func moveDown(_ sender: Any?) { scrollBy(y: metrics.lineHeight) }
    override func scrollLineUp(_ sender: Any?) { scrollBy(y: -metrics.lineHeight) }
    override func scrollLineDown(_ sender: Any?) { scrollBy(y: metrics.lineHeight) }
    override func moveLeft(_ sender: Any?) { scrollBy(x: -metrics.characterWidth * 4) }
    override func moveRight(_ sender: Any?) { scrollBy(x: metrics.characterWidth * 4) }
    override func scrollPageUp(_ sender: Any?) { scrollBy(y: -pageHeight) }
    override func scrollPageDown(_ sender: Any?) { scrollBy(y: pageHeight) }
    override func pageUp(_ sender: Any?) { scrollBy(y: -pageHeight) }
    override func pageDown(_ sender: Any?) { scrollBy(y: pageHeight) }
    override func scrollToBeginningOfDocument(_ sender: Any?) { scrollBy(y: -bounds.height) }
    override func scrollToEndOfDocument(_ sender: Any?) { scrollBy(y: bounds.height) }
    override func moveToBeginningOfDocument(_ sender: Any?) { scrollBy(y: -bounds.height) }
    override func moveToEndOfDocument(_ sender: Any?) { scrollBy(y: bounds.height) }

    /// A screen less two lines, so the reader keeps some context, as NSTextView does.
    private var pageHeight: CGFloat {
        max(metrics.lineHeight, (enclosingScrollView?.contentView.bounds.height ?? 0) - metrics.lineHeight * 2)
    }

    /// The other pane follows through the container's scroll sync.
    private func scrollBy(x: CGFloat = 0, y: CGFloat = 0) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        var target = clip.bounds
        target.origin.x += x
        target.origin.y += y
        let constrained = clip.constrainBoundsRect(target)
        guard constrained.origin != clip.bounds.origin else { return }
        clip.setBoundsOrigin(constrained.origin)
        scrollView.reflectScrolledClipView(clip)
    }

    override func mouseMoved(with event: NSEvent) {
        guard let onHover else { return }
        hover(at: convert(event.locationInWindow, from: nil).y)
    }

    func hover(at y: CGFloat) {
        onHover?(y >= 0 ? layoutState?.item(at: y) : nil)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        guard let layoutState, let context = NSGraphicsContext.current?.cgContext else { return }
        let first = max(0, layoutState.item(at: dirtyRect.minY))
        let last = min(layoutState.items.count - 1, layoutState.item(at: dirtyRect.maxY))
        guard first <= last else { return }

        let selected = selectedRange
        for index in first...last {
            let rect = NSRect(x: 0, y: layoutState.top(ofItem: index), width: bounds.width, height: layoutState.height(ofItem: index))
            switch layoutState.items[index] {
            case .fold(let range):
                drawFold(hiding: range.count, in: rect, context: context)
                if let selected, selected.start.row < range.lowerBound, selected.end.row >= range.upperBound {
                    selectionColor.withAlphaComponent(0.5).setFill()
                    rect.fill(using: .sourceOver)
                }
            case .row(let rowIndex):
                drawRow(layoutState.rows[rowIndex], at: rowIndex, layout: layoutState, selected: selected, in: rect, context: context)
            }
        }
    }

    /// Like NSTextView: the accent colour while the pane has the keyboard, grey otherwise.
    private var selectionColor: NSColor {
        window?.isKeyWindow == true && window?.firstResponder === self
            ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor
    }

    /// Drawn over the line's added or removed tint and under its text, so both stay readable.
    private func drawSelection(_ selected: (start: DiffTextPosition, end: DiffTextPosition), row rowIndex: Int, part: DiffLinePart, length: Int, in rect: NSRect) {
        guard selected.start.row <= rowIndex, rowIndex <= selected.end.row else { return }
        let from = rowIndex == selected.start.row ? min(selected.start.column, length) : 0
        let to = rowIndex == selected.end.row ? min(selected.end.column, length) : length
        guard let span = part.span(of: from..<max(from, to)) else { return }
        // A selection that runs on to the next line takes in this line's newline too.
        let newline = rowIndex < selected.end.row && part.isLast ? metrics.characterWidth : 0
        let width = span.upperBound - span.lowerBound + newline
        guard width > 0 else { return }
        selectionColor.setFill()
        NSRect(x: DiffLineRenderer.textInset + span.lowerBound, y: rect.minY, width: width, height: rect.height).fill(using: .sourceOver)
    }

    private func drawRow(
        _ row: DiffRow,
        at rowIndex: Int,
        layout: DiffLayout,
        selected: (start: DiffTextPosition, end: DiffTextPosition)?,
        in rect: NSRect,
        context: CGContext
    ) {
        guard let (lineIndex, isOld) = layout.line(for: row, role: role) else {
            drawFiller(in: rect, context: context)
            return
        }
        // A pane only gets a line for a changed row when that side of the change exists.
        if row.kind != .context {
            (isOld ? EditorTheme.removedLine : EditorTheme.addedLine).setFill()
            rect.fill()
        }

        let side = layout.side(isOld).side
        let length = side.lines[lineIndex].utf16.count
        let x = DiffLineRenderer.textInset
        var end = (rect: rect, x: x)
        for (index, part) in layout.parts(ofLine: lineIndex, isOld: isOld).enumerated() {
            let rect = NSRect(x: rect.minX, y: rect.minY + CGFloat(index) * metrics.lineHeight, width: rect.width, height: metrics.lineHeight)
            if let emphasis = isOld ? row.oldEmphasis : row.newEmphasis, emphasis.lowerBound < DiffLineRenderer.maximumDrawnLength,
               let span = part.span(of: emphasis) {
                (isOld ? EditorTheme.removedEmphasis : EditorTheme.addedEmphasis).setFill()
                let mark = NSRect(x: x + span.lowerBound, y: rect.minY + 1, width: max(span.upperBound - span.lowerBound, 2), height: rect.height - 2)
                NSBezierPath(roundedRect: mark, xRadius: 2, yRadius: 2).fill()
            }
            for columns in findMatches[FindLine(row: rowIndex, isOld: isOld)] ?? [] {
                guard let span = part.span(of: columns) else { continue }
                EditorTheme.findMatch.setFill()
                NSRect(x: x + span.lowerBound, y: rect.minY, width: span.upperBound - span.lowerBound, height: rect.height).fill(using: .sourceOver)
            }
            if let selected { drawSelection(selected, row: rowIndex, part: part, length: length, in: rect) }
            end = (rect, x + Self.draw(part.line, x: x, in: rect, context: context))
        }

        let otherSide = isOld ? layout.document.new : layout.document.old
        if lineIndex == side.lines.count - 1, side.missingNewlineAtEnd, !otherSide.missingNewlineAtEnd || otherSide.lines.isEmpty {
            let label = String(localized: "No newline at end of file") as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: metrics.gutterFont, .foregroundColor: NSColor.tertiaryLabelColor]
            let size = label.size(withAttributes: attributes)
            label.draw(at: NSPoint(x: end.x + 16, y: end.rect.midY - size.height / 2), withAttributes: attributes)
        }
    }

    private func drawFiller(in rect: NSRect, context: CGContext) {
        context.saveGState()
        context.clip(to: rect)
        EditorTheme.filler.setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        var x = rect.minX - rect.height
        while x < rect.maxX {
            path.move(to: NSPoint(x: x, y: rect.maxY))
            path.line(to: NSPoint(x: x + rect.height, y: rect.minY))
            x += 6
        }
        path.stroke()
        context.restoreGState()
    }

    private func drawFold(hiding count: Int, in rect: NSRect, context: CGContext) {
        EditorTheme.foldBackground.setFill()
        rect.fill()
        var x = DiffLineRenderer.textInset
        if let symbol = Self.foldSymbol {
            let size = symbol.size
            symbol.draw(in: NSRect(x: x, y: (rect.midY - size.height / 2).rounded(), width: size.width, height: size.height),
                        from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            x += size.width + 5
        }
        let format = count == 1 ? String(localized: "%lld unchanged line") : String(localized: "%lld unchanged lines")
        let label = NSAttributedString(string: String(format: format, count), attributes: [
            .font: NSFont.systemFont(ofSize: 11 * metrics.zoom),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): NSColor.secondaryLabelColor.cgColor,
        ])
        Self.draw(CTLineCreateWithAttributedString(label), x: x, in: rect, context: context)
    }

    /// Draws a line vertically centred in `rect`. CoreText's text position and matrix live outside
    /// the graphics state, so both are set every time rather than trusted from a previous draw.
    @discardableResult
    static func draw(_ line: CTLine, x: CGFloat, in rect: NSRect, context: CGContext) -> CGFloat {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        let baseline = rect.minY + ((rect.height - ascent - descent) / 2 + ascent).rounded()
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: x, y: baseline)
        CTLineDraw(line, context)
        context.restoreGState()
        context.textMatrix = .identity
        return width
    }

    /// Tinted once up front: a symbol image drawn straight into the pane comes out black or not at all.
    private static let foldSymbol: NSImage? = {
        guard let symbol = NSImage(systemSymbolName: "arrow.up.and.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9, weight: .medium)) else { return nil }
        return NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            NSColor.secondaryLabelColor.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }()

    // MARK: Accessibility

    // The text is drawn, so VoiceOver gets it as a read-only text area of one line per display item,
    // and the line-based calls below let it move line by line.

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityLabel() -> String? {
        switch role {
        case .old: String(localized: "Original")
        case .new: String(localized: "Modified")
        case .unified: String(localized: "Changes")
        }
    }

    private var accessibilityText: DiffAccessibleText? {
        guard let layoutState else { return nil }
        // Expanding a fold changes the item count without a new layout.
        if let accessibleText, accessibleText.items == layoutState.items.count { return accessibleText.text }
        let text = DiffPaneText.accessible(layoutState, role: role)
        accessibleText = (text, layoutState.items.count)
        return text
    }

    override func accessibilityValue() -> Any? { accessibilityText?.string ?? "" }
    override func accessibilityNumberOfCharacters() -> Int { accessibilityText?.length ?? 0 }

    override func accessibilityLine(for index: Int) -> Int {
        accessibilityText?.line(containing: index) ?? 0
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        accessibilityText?.range(ofLine: line) ?? NSRange(location: NSNotFound, length: 0)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard let string = accessibilityText?.string as NSString?, NSMaxRange(range) <= string.length else { return nil }
        return string.substring(with: range)
    }

    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        accessibilityString(for: range).map { NSAttributedString(string: $0) }
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        guard let layoutState, let text = accessibilityText, !text.lineStarts.isEmpty else { return NSRange(location: 0, length: 0) }
        let first = min(text.lineStarts.count - 1, max(0, layoutState.item(at: visibleRect.minY)))
        let last = min(text.lineStarts.count - 1, max(first, layoutState.item(at: visibleRect.maxY)))
        let start = text.lineStarts[first]
        return NSRange(location: start, length: NSMaxRange(text.range(ofLine: last)) - start)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let layoutState, let text = accessibilityText, let window else { return .zero }
        let first = text.line(containing: range.location)
        let last = text.line(containing: max(range.location, NSMaxRange(range) - 1))
        let top = layoutState.top(ofItem: first)
        let rect = NSRect(x: 0, y: top, width: bounds.width, height: layoutState.top(ofItem: last + 1) - top)
        return window.convertToScreen(convert(rect, to: nil))
    }

    override func accessibilitySelectedText() -> String? { selectedText }

    override func accessibilitySelectedTextRange() -> NSRange {
        guard let text = accessibilityText, let layoutState, let range = selectedRange,
              let start = DiffFolding.item(holding: range.start.row, in: layoutState.items), let end = DiffFolding.item(holding: range.end.row, in: layoutState.items)
        else { return NSRange(location: 0, length: 0) }
        let from = text.offset(item: start, column: range.start.column)
        let to = text.offset(item: end, column: range.end.column)
        return NSRange(location: from, length: max(0, to - from))
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        guard let layoutState, let range = selectedRange, let item = DiffFolding.item(holding: range.start.row, in: layoutState.items) else { return 0 }
        return item
    }

    /// Folds only open on a click otherwise; each is offered as an action named after what it hides.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let layoutState else { return nil }
        var actions: [NSAccessibilityCustomAction] = []
        for item in layoutState.items {
            guard case .fold(let range) = item, let first = firstLineNumber(of: range, in: layoutState) else { continue }
            let name = range.count == 1
                ? String(localized: "Show 1 unchanged line at line \(first)")
                : String(localized: "Show \(range.count) unchanged lines from line \(first)")
            actions.append(NSAccessibilityCustomAction(name: name) { [weak self] in
                // VoiceOver can hold on to these after another fold opened and moved every item
                // after it, so the fold is looked up by the rows it hides rather than by index.
                guard let self, self.layoutState === layoutState,
                      let index = layoutState.items.firstIndex(of: .fold(range)) else { return false }
                self.onExpandFold?(index)
                return true
            })
        }
        return actions
    }

    /// The number the gutter beside this pane shows for a fold's first line: the old side's on the
    /// left of side by side, the new side's on the right, and the old one inline, whose first
    /// column it is.
    private func firstLineNumber(of range: Range<Int>, in layout: DiffLayout) -> Int? {
        guard layout.rows.indices.contains(range.lowerBound) else { return nil }
        let row = layout.rows[range.lowerBound]
        switch role {
        case .old, .unified: return row.old.map { layout.document.old.numbers[$0] } ?? row.new.map { layout.document.new.numbers[$0] }
        case .new: return row.new.map { layout.document.new.numbers[$0] }
        }
    }
}

/// Line numbers for a diff pane, laid out beside its scroll view rather than as an NSRulerView: a
/// floating ruler covers the start of a non-text document view once its width changes.
///
/// With commenting on, a lane left of the numbers shows an add button on the hovered row and a
/// marker on commented rows; clicking anywhere in the gutter row opens the comment.
@MainActor
final class DiffGutterView: NSView {
    static let commentLaneWidth: CGFloat = 16

    private let role: DiffPaneRole
    private weak var pane: DiffPaneView?
    private(set) var thickness: CGFloat = 0

    var commentsEnabled = false
    var markedItems: Set<Int> = [] {
        didSet { if markedItems != oldValue { needsDisplay = true } }
    }
    /// Marked items whose comment was made when the line read differently; drawn dimmed.
    var staleItems: Set<Int> = [] {
        didSet { if staleItems != oldValue { needsDisplay = true } }
    }
    /// The container only sets rows that can take a comment.
    var hoveredItem: Int? {
        didSet {
            guard hoveredItem != oldValue else { return }
            if let oldValue { setNeedsDisplay(rowRect(for: oldValue)) }
            if let hoveredItem { setNeedsDisplay(rowRect(for: hoveredItem)) }
        }
    }
    var onHover: ((Int?) -> Void)?
    var onComment: ((Int) -> Void)?
    /// Shows a grip on the first row of each hunk that can be dragged out as text. Only the pane
    /// that shows the new side gets one, because the text points at new line numbers.
    var hunkHandlesEnabled = false {
        didSet { if hunkHandlesEnabled != oldValue { needsDisplay = true } }
    }
    /// The text and a short label for the hunk whose handle sits on a display item.
    var hunkDragPayload: ((Int) -> (text: String, label: String)?)?
    private var pendingHunkDrag: Int?
    /// What VoiceOver calls the comment button of a display item; nil when the item takes no comment.
    var commentAccessibilityLabel: ((Int) -> String?)?
    private var accessibilityButtons: [Int: DiffCommentAccessibilityButton] = [:]

    init(pane: DiffPaneView) {
        role = pane.role
        self.pane = pane
        super.init(frame: .zero)
        clipsToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private var columnWidth: CGFloat {
        guard let document = pane?.layoutState?.document else { return 0 }
        let largest = max(document.old.numbers.last ?? 0, document.new.numbers.last ?? 0)
        return CGFloat(max(3, String(largest).count)) * metrics.gutterDigitWidth + 12
    }

    private var metrics: EditorMetrics { pane?.metrics ?? .actualSize }

    private var laneWidth: CGFloat {
        commentsEnabled ? Self.commentLaneWidth : 0
    }

    private static let handleWidth: CGFloat = 12
    private var handleLaneWidth: CGFloat { hunkHandlesEnabled ? Self.handleWidth : 0 }

    /// Returns whether the width changed, so the container knows to lay out again.
    @discardableResult
    func updateThickness() -> Bool {
        let width = (laneWidth + columnWidth * (role == .unified ? 2 : 1) + 6 + handleLaneWidth).rounded(.up)
        guard width != thickness else { return false }
        thickness = width
        return true
    }

    /// A display item's row in this view's coordinates, which scroll with the pane.
    func rowRect(for item: Int) -> NSRect {
        guard let pane, let layout = pane.layoutState else { return .zero }
        let y = convert(NSPoint(x: 0, y: layout.top(ofItem: item)), from: pane).y
        return NSRect(x: 0, y: y, width: bounds.width, height: layout.height(ofItem: item))
    }

    private func item(at point: NSPoint) -> Int? {
        guard let pane, let layout = pane.layoutState else { return nil }
        let item = layout.item(at: pane.convert(point, from: self).y)
        return layout.items.indices.contains(item) ? item : nil
    }

    /// The buttons are cached by display item, which names a different row once the layout or its
    /// folds change.
    func invalidateAccessibility() {
        accessibilityButtons.removeAll()
    }

    override func scrollWheel(with event: NSEvent) {
        pane?.enclosingScrollView?.scrollWheel(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        onHover?(item(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let item = item(at: point)
        pendingHunkDrag = nil
        if hunkHandlesEnabled, let item, point.x >= bounds.width - Self.handleWidth, hunkDragPayload?(item) != nil {
            // The handle sits inside the comment click area; it only drags.
            pendingHunkDrag = item
            return
        }
        guard commentsEnabled, let item else {
            super.mouseDown(with: event)
            return
        }
        onComment?(item)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let item = pendingHunkDrag, let payload = hunkDragPayload?(item) else { return }
        pendingHunkDrag = nil
        let dragItem = NSDraggingItem(pasteboardWriter: payload.text as NSString)
        let image = Self.dragImage(label: payload.label)
        let origin = convert(event.locationInWindow, from: nil)
        dragItem.setDraggingFrame(NSRect(x: origin.x - 8, y: origin.y - image.size.height / 2, width: image.size.width, height: image.size.height), contents: image)
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        pendingHunkDrag = nil
    }

    private static func dragImage(label: String) -> NSImage {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]
        let text = label as NSString
        let textSize = text.size(withAttributes: attributes)
        let size = NSSize(width: ceil(textSize.width) + 16, height: ceil(textSize.height) + 8)
        return NSImage(size: size, flipped: false) { rect in
            NSColor.windowBackgroundColor.withAlphaComponent(0.95).setFill()
            NSBezierPath(roundedRect: rect, xRadius: CornerRadius.control, yRadius: CornerRadius.control).fill()
            NSColor.separatorColor.setStroke()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: CornerRadius.control, yRadius: CornerRadius.control).stroke()
            text.draw(at: NSPoint(x: 8, y: 4), withAttributes: attributes)
            return true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        drawRows(in: dirtyRect)
    }

    private func drawRows(in dirtyRect: NSRect) {
        guard let pane, let layout = pane.layoutState else { return }
        let height = metrics.lineHeight
        let visible = pane.visibleRect
        // Hovering redraws a single row; only the rows it touches are drawn again.
        let dirty = pane.convert(dirtyRect, from: self)
        let first = max(0, layout.item(at: max(visible.minY, dirty.minY)))
        let last = min(layout.items.count - 1, layout.item(at: min(visible.maxY, dirty.maxY)))
        guard first <= last else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: metrics.gutterFont, .foregroundColor: NSColor.tertiaryLabelColor]
        let lane = laneWidth
        let column = columnWidth

        for index in first...last {
            let rect = rowRect(for: index)
            // A row that wraps has its number and marks on its first line only.
            let line = NSRect(x: 0, y: rect.minY, width: bounds.width, height: height)
            guard case .row(let rowIndex) = layout.items[index] else {
                EditorTheme.foldBackground.setFill()
                rect.fill()
                continue
            }
            let row = layout.rows[rowIndex]
            switch role {
            case .old, .new:
                guard let (lineIndex, isOld) = layout.line(for: row, role: role) else { continue }
                if row.kind != .context {
                    (isOld ? EditorTheme.removedGutter : EditorTheme.addedGutter).setFill()
                    rect.fill()
                }
                let number = layout.side(isOld).side.numbers[lineIndex]
                draw(number, rightEdge: lane + column, in: line, attributes: attributes)
            case .unified:
                if row.kind == .removed || row.kind == .added {
                    (row.kind == .removed ? EditorTheme.removedGutter : EditorTheme.addedGutter).setFill()
                    rect.fill()
                }
                if let old = row.old { draw(layout.document.old.numbers[old], rightEdge: lane + column, in: line, attributes: attributes) }
                if let new = row.new { draw(layout.document.new.numbers[new], rightEdge: lane + column * 2, in: line, attributes: attributes) }
            }
            if hunkHandlesEnabled, case .row(let rowIndex) = layout.items[index], layout.hunkLeadRows[rowIndex] != nil {
                drawGrip(in: NSRect(x: bounds.width - Self.handleWidth, y: rect.minY, width: Self.handleWidth, height: height))
            }
            if commentsEnabled {
                let laneRect = NSRect(x: 0, y: rect.minY, width: lane, height: height)
                if markedItems.contains(index) {
                    drawCommentMarker(in: laneRect, stale: staleItems.contains(index))
                } else if hoveredItem == index {
                    drawAddButton(in: laneRect)
                }
            }
        }
    }

    private func draw(_ number: Int, rightEdge: CGFloat, in rect: NSRect, attributes: [NSAttributedString.Key: Any]) {
        let label = String(number) as NSString
        let size = label.size(withAttributes: attributes)
        label.draw(at: NSPoint(x: rightEdge - 6 - size.width, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    private func drawGrip(in rect: NSRect) {
        NSColor.tertiaryLabelColor.setFill()
        for column in 0..<2 {
            for row in 0..<3 {
                let x = rect.midX - 3.5 + CGFloat(column) * 4
                let y = rect.midY - 5 + CGFloat(row) * 4
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 2.5, height: 2.5)).fill()
            }
        }
    }

    /// Drawn as shapes in the accent colour rather than from a symbol image, so it follows the
    /// appearance and accent colour at draw time instead of whatever an image cached. A stale one is
    /// dimmed: the comment is still on this line number, but the code it was about has changed.
    private func drawCommentMarker(in lane: NSRect, stale: Bool) {
        let body = NSRect(x: (lane.midX - 5.5).rounded(), y: (lane.midY - 5).rounded(), width: 11, height: 8)
        let bubble = NSBezierPath(roundedRect: body, xRadius: 2.5, yRadius: 2.5)
        bubble.move(to: NSPoint(x: body.minX + 2.5, y: body.maxY - 1))
        bubble.line(to: NSPoint(x: body.minX + 2.5, y: body.maxY + 3))
        bubble.line(to: NSPoint(x: body.minX + 6.5, y: body.maxY - 1))
        bubble.close()
        (stale ? NSColor.controlAccentColor.withAlphaComponent(0.4) : NSColor.controlAccentColor).setFill()
        bubble.fill()
    }

    private func drawAddButton(in lane: NSRect) {
        let box = NSRect(x: (lane.midX - 6.5).rounded(), y: (lane.midY - 6.5).rounded(), width: 13, height: 13)
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        let plus = NSBezierPath()
        plus.lineWidth = 1.5
        plus.move(to: NSPoint(x: box.minX + 3.5, y: box.midY))
        plus.line(to: NSPoint(x: box.maxX - 3.5, y: box.midY))
        plus.move(to: NSPoint(x: box.midX, y: box.minY + 3.5))
        plus.line(to: NSPoint(x: box.midX, y: box.maxY - 3.5))
        NSColor.white.setStroke()
        plus.stroke()
    }

    // MARK: Accessibility

    // The rows are drawn, not views, so each visible commentable row is offered as a button of its
    // own; that is the only way VoiceOver can reach a single line's comment.

    override func isAccessibilityElement() -> Bool { commentsEnabled }
    override func accessibilityRole() -> NSAccessibility.Role? { commentsEnabled ? .group : super.accessibilityRole() }
    override func accessibilityLabel() -> String? {
        guard commentsEnabled else { return super.accessibilityLabel() }
        switch role {
        case .old: return String(localized: "Original Line Comments")
        case .new: return String(localized: "Modified Line Comments")
        case .unified: return String(localized: "Line Comments")
        }
    }

    override func accessibilityChildren() -> [Any]? {
        guard commentsEnabled, let pane, let layout = pane.layoutState, let commentAccessibilityLabel else {
            return super.accessibilityChildren()
        }
        let visible = pane.visibleRect
        let first = max(0, layout.item(at: visible.minY))
        let last = min(layout.items.count - 1, layout.item(at: visible.maxY))
        guard first <= last else { return [] }
        var children: [Any] = []
        for index in first...last {
            guard let label = commentAccessibilityLabel(index) else { continue }
            // Reused per item so VoiceOver keeps its place while the view scrolls.
            let button = accessibilityButtons[index] ?? {
                let button = DiffCommentAccessibilityButton()
                button.setAccessibilityRole(.button)
                button.setAccessibilityParent(self)
                button.press = { [weak self] in self?.onComment?(index) }
                accessibilityButtons[index] = button
                return button
            }()
            button.setAccessibilityLabel(label)
            // The parent space counts up from the bottom edge, whatever `isFlipped` says.
            let row = rowRect(for: index)
            button.setAccessibilityFrameInParentSpace(
                NSRect(x: row.minX - bounds.minX, y: bounds.maxY - row.maxY, width: row.width, height: row.height)
            )
            children.append(button)
        }
        return children
    }
}

extension DiffGutterView: NSDraggingSource {
    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

private final class DiffCommentAccessibilityButton: NSAccessibilityElement {
    var press: (() -> Void)?

    override func accessibilityPerformPress() -> Bool {
        guard let press else { return false }
        press()
        return true
    }
}

#if DEBUG
// The pane is only ever hosted by DiffContainerView, so these show it through DiffPreview with
// content that exercises the drawing edge cases.

#Preview("Very Long Lines") {
    DiffPreview(PreviewSamples.longLines)
        .frame(width: 900, height: 200)
}

#Preview("Wrapped Lines") {
    DiffPreview(PreviewSamples.longLines, wrapsLines: true)
        .frame(width: 900, height: 480)
}

#Preview("Wrapped Lines, Inline") {
    DiffPreview(PreviewSamples.mixed, presentation: .inline, wrapsLines: true)
        .frame(width: 360, height: 560)
}

#Preview("No Newline at End of File") {
    DiffPreview(PreviewSamples.missingNewline)
        .frame(width: 900, height: 200)
}

#Preview("No Grammar") {
    DiffPreview(PreviewSamples.plainText, presentation: .inline)
        .frame(width: 600, height: 200)
}

#Preview("Very Long Lines, Dark") {
    DiffPreview(PreviewSamples.longLines, presentation: .inline)
        .frame(width: 900, height: 220)
        .preferredColorScheme(.dark)
}
#endif
