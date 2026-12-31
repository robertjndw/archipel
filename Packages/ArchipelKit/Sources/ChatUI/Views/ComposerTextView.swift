import AppKit
import SwiftUI
import UISupport
import UniformTypeIdentifiers

/// The composer's text: an AppKit text view, because the keys have to be exact. SwiftUI's
/// vertical `TextField` submits on Return but cannot tell Shift-Return apart, and it takes the
/// Return that commits an input method's composition. Here commands arrive through
/// `doCommandBy`, after the input method had its turn, and the view grows with its text up to
/// `maximumLines` and scrolls from there.
struct ComposerTextView: NSViewRepresentable {
    /// Whose draft `text` is. Chats that share a pane take turns with one text view.
    let draftID: ObjectIdentifier
    @Binding var text: String
    /// The height the text wants, between one line and `maximumLines`.
    @Binding var height: CGFloat
    /// Takes the cursor whenever this changes.
    let focusRequests: Int
    /// Takes the cursor when the view first appears, and again whenever this turns true, unless
    /// something else in the window has it. The composer only appears once the agent is up, and by
    /// then the user may be typing elsewhere.
    var focusOnMount = true
    var maximumLines = 8
    let accessibilityLabel: String
    /// Gets hold of the text view, for edits at the cursor.
    let editor: ComposerEditor
    /// The selection after every move of it, in UTF-16 units. A file mention is completed where
    /// the cursor is, which the text alone does not say.
    let onSelectionChange: @MainActor (NSRange) -> Void
    /// Decides what a key does and carries it out, except for the two things only the text view
    /// can do: `.insertNewline` and `.passThrough`.
    let onCommand: @MainActor (ComposerCommand, _ hasMarkedText: Bool, _ isRepeat: Bool) -> ComposerAction
    /// Files that were pasted or dropped.
    let onFiles: @MainActor ([URL]) -> Void
    /// Whether files are being dragged over the text. AppKit only tells the innermost view about a drag,
    /// so the views around the text don't notice.
    var onFilesOver: @MainActor (Bool) -> Void = { _ in }
    /// A pasted image, as a PNG.
    var onImage: @MainActor (Data) -> Void = { _ in }
    /// Where the text ends, as a caret-sized rect in this view's own coordinates, after every
    /// change of the text or its layout. Ghost text that continues the draft is placed by it,
    /// so it lands where the text view put the last glyph rather than where SwiftUI would guess.
    var onEndOfTextChange: (@MainActor (CGRect) -> Void)?

    /// The zoom of the chat, which the draft is typed at.
    var zoom: CGFloat = ContentZoom.actualSize

    /// Files were dropped on the text, which has focus by then. See `ChatViewActions.tookDrop`.
    var onDrop: @MainActor () -> Void = {}

    static func font(zoom: CGFloat) -> NSFont {
        let body = NSFont.preferredFont(forTextStyle: .body)
        return zoom == ContentZoom.actualSize ? body : .systemFont(ofSize: body.pointSize * zoom)
    }

    static func lineHeight(zoom: CGFloat) -> CGFloat {
        NSLayoutManager().defaultLineHeight(for: font(zoom: zoom)).rounded(.up)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = ComposerNSTextView(usingTextLayoutManager: false)
        textView.delegate = context.coordinator
        textView.onTypedCommand = { [coordinator = context.coordinator] command in
            coordinator.parent.onCommand(command, false, false) != .passThrough
        }
        textView.onFiles = { [coordinator = context.coordinator] urls in coordinator.parent.onFiles(urls) }
        textView.onFilesOver = { [coordinator = context.coordinator] isOver in coordinator.parent.onFilesOver(isOver) }
        textView.onImage = { [coordinator = context.coordinator] png in coordinator.parent.onImage(png) }
        textView.font = Self.font(zoom: zoom)
        context.coordinator.zoom = zoom
        textView.onDrop = { [coordinator = context.coordinator] in coordinator.parent.onDrop() }
        textView.textColor = .textColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        // Prompts are full of code, flags and quoted strings that must arrive as typed.
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.string = text
        textView.setAccessibilityIdentifier("chat.composer")
        textView.setAccessibilityLabel(accessibilityLabel)
        // A wrapped line changes the height without the text changing, when the pane is resized.
        textView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.frameChanged(_:)),
            name: NSView.frameDidChangeNotification, object: textView
        )

        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        // Turned on by `updateHeight` once the text needs it.
        scrollView.hasVerticalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.documentView = textView
        context.coordinator.textView = textView
        editor.textView = textView
        // A draft that was there before the view puts the cursor at its end.
        context.coordinator.reportSelection(deferred: true)
        context.coordinator.reportEndOfText()
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.parent.draftID != draftID { coordinator.commitMarkedText() }
        coordinator.parent = self
        guard let textView = coordinator.textView else { return }
        textView.setAccessibilityLabel(accessibilityLabel)
        if coordinator.zoom != zoom {
            coordinator.zoom = zoom
            textView.font = Self.font(zoom: zoom)
            coordinator.updateHeight()
        }
        // Never while an input method composes: replacing the string would throw its marked text
        // away mid-word.
        if textView.string != text, !textView.hasMarkedText() {
            coordinator.isUpdatingView = true
            textView.replaceText(with: text)
            coordinator.isUpdatingView = false
            coordinator.updateHeight()
            coordinator.reportSelection(deferred: true)
        }
        if coordinator.lastFocusRequest != focusRequests {
            textView.claimFocus()
        } else if focusOnMount, !coordinator.focusOnMount {
            textView.claimFocus(onlyIfFree: true)
        }
        coordinator.lastFocusRequest = focusRequests
        coordinator.focusOnMount = focusOnMount
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        coordinator.commitMarkedText()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        var zoom = ContentZoom.actualSize
        weak var textView: ComposerNSTextView?
        /// Starts at what was asked for before there was a composer, which is too old to act on.
        var lastFocusRequest: Int
        var focusOnMount = false
        /// Set while `updateNSView` replaces the text, when the selection moves inside a SwiftUI
        /// update and cannot be reported on the spot.
        var isUpdatingView = false
        /// What the composer was told last, so only a selection that moved is reported.
        private var reportedSelection: NSRange?

        init(_ parent: ComposerTextView) {
            self.parent = parent
            lastFocusRequest = parent.focusRequests
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            reportSelection(deferred: isUpdatingView)
        }

        /// Typing reports at once, so the composer sees the new text and cursor in one update.
        /// `deferred` is for a move made inside a SwiftUI update, where state cannot change.
        func reportSelection(deferred: Bool) {
            guard !deferred else {
                Task { @MainActor [weak self] in self?.reportSelection(deferred: false) }
                return
            }
            guard let textView else { return }
            let selection = textView.selectedRange()
            guard selection != reportedSelection else { return }
            reportedSelection = selection
            parent.onSelectionChange(selection)
        }

        /// Ends a composition where the text view is about to leave its draft, which gets the text as
        /// it stands. Runs inside a SwiftUI update, so the draft hears of it a step later.
        func commitMarkedText() {
            guard let textView, textView.hasMarkedText() else { return }
            isUpdatingView = true
            textView.commitMarkedText()
            isUpdatingView = false
            let (draft, text) = (parent.$text, textView.string)
            Task { @MainActor in draft.wrappedValue = text }
        }

        func textDidChange(_ notification: Notification) {
            guard let textView, !isUpdatingView else { return }
            if parent.text != textView.string { parent.text = textView.string }
            updateHeight()
        }

        /// What `onEndOfTextChange` was told last.
        private var reportedEndOfText: CGRect?

        /// Measures where the text ends and reports it when it moved. Runs after layout, and on
        /// the next turn of the run loop, since it can be reached from inside a SwiftUI update.
        func reportEndOfText() {
            guard parent.onEndOfTextChange != nil else { return }
            Task { @MainActor [weak self] in
                guard let self, let rect = self.endOfTextRect(), rect != self.reportedEndOfText else { return }
                self.reportedEndOfText = rect
                self.parent.onEndOfTextChange?(rect)
            }
        }

        private func endOfTextRect() -> CGRect? {
            guard let textView, let container = textView.textContainer, let layoutManager = textView.layoutManager,
                  let scrollView = textView.enclosingScrollView
            else { return nil }
            layoutManager.ensureLayout(for: container)
            let line = ComposerTextView.lineHeight(zoom: parent.zoom)
            let end = NSRange(location: layoutManager.numberOfGlyphs, length: 0)
            // The rect the insertion point would be drawn in at the end, which counts a trailing
            // space and puts text ending in a line break on the empty line after it.
            var rect = CGRect(x: 0, y: 0, width: 1, height: line)
            layoutManager.enumerateEnclosingRects(forGlyphRange: end, withinSelectedGlyphRange: end, in: container) { found, stop in
                rect = found
                stop.pointee = true
            }
            if rect.height < 1 { rect.size.height = line }
            let origin = textView.textContainerOrigin
            rect = rect.offsetBy(dx: origin.x, dy: origin.y)
            // In the clip view, which is flipped like SwiftUI and sits where the scroll view is: a
            // draft scrolled down has its end higher up than in the document.
            let clip = scrollView.contentView
            return textView.convert(rect, to: clip).offsetBy(dx: clip.frame.minX, dy: clip.frame.minY)
        }

        @objc func frameChanged(_ notification: Notification) {
            updateHeight()
        }

        func updateHeight() {
            guard let textView, let container = textView.textContainer, let layoutManager = textView.layoutManager else { return }
            layoutManager.ensureLayout(for: container)
            let line = ComposerTextView.lineHeight(zoom: parent.zoom)
            let used = layoutManager.usedRect(for: container).height.rounded(.up)
            let maximum = line * CGFloat(parent.maximumLines)
            let height = min(max(used, line), maximum)
            // Only show a scroller when the text really overflows. While the composer animates,
            // the clip view snaps to pixel boundaries and the text view ends up a point or two
            // taller than it, which is enough for an autohiding scroller to flash. With legacy
            // scrollers (mouse attached) it also eats 17pt of width and the draft rewraps.
            let overflows = used > maximum
            if let scrollView = textView.enclosingScrollView, scrollView.hasVerticalScroller != overflows {
                scrollView.hasVerticalScroller = overflows
            }
            reportEndOfText()
            guard abs(parent.height - height) > 0.5 else { return }
            // This can run inside a SwiftUI update (`updateNSView`), where changing state is not
            // allowed; the next turn of the run loop is early enough for a height.
            Task { @MainActor [weak self] in
                guard let self, abs(self.parent.height - height) > 0.5 else { return }
                self.parent.height = height
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            let command: ComposerCommand
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                // Shift-Return arrives as a plain insertNewline:, so the event has to say.
                let event = (textView as? ComposerNSTextView)?.keyEvent ?? NSApp.currentEvent
                let flags = event?.modifierFlags ?? []
                command = .newline(modified: !flags.isDisjoint(with: [.shift, .option]))
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)):
                command = .newline(modified: true)
            case #selector(NSResponder.insertTab(_:)): command = .tab
            case #selector(NSResponder.insertBacktab(_:)): command = .backtab
            case #selector(NSResponder.cancelOperation(_:)): command = .escape
            case #selector(NSResponder.moveUp(_:)): command = .up
            case #selector(NSResponder.moveDown(_:)): command = .down
            case #selector(NSResponder.moveLeft(_:)): command = .left
            case #selector(NSResponder.moveRight(_:)): command = .right
            default: return false
            }
            let isRepeat = (textView as? ComposerNSTextView)?.keyEvent?.isARepeat ?? false
            switch parent.onCommand(command, textView.hasMarkedText(), isRepeat) {
            case .passThrough:
                return false
            case .insertNewline:
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            default:
                return true
            }
        }
    }
}

/// The composer's hold on its text view, for the one thing a binding to the text cannot do: an
/// edit at the cursor that leaves the cursor there. Setting the text through the binding puts the
/// cursor at the end and drops the undo history.
@MainActor
final class ComposerEditor {
    weak var textView: ComposerNSTextView?

    /// Takes what an input method is composing into the draft, as it stands.
    func commitMarkedText() { textView?.commitMarkedText() }

    /// See `ComposerNSTextView.replaceAsTyped`. False as well before the text view exists.
    @discardableResult
    func replace(_ range: NSRange, with text: String, alongside: ComposerNSTextView.SideEffect? = nil) -> Bool {
        textView?.replaceAsTyped(range, with: text, alongside: alongside) ?? false
    }
}

final class ComposerNSTextView: NSTextView {
    var onFiles: (([URL]) -> Void)?
    var onFilesOver: ((Bool) -> Void)?
    var onImage: ((Data) -> Void)?
    /// Offered a digit or space typed into the empty draft, as a key command. True when it was
    /// taken, and the character is not inserted.
    var onTypedCommand: (@MainActor (ComposerCommand) -> Bool)?
    var onDrop: (() -> Void)?
    /// A claim made before the view was in a window.
    private var pendingClaim: (() -> Void)?
    /// The key press being handled, for the delegate to read the modifiers from. More exact than
    /// the application's current event, which is whatever was dequeued last.
    private(set) var keyEvent: NSEvent?

    override func keyDown(with event: NSEvent) {
        keyEvent = event
        defer { keyEvent = nil }
        super.keyDown(with: event)
    }

    /// Characters arrive here once the input method is done with them. Only a keystroke is
    /// offered as a command, never pasted text or an input method's commit, which come here too
    /// but outside `keyDown`.
    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let keyEvent, !hasMarkedText(), self.string.isEmpty,
           let text = (string as? String) ?? (string as? NSAttributedString)?.string,
           let command = Self.typedCommand(for: text)
        {
            // Held down with still nothing typed: the first press was taken as a command. The
            // rest neither answer the next card nor fill the draft.
            if keyEvent.isARepeat || onTypedCommand?(command) == true { return }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    /// The command a typed character stands for in an empty draft: a digit from 1 to 9, or a
    /// space. Only plain ASCII, so a full-width digit typed for a Japanese message stays text.
    static func typedCommand(for text: String) -> ComposerCommand? {
        guard text.count == 1, let scalar = text.unicodeScalars.first, text.unicodeScalars.count == 1 else { return nil }
        switch scalar {
        case " ": return .space
        case "1"..."9": return .digit(Int(scalar.value) - 48)
        default: return nil
        }
    }

    /// Takes the cursor now, or as soon as the view is in a window: the first request usually
    /// comes while the chat is still being put on screen.
    func claimFocus(onlyIfFree: Bool = false) {
        guard let window else {
            pendingClaim = { [weak self] in self?.claimFocus(onlyIfFree: onlyIfFree) }
            return
        }
        pendingClaim = nil
        // Deferred, so it also wins against whatever the tab switch that showed the chat made
        // first responder in the same event.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window === window, !onlyIfFree || window.isKeyboardFree(for: self) else { return }
            window.makeFirstResponder(self)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { pendingClaim?() }
    }

    /// Ends the input method's composition and keeps its text, as clicking elsewhere in a text does.
    func commitMarkedText() {
        guard hasMarkedText() else { return }
        unmarkText()
        inputContext?.discardMarkedText()
        // Unmarking alone need not say that the text changed.
        didChangeText()
    }

    /// Puts in text the app chose, such as the empty draft after a send or a slash command, with
    /// the cursor at its end.
    ///
    /// The typing the undo stack remembers refers to ranges of the old text, and undoing it over
    /// the new one raises an out-of-range exception, so that history is dropped. Typing registers
    /// its undo with the text storage; the view is included for the operations it registers
    /// itself. Only actions with these targets go: the undo manager is the window's, shared with
    /// every other view in it. The replacement itself is not undoable on purpose: after a send,
    /// Undo bringing the sent prompt back into the field would read as if it had not been sent.
    func replaceText(with text: String) {
        breakUndoCoalescing()
        string = text
        if let undoManager {
            undoManager.removeAllActions(withTarget: self)
            if let textStorage { undoManager.removeAllActions(withTarget: textStorage) }
        }
        setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
    }

    /// Replaces `range` the way typing would: the rest of the text and its undo history stay, the
    /// change can be undone, and the cursor ends up behind the new text. For an edit in the middle
    /// of a draft, where `replaceText(with:)` would throw away what was typed around it.
    ///
    /// `alongside` is what else the edit does outside the text, such as attaching the file a
    /// mention names. It joins the edit's undo step. The caller does it the first time.
    ///
    /// False, changing nothing, when the range is not in the text or an input method is
    /// composing: its marked text is not the app's to replace.
    @discardableResult
    func replaceAsTyped(_ range: NSRange, with text: String, alongside: SideEffect? = nil) -> Bool {
        guard !hasMarkedText(), range.location != NSNotFound, NSMaxRange(range) <= (string as NSString).length else { return false }
        // A step of its own for Undo, apart from the typing before and after it.
        breakUndoCoalescing()
        insertText(text, replacementRange: range)
        // Same event as the text's own undo, so the two form one group. The text view is the
        // target, so `replaceText(with:)` drops it along with the typing.
        if let alongside { registerUndo(alongside.undo, redo: alongside.redo) }
        breakUndoCoalescing()
        return true
    }

    /// Something an edit did besides changing the text, and how to take it back and do it again.
    struct SideEffect {
        var undo: @MainActor () -> Void
        var redo: @MainActor () -> Void
    }

    private func registerUndo(_ undo: @escaping @MainActor () -> Void, redo: @escaping @MainActor () -> Void) {
        undoManager?.registerUndo(withTarget: self) { view in
            MainActor.assumeIsolated {
                undo()
                // Registered while undoing, this is what Redo runs, and the other way around.
                view.registerUndo(redo, redo: undo)
            }
        }
    }

    // MARK: Files

    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff]

    /// Adds files and images, so Paste is enabled for a copied screenshot although this is a
    /// plain text view.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        super.readablePasteboardTypes + [.fileURL] + Self.imageTypes
    }

    override func paste(_ sender: Any?) {
        let pasteboard = NSPasteboard.general
        if let urls = Self.fileURLs(on: pasteboard) {
            onFiles?(urls)
        } else if pasteboard.availableType(from: [.string]) == nil, let png = Self.image(on: pasteboard) {
            onImage?(png)
        } else {
            pasteAsPlainText(sender)
        }
    }

    /// Only files are accepted as drops. Left to itself the text view would take a dropped file
    /// and insert its path as text.
    override func updateDragTypeRegistration() {
        unregisterDraggedTypes()
        registerForDraggedTypes([.fileURL])
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard Self.fileURLs(on: sender.draggingPasteboard) != nil else { return [] }
        onFilesOver?(true)
        return .copy
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onFilesOver?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onFilesOver?(false)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        Self.fileURLs(on: sender.draggingPasteboard) == nil ? [] : .copy
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        Self.fileURLs(on: sender.draggingPasteboard) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onFilesOver?(false)
        guard let urls = Self.fileURLs(on: sender.draggingPasteboard) else { return false }
        onFiles?(urls)
        // The rest of the chat does the same for a drop, but doesn't get the ones that land here.
        window?.makeFirstResponder(self)
        onDrop?()
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {}

    private static func fileURLs(on pasteboard: NSPasteboard) -> [URL]? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return urls?.isEmpty == false ? urls : nil
    }

    /// As a PNG, which every agent that takes images can read.
    private static func image(on pasteboard: NSPasteboard) -> Data? {
        guard let type = pasteboard.availableType(from: imageTypes), let data = pasteboard.data(forType: type) else { return nil }
        return type == .png ? data : NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
    }
}
