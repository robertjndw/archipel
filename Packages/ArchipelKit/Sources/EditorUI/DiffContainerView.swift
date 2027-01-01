import AppKit
import SwiftUI
import UISupport

enum DiffPresentation: String, CaseIterable, Sendable {
    case sideBySide, inline
}

struct DiffHighlights: Equatable, Sendable {
    var documentVersion: Int
    var old: [HighlightRun]
    var new: [HighlightRun]
}

struct DiffTextView: NSViewRepresentable {
    let document: DiffDocument
    let version: Int
    let presentation: DiffPresentation
    let showsAllLines: Bool
    var wrapsLines = false
    let highlights: DiffHighlights?
    var commenting: DiffCommentContext?
    /// Repo-relative path the dragged hunk text refers to.
    var path: String?
    /// Where to start, and where to leave the reader's place when the view goes.
    var viewState: DiffViewState?

    func makeNSView(context: Context) -> DiffContainerView {
        DiffContainerView(viewState: viewState)
    }

    func updateNSView(_ view: DiffContainerView, context: Context) {
        view.configure(
            document: document, version: version, presentation: presentation, showsAllLines: showsAllLines, highlights: highlights,
            wrapsLines: wrapsLines, metrics: .at(context.environment.contentZoom), comments: commenting?.comments ?? []
        )
        view.configureComments(commenting)
        view.configureHunkDrag(path: path)
    }

    static func dismantleNSView(_ view: DiffContainerView, coordinator: ()) {
        view.saveViewState()
    }
}

/// Where comments made in a diff go, and the ones already on the file it shows.
struct DiffCommentContext {
    let store: ReviewCommentStore
    let root: URL
    let path: String
    let staged: Bool
    /// Only this file's comments for the same staged state.
    let comments: [ReviewComment]
}

/// Hosts one pane (inline) or two panes (side by side) and keeps the two scrolled together.
@MainActor
final class DiffContainerView: NSView, @preconcurrency NSTextFinderBarContainer {
    private struct Pane {
        let scrollView: NSScrollView
        let view: DiffPaneView
        let gutter: DiffGutterView
    }

    private var panes: [Pane] = []
    private(set) var layoutState: DiffLayout?
    private var presentation: DiffPresentation?
    private var version = -1
    private var showsAllLines = false
    private var wrapsLines = false
    private var highlightVersion: Int?
    private var isSyncing = false
    private var commenting: DiffCommentContext?
    private var commentEditor: DiffCommentEditorSession?
    private var dragPath: String?
    private var unfoldedForComments: Set<DiffUnchangedLine> = []
    /// Where to scroll the panes `makePanes` just built, once `layout` has sized them.
    private var pendingPlace: DiffViewState.Place?
    /// The row to show instead, when it was asked for before there was a size.
    private var pendingRow: (row: Int, isOld: Bool)?
    private let viewState: DiffViewState?
    private lazy var finder = DiffFinder(container: self)
    private var usesFinder = false

    init(viewState: DiffViewState? = nil) {
        self.viewState = viewState
        super.init(frame: .zero)
        NotificationCenter.default.addObserver(self, selector: #selector(revealRequested), name: DiffReveal.requested, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func configure(
        document: DiffDocument, version: Int, presentation: DiffPresentation, showsAllLines: Bool, highlights: DiffHighlights?,
        wrapsLines: Bool = false, metrics: EditorMetrics = .actualSize, comments: [ReviewComment] = []
    ) {
        let rebuildPanes = presentation != self.presentation
        let rebuildLayout = rebuildPanes || version != self.version || showsAllLines != self.showsAllLines
            || wrapsLines != self.wrapsLines || metrics !== layoutState?.metrics
        // Whenever the lines are laid out again the reader keeps their place: a new version from
        // the poll while an agent works, unchanged lines shown or folded, the other presentation.
        // Read before the panes go, since a new scroll view starts at the top.
        let place = rebuildLayout ? pendingPlace ?? layoutState.map(scrollPlace(in:)) ?? viewState?.place : nil
        // The folds they opened carry over too, except when all lines are shown or folded again,
        // which is what resets them.
        let previous = rebuildLayout && showsAllLines == self.showsAllLines ? layoutState : nil
        if wrapsLines != self.wrapsLines {
            self.wrapsLines = wrapsLines
            for pane in panes { pane.scrollView.hasHorizontalScroller = !wrapsLines }
            needsLayout = true
        }
        if rebuildPanes {
            self.presentation = presentation
            makePanes(presentation)
        }
        if rebuildLayout {
            self.version = version
            self.showsAllLines = showsAllLines
            let unfolded = previous.map(unfoldedLines(in:)) ?? (layoutState == nil ? viewState?.unfolded : nil) ?? []
            if usesFinder { finder.textWillChange() }
            layoutState = DiffLayout(
                document: document, unified: presentation == .inline, showsAllLines: showsAllLines, unfolded: showsAllLines ? [] : unfolded, metrics: metrics
            )
            unfoldedForComments = []
            unfoldRows(of: comments)
            // For the current width. `layout()` wraps again if a new gutter or pane changes it.
            wrapLines()
            highlightVersion = nil
        }
        if let highlights, highlights.documentVersion == version, highlightVersion != version || rebuildLayout {
            layoutState?.oldRuns = highlights.old
            layoutState?.newRuns = highlights.new
            highlightVersion = version
        }
        if rebuildLayout || highlightVersion == version {
            for pane in panes {
                pane.view.layoutState = layoutState
                if pane.gutter.updateThickness() { needsLayout = true }
            }
            refreshPanes()
        }
        if let place {
            // New panes have no size until the next layout, and scrolling them now would be
            // clamped to nothing.
            if rebuildPanes || pendingPlace != nil {
                pendingPlace = place
            } else {
                restore(place)
            }
        }
        if rebuildLayout { updateCommentMarkers() }
    }

    /// The line at the top of the viewport and how far into it the view is scrolled. The clip view
    /// keeps its raw offset on its own, which lands on another line as soon as lines are added or
    /// folds change above it.
    private func scrollPlace(in layout: DiffLayout) -> DiffViewState.Place? {
        guard let clip = panes.last?.scrollView.contentView else { return nil }
        let height = layout.metrics.lineHeight
        let item = layout.item(at: max(0, clip.bounds.minY))
        guard let anchor = DiffFolding.anchor(at: item, in: layout.items, rows: layout.rows, document: layout.document) else { return nil }
        return DiffViewState.Place(anchor: anchor, offset: (clip.bounds.minY - layout.top(ofItem: item)) / height)
    }

    /// Without the lines that only show because of a comment. Kept as well, they would pile up when a
    /// comment stays on its number while the lines move past it.
    private func unfoldedLines(in layout: DiffLayout) -> Set<DiffUnchangedLine> {
        showsAllLines ? [] : DiffFolding.unfoldedLines(layout.items, rows: layout.rows, document: layout.document).subtracting(unfoldedForComments)
    }

    func saveViewState() {
        guard let viewState, let layoutState else { return }
        // A place still waiting for a size is one the reader never left.
        viewState.place = pendingPlace ?? scrollPlace(in: layoutState)
        viewState.unfolded = unfoldedLines(in: layoutState)
    }

    private func restore(_ place: DiffViewState.Place) {
        guard let layoutState,
              let item = DiffFolding.item(showing: place.anchor, in: layoutState.items, rows: layoutState.rows, document: layoutState.document)
        else { return }
        // The line may wrap to fewer lines than before.
        let last = CGFloat(layoutState.lineCount(ofItem: item) - 1)
        let offset = place.offset > last + 1 ? last : place.offset
        scroll(toY: layoutState.top(ofItem: item) + offset * layoutState.metrics.lineHeight)
    }

    private func scroll(toY y: CGFloat) {
        guard let pane = panes.last else { return }
        let clip = pane.scrollView.contentView
        var target = clip.bounds
        target.origin.y = y
        let constrained = clip.constrainBoundsRect(target)
        guard constrained.origin != clip.bounds.origin else { return }
        // The other pane follows through `clipViewScrolled`.
        clip.setBoundsOrigin(constrained.origin)
        pane.scrollView.reflectScrolledClipView(clip)
    }

    /// Separate from `configure` so adding a comment only touches the gutters, never the layout.
    func configureComments(_ commenting: DiffCommentContext?) {
        let wasEnabled = self.commenting != nil
        let changed = commenting?.comments != self.commenting?.comments
        self.commenting = commenting
        if wasEnabled != (commenting != nil) {
            for pane in panes {
                pane.gutter.commentsEnabled = commenting != nil
                if pane.gutter.updateThickness() { needsLayout = true }
                pane.gutter.needsDisplay = true
            }
        }
        if changed {
            let place = pendingPlace == nil ? layoutState.flatMap(scrollPlace(in:)) : nil
            if unfoldRows(of: commenting?.comments ?? []) {
                refreshPanes()
                postValueChanged()
                if let place { restore(place) }
            }
            updateCommentMarkers()
        }
        revealRequested()
    }

    /// A folded line has no marker, and its comment would look lost.
    @discardableResult
    private func unfoldRows(of comments: [ReviewComment]) -> Bool {
        guard let layoutState, !comments.isEmpty else { return false }
        let rows = DiffCommentAnchoring.rows(
            showing: Set(comments.map { currentAnchor(of: $0, in: layoutState) }), in: layoutState.rows, unified: presentation == .inline, document: layoutState.document
        )
        guard let items = DiffFolding.unfolding(rows, in: layoutState.items, rows: layoutState.rows) else { return false }
        let before = unfoldedLines(in: layoutState)
        layoutState.items = items
        unfoldedForComments.formUnion(unfoldedLines(in: layoutState).subtracting(before))
        return true
    }

    /// SwiftUI can hand over a new version before the store has moved its comments to it.
    private func currentAnchor(of comment: ReviewComment, in layout: DiffLayout) -> DiffLineAnchor {
        DiffLineAnchor(side: comment.side, line: DiffCommentAnchoring.movedLine(of: comment, in: layout.document) ?? comment.line)
    }

    @objc private func revealRequested() {
        guard let layoutState, let comments = commenting?.comments, let comment = DiffReveal.claim(among: comments) else { return }
        let rows = DiffCommentAnchoring.rows(
            showing: [currentAnchor(of: comment, in: layoutState)], in: layoutState.rows, unified: presentation == .inline, document: layoutState.document
        )
        guard let row = rows.first else { return }
        if bounds.height > 0 { reveal(row, isOld: comment.side == .old) } else { pendingRow = (row, comment.side == .old) }
    }

    /// Puts the row a third down the view, where the eye is, with its fold open.
    private func reveal(_ row: Int, isOld: Bool) {
        guard let layoutState, let item = unfold(row), let clip = panes.last?.scrollView.contentView else { return }
        scroll(toY: max(0, layoutState.top(ofItem: item) - (clip.bounds.height / 3).rounded()))
        select(row: row, isOld: isOld, columns: nil)
        pane(showingOld: isOld)?.markLanding(on: row)
    }

    /// The item showing the row, after opening the fold it may be in.
    private func unfold(_ row: Int) -> Int? {
        guard let layoutState else { return nil }
        if let item = DiffFolding.item(holding: row, in: layoutState.items), case .fold = layoutState.items[item] { expandFold(at: item) }
        return DiffFolding.item(holding: row, in: layoutState.items)
    }

    func configureHunkDrag(path: String?) {
        guard path != dragPath else { return }
        dragPath = path
        for pane in panes {
            pane.gutter.hunkHandlesEnabled = path != nil && pane.view.role != .old
            if pane.gutter.updateThickness() { needsLayout = true }
        }
    }

    private func updateCommentMarkers() {
        let anchors = Set(commenting?.comments.map(\.anchor) ?? [])
        for pane in panes {
            pane.gutter.hoveredItem = nil
            pane.gutter.invalidateAccessibility()
            guard let layoutState else {
                pane.gutter.markedItems = []
                pane.gutter.staleItems = []
                continue
            }
            pane.gutter.markedItems = DiffCommentAnchoring.markedItems(
                layoutState.items, rows: layoutState.rows, role: pane.view.role, document: layoutState.document, anchors: anchors
            )
            pane.gutter.staleItems = DiffCommentAnchoring.staleItems(
                layoutState.items, rows: layoutState.rows, role: pane.view.role, document: layoutState.document, comments: commenting?.comments ?? []
            )
        }
    }

    private func makePanes(_ presentation: DiffPresentation) {
        // The popover points into a gutter that is about to go away.
        commentEditor?.dismiss()
        for pane in panes {
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: pane.scrollView.contentView)
            pane.scrollView.removeFromSuperview()
            pane.gutter.removeFromSuperview()
        }
        let roles: [DiffPaneRole] = presentation == .inline ? [.unified] : [.old, .new]
        panes = roles.map { role in
            let view = DiffPaneView(role: role)
            let gutter = DiffGutterView(pane: view)
            let scrollView = NSScrollView()
            scrollView.drawsBackground = true
            scrollView.backgroundColor = .textBackgroundColor
            scrollView.borderType = .noBorder
            scrollView.hasHorizontalScroller = !wrapsLines
            // Side by side, the left pane follows the right one, so a single scroller is enough.
            scrollView.hasVerticalScroller = role != .old
            scrollView.autohidesScrollers = true
            scrollView.documentView = view
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipViewScrolled(_:)), name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            view.onExpandFold = { [weak self] index in self?.expandFold(at: index) }
            view.onHover = { [weak self, weak gutter] item in
                guard let self, let gutter else { return }
                hover(item, in: gutter, role: role)
            }
            gutter.onHover = view.onHover
            gutter.onComment = { [weak self, weak gutter] item in
                guard let self, let gutter else { return }
                editComment(at: item, in: gutter, role: role)
            }
            gutter.commentAccessibilityLabel = { [weak self] item in
                self?.commentAccessibilityLabel(at: item, role: role)
            }
            gutter.commentsEnabled = commenting != nil
            gutter.hunkHandlesEnabled = dragPath != nil && role != .old
            gutter.hunkDragPayload = { [weak self] item in self?.hunkPayload(at: item) }
            addSubview(scrollView)
            addSubview(gutter)
            return Pane(scrollView: scrollView, view: view, gutter: gutter)
        }
        needsLayout = true
    }

    private func hunkPayload(at item: Int) -> (text: String, label: String)? {
        guard let dragPath, let layoutState, layoutState.items.indices.contains(item),
              case .row(let rowIndex) = layoutState.items[item], let hunkIndex = layoutState.hunkLeadRows[rowIndex]
        else { return nil }
        let text = DiffHunks.text(path: dragPath, hunk: layoutState.hunks[hunkIndex], in: layoutState.document)
        let label = text.prefix { $0 != "\n" }
        return (text, String(label))
    }

    private func expandFold(at index: Int) {
        guard let layoutState else { return }
        layoutState.items = DiffFolding.expanding(layoutState.items, at: index)
        refreshPanes()
        updateCommentMarkers()
        // The layout object stays the same, so the panes' own check for a new one does not fire,
        // and both sides of side by side gained lines.
        postValueChanged()
    }

    private func postValueChanged() {
        for pane in panes {
            NSAccessibility.post(element: pane.view, notification: .valueChanged)
        }
    }

    // MARK: Find

    func performFind(_ action: NSTextFinder.Action) {
        guard layoutState != nil else { return NSSound.beep() }
        usesFinder = true
        finder.perform(action)
    }

    /// Here rather than in the panes, so the keys also work from the find bar's field.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self) else { return super.performKeyEquivalent(with: event) }
        let action: NSTextFinder.Action? = switch (event.modifierFlags.intersection(.deviceIndependentFlagsMask), event.charactersIgnoringModifiers?.lowercased()) {
        case ([.command], "f"): .showFindInterface
        case ([.command], "g"): .nextMatch
        case ([.command, .shift], "g"): .previousMatch
        case ([.command], "e") where responder is DiffPaneView: .setSearchString
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        performFind(action)
        return true
    }

    func pane(showingOld isOld: Bool) -> DiffPaneView? {
        (isOld ? panes.first : panes.last)?.view
    }

    /// The rows on screen, from the first to the one after the last.
    var visibleRows: Range<Int> {
        guard let layoutState, !layoutState.items.isEmpty, let clip = panes.last?.scrollView.contentView else { return 0..<0 }
        let last = layoutState.items.count - 1
        func rows(at y: CGFloat) -> Range<Int> {
            switch layoutState.items[min(max(0, layoutState.item(at: y)), last)] {
            case .row(let row): row..<(row + 1)
            case .fold(let range): range
            }
        }
        let first = rows(at: clip.bounds.minY).lowerBound
        return first..<max(first, rows(at: clip.bounds.maxY).upperBound)
    }

    /// Only one side has a selection as far as Find goes: the one with the keys, or whichever has one.
    var selectionForFind: (range: (start: DiffTextPosition, end: DiffTextPosition), isOld: Bool)? {
        let views = panes.map(\.view)
        guard let layoutState, let view = views.first(where: { $0 === window?.firstResponder && $0.selectedRange != nil }) ?? views.first(where: { $0.selectedRange != nil }),
              let range = view.selectedRange, layoutState.rows.indices.contains(range.start.row)
        else { return nil }
        let isOld = layoutState.line(for: layoutState.rows[range.start.row], role: view.role)?.isOld ?? (view.role == .old)
        return (range, isOld)
    }

    /// Nil columns select the whole line.
    func select(row: Int, isOld: Bool, columns: Range<Int>?) {
        let shown = pane(showingOld: isOld)
        for pane in panes where pane.view !== shown { pane.view.clearSelection() }
        shown?.select(row: row, columns: columns)
    }

    func scrollToVisible(row: Int, isOld: Bool, columns: Range<Int>) {
        guard let layoutState, let item = unfold(row), let pane = pane(showingOld: isOld), let clip = pane.enclosingScrollView?.contentView else { return }
        let height = layoutState.metrics.lineHeight
        let rect = pane.places(row: row, columns: columns).first?.rect
        let y = rect?.minY ?? layoutState.top(ofItem: item)
        // Away from the edges, so there is something to read around it.
        if y < clip.bounds.minY + height || y + height > clip.bounds.maxY - height {
            scroll(toY: max(0, y - (clip.bounds.height / 3).rounded()))
        }
        if let rect { pane.scrollToVisible(rect.insetBy(dx: -DiffLineRenderer.textInset, dy: 0)) }
    }

    func showFindMatches(_ matches: [DiffFindText.Line: [Range<Int>]]) {
        for pane in panes {
            pane.view.findMatches = Dictionary(
                matches.lazy.filter { self.pane(showingOld: $0.key.isOld) === pane.view }.map { (DiffPaneView.FindLine(row: $0.key.row, isOld: $0.key.isOld), $0.value) }
            ) { first, _ in first }
        }
    }

    var findBarView: NSView? {
        willSet { findBarView?.removeFromSuperview() }
        didSet { findBarViewDidChangeHeight() }
    }

    var isFindBarVisible = false {
        didSet {
            guard isFindBarVisible != oldValue else { return }
            if let findBarView {
                if isFindBarVisible {
                    addSubview(findBarView)
                } else {
                    // Closing the bar gives the keys back to the diff.
                    if (window?.firstResponder as? NSView)?.isDescendant(of: findBarView) == true { window?.makeFirstResponder(panes.last?.view) }
                    findBarView.removeFromSuperview()
                }
            }
            findBarViewDidChangeHeight()
        }
    }

    func findBarViewDidChangeHeight() {
        needsLayout = true
    }

    private func refreshPanes() {
        if usesFinder { finder.linesMoved() }
        for pane in panes {
            pane.view.updateSize()
            pane.view.needsDisplay = true
            pane.gutter.needsDisplay = true
        }
    }

    /// Returns whether the wrapping changed.
    @discardableResult
    private func wrapLines() -> Bool {
        guard let layoutState else { return false }
        guard wrapsLines, let first = panes.first, let last = panes.last else { return layoutState.wrap(at: nil) }
        func width(of pane: Pane) -> CGFloat { pane.scrollView.contentView.bounds.width - DiffLineRenderer.textInset * 2 }
        let widths = DiffWrapping.Widths(old: width(of: first), new: width(of: last))
        // Not sized yet.
        guard widths.old > 0, widths.new > 0 else { return layoutState.wrap(at: nil) }
        return layoutState.wrap(at: widths)
    }

    override func layout() {
        super.layout()
        let place = wrapsLines && pendingPlace == nil ? layoutState.flatMap(scrollPlace(in:)) : nil
        var top: CGFloat = 0
        if isFindBarVisible, let findBarView {
            top = findBarView.frame.height
            findBarView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: top)
        }
        let height = max(0, bounds.height - top)
        let columns: [(CGFloat, CGFloat)]
        if panes.count == 2 {
            let left = (bounds.width / 2).rounded(.down)
            columns = [(0, left), (left + 1, bounds.width - left - 1)]
        } else {
            columns = [(0, bounds.width)]
        }
        for (pane, (x, width)) in zip(panes, columns) {
            let gutterWidth = pane.gutter.thickness
            pane.gutter.frame = NSRect(x: x, y: top, width: gutterWidth, height: height)
            pane.scrollView.frame = NSRect(x: x + gutterWidth, y: top, width: max(0, width - gutterWidth), height: height)
            pane.view.updateSize()
        }
        // Twice at most: the new height can show or hide a scroller, which changes the width once more.
        var isWrappedAnew = false
        while wrapLines() {
            for pane in panes {
                pane.view.updateSize()
                pane.view.needsDisplay = true
                pane.gutter.needsDisplay = true
            }
            if isWrappedAnew { break }
            isWrappedAnew = true
        }
        if usesFinder { finder.linesMoved() }
        // SwiftUI can lay a new view out before it has a size.
        guard height > 0 else { return }
        if let place = pendingPlace ?? (isWrappedAnew ? place : nil) {
            pendingPlace = nil
            restore(place)
        }
        if let pendingRow {
            self.pendingRow = nil
            reveal(pendingRow.row, isOld: pendingRow.isOld)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard panes.count == 2 else { return }
        NSColor.separatorColor.setFill()
        NSRect(x: panes[1].gutter.frame.minX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    /// Both axes follow: the same row stays level on both sides, and a long changed line can be read
    /// across without scrolling each half separately.
    @objc private func clipViewScrolled(_ notification: Notification) {
        guard let source = notification.object as? NSClipView else { return }
        if usesFinder { finder.linesMoved() }
        for pane in panes where pane.scrollView.contentView === source {
            pane.gutter.needsDisplay = true
            // Scrolling under a resting mouse sends no mouseMoved, so the add button would stay on the old row.
            if pane.gutter.hoveredItem != nil, let window {
                let point = pane.view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if pane.view.visibleRect.contains(point) { pane.view.hover(at: point.y) } else { pane.view.onHover?(nil) }
            }
        }
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        for pane in panes where pane.scrollView.contentView !== source {
            let clip = pane.scrollView.contentView
            var target = clip.bounds
            target.origin = source.bounds.origin
            let constrained = clip.constrainBoundsRect(target)
            if constrained.origin != clip.bounds.origin {
                clip.setBoundsOrigin(constrained.origin)
                pane.scrollView.reflectScrolledClipView(clip)
            }
            pane.gutter.needsDisplay = true
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        commentEditor?.dismiss()
        // Takes the mark on the current hit along, and stops a search that is still running.
        if isFindBarVisible { performFind(.hideFindInterface) }
    }

    // MARK: Comments

    private func commentAnchor(at item: Int, role: DiffPaneRole) -> (anchor: DiffLineAnchor, text: String)? {
        guard let layoutState, layoutState.items.indices.contains(item), case .row(let rowIndex) = layoutState.items[item] else { return nil }
        return DiffCommentAnchoring.anchor(for: layoutState.rows[rowIndex], role: role, in: layoutState.document)
    }

    private func hover(_ item: Int?, in gutter: DiffGutterView, role: DiffPaneRole) {
        guard commenting != nil, let item, commentAnchor(at: item, role: role) != nil else {
            gutter.hoveredItem = nil
            return
        }
        gutter.hoveredItem = item
    }

    /// Names the line by its text as well as its number: with only a number, a VoiceOver user has
    /// to leave the gutter to find out which line a button is about.
    private func commentAccessibilityLabel(at item: Int, role: DiffPaneRole) -> String? {
        guard let commenting, let (anchor, text) = commentAnchor(at: item, role: role) else { return nil }
        let line = Self.lineDescription(anchor)
        let code = Self.spokenCode(text)
        if let comment = commenting.comments.first(where: { $0.anchor == anchor }) {
            if comment.lineText != text {
                return String(localized: "Comment on \(line), \(code): \(comment.body). Made when the line read \(Self.spokenCode(comment.lineText)).")
            }
            return String(localized: "Comment on \(line), \(code): \(comment.body)")
        }
        return String(localized: "Add Comment to \(line): \(code)")
    }

    /// Long lines are cut: the start is enough to recognise one, and the rest is a long wait.
    private static func spokenCode(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return String(localized: "blank line") }
        return trimmed.count > 80 ? String(trimmed.prefix(80)) + "…" : trimmed
    }

    private static func lineDescription(_ anchor: DiffLineAnchor) -> String {
        anchor.side == .old ? String(localized: "removed line \(anchor.line)") : String(localized: "line \(anchor.line)")
    }

    private func editComment(at item: Int, in gutter: DiffGutterView, role: DiffPaneRole) {
        guard let commenting, let document = layoutState?.document, let (anchor, text) = commentAnchor(at: item, role: role) else { return }
        let existing = commenting.comments.first { $0.anchor == anchor }
        let store = commenting.store
        let root = commenting.root
        commentEditor?.dismiss()
        let editor = DiffCommentEditorSession(
            title: String(localized: "Comment on \(Self.lineDescription(anchor))"),
            code: existing?.lineText ?? text,
            body: existing?.body
        ) { [weak self] outcome in
            switch (outcome, existing) {
            case (.save(let body), let existing?):
                store.update(existing.id, body: body, in: root)
            case (.save(let body), nil):
                var comment = ReviewComment(path: commenting.path, staged: commenting.staged, side: anchor.side, line: anchor.line, lineText: text, body: body)
                comment.lineIsUnique = DiffCommentAnchoring.onlyLine(reading: text, on: anchor.side, in: document) == anchor.line
                store.add(comment, in: root)
                // The agent may have moved the line while the comment was being written.
                if let current = self?.layoutState?.document { store.follow(current, path: comment.path, staged: comment.staged, in: root) }
            case (.delete, let existing?):
                store.remove(existing.id, in: root)
            case (.delete, nil):
                break
            }
        }
        commentEditor = editor
        editor.show(relativeTo: gutter.rowRect(for: item), of: gutter)
    }
}

#if DEBUG
#Preview("Side by Side") {
    DiffPreview(PreviewSamples.mixed)
        .frame(width: 900, height: 480)
}

#Preview("Inline") {
    DiffPreview(PreviewSamples.mixed, presentation: .inline)
        .frame(width: 700, height: 560)
}

#Preview("Unchanged Lines Shown") {
    DiffPreview(PreviewSamples.mixed, showsAllLines: true)
        .frame(width: 900, height: 560)
}

#Preview("Review Comments") {
    DiffPreview(PreviewSamples.mixed, commenting: PreviewSamples.commenting(PreviewSamples.comments(3)))
        .frame(width: 900, height: 480)
}

#Preview("Find") {
    FindPreview()
        .frame(width: 900, height: 480)
}

/// Marks the hits itself. Typing into the bar would replace what the user last searched for in every app.
private struct FindPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> DiffContainerView {
        let view = DiffContainerView()
        let document = DiffDocument(diff: PreviewSamples.mixed)
        view.configure(document: document, version: 1, presentation: .sideBySide, showsAllLines: false, highlights: nil)
        let text = DiffFindText(rows: document.sideBySide, document: document)
        var matches: [DiffFindText.Line: [Range<Int>]] = [:]
        for line in text.lines {
            let code = (text.string as NSString).substring(with: NSRange(location: line.start, length: line.length)) as NSString
            let range = code.range(of: "items")
            if range.length > 0 { matches[line] = [range.location..<NSMaxRange(range)] }
        }
        DispatchQueue.main.async {
            view.performFind(.showFindInterface)
            view.showFindMatches(matches)
        }
        return view
    }

    func updateNSView(_ view: DiffContainerView, context: Context) {}
}

#Preview("Additions Only") {
    DiffPreview(PreviewSamples.additionsOnly)
        .frame(width: 900, height: 300)
}

#Preview("Deletions Only") {
    DiffPreview(PreviewSamples.deletionsOnly)
        .frame(width: 900, height: 280)
}

#Preview("Dark") {
    DiffPreview(PreviewSamples.mixed, commenting: PreviewSamples.commenting(PreviewSamples.comments(3)))
        .frame(width: 900, height: 480)
        .preferredColorScheme(.dark)
}

#Preview("Inline, Dark") {
    DiffPreview(PreviewSamples.mixed, presentation: .inline)
        .frame(width: 700, height: 560)
        .preferredColorScheme(.dark)
}
#endif
