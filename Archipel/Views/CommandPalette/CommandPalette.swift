import AgentKit
import ArchipelCore
import ChatUI
import SwiftUI
import UISupport

/// The floating "Go to…" / "Open Quickly…" / "History…" / "Switch Branch…" / "Show Archive…" panel. Attach it as an overlay on the window content.
struct CommandPalette: View {
    @Environment(CommandPaletteModel.self) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                if palette.isPresented {
                    // Swallows clicks so they never reach the terminal underneath.
                    // Clear, like Spotlight: the panel's glass carries the focus.
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture { palette.dismiss() }
                        .ignoresSafeArea()
                    PalettePanel()
                        .frame(width: 600)
                        .padding(.top, Self.topInset(in: geometry.size.height, safeAreaTop: geometry.safeAreaInsets.top))
                        .transition(transition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .animation(Motion.panel(reduceMotion: reduceMotion), value: palette.isPresented)
        }
    }

    /// Where the panel's top edge goes: the place that centers it at its tallest. Centering the
    /// panel itself would move the field with every keystroke as the result count changes, so the
    /// field stays put and the list grows down from it, like Spotlight.
    ///
    /// The overlay starts below the title bar's safe area, and the middle meant here is the
    /// window's, so half of that inset comes off again.
    static func topInset(in height: CGFloat, safeAreaTop: CGFloat) -> CGFloat {
        max(40, (height - safeAreaTop - PalettePanel.tallestHeight) / 2)
    }

    private var transition: AnyTransition {
        .asymmetric(
            insertion: reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: .top)),
            removal: .opacity.animation(Motion.panelExit)
        )
    }
}

/// Hover callbacks also fire when content moves under a resting pointer (a panel appearing, rows
/// scrolling), so a hover only counts as a choice once the pointer itself has moved.
///
/// A class, so that noting a position does not count as a state change and redraw the panel on
/// every pointer move.
final class PointerMovement {
    private var last = NSEvent.mouseLocation

    func hasMoved() -> Bool {
        let current = NSEvent.mouseLocation
        defer { last = current }
        return current != last
    }
}

private struct PalettePanel: View {
    @Environment(CommandPaletteModel.self) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pointer = PointerMovement()

    private static let rowHeight: CGFloat = 36
    private static let maxVisibleRows = 10
    /// Rows are inset by this much from the panel edge; their radius follows.
    private static let rowInset: CGFloat = 8
    private var rowHeight: CGFloat { Self.rowHeight }
    private var maxVisibleRows: Int { Self.maxVisibleRows }
    private var rowInset: CGFloat { Self.rowInset }

    /// The panel with a full list: the field's row (28pt field in 14pt padding), the divider, ten
    /// rows in their inset, and the footer line. Only used to place the panel, so the footer's
    /// text height is an estimate.
    static let tallestHeight: CGFloat = 56 + 1 + CGFloat(maxVisibleRows) * rowHeight + rowInset * 2 + 26

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                PaletteField(
                    placeholder: placeholder,
                    text: palette.query,
                    presentation: palette.presentationCount,
                    onChange: { palette.setQuery($0) },
                    onMove: { palette.move($0) },
                    onSubmit: { palette.activateSelection() },
                    onCancel: { palette.dismiss() },
                    onAlternateSubmit: isHistory ? { palette.activateAlternate() } : nil,
                    onDelete: isHistory || isArchive ? { palette.deleteSelection() } : nil,
                    undo: { palette.undoDeletion() },
                    canUndo: isHistory && palette.pendingDeletion != nil
                )
                .frame(height: 28)
                if palette.isLoadingFiles || palette.switchingToBranch != nil {
                    OrbitIndicator().controlSize(.small)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            Divider()
                .padding(.horizontal, rowInset)
            results
            if palette.mode == .branches, let refusal = palette.branchSwitchFailure {
                VStack(spacing: 0) {
                    Divider()
                    // Same inset as a row's content, so the symbol and text line up with the rows above.
                    BranchRefusalNotice(refusal: refusal)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 12)
                }
                .padding(.horizontal, rowInset)
                .transition(reduceMotion ? .fadeIn : .opacity)
            }
            footer
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: palette.rows.count)
        .animation(reduceMotion ? nil : Motion.disclosure, value: palette.branchSwitchFailure)
        // Over a busy terminal, clear glass lets the text behind compete with the rows. A tinted
        // backing fixes that, in light and dark mode.
        .background(.background.opacity(0.5), in: .rect(cornerRadius: Chrome.panelRadius))
        .glassEffect(.regular, in: .rect(cornerRadius: Chrome.panelRadius))
        // A tap on the panel itself must not reach the dismissing backdrop.
        .contentShape(.rect(cornerRadius: Chrome.panelRadius))
        .onTapGesture {}
    }

    /// While a row is being restored the others are dimmed, not the row itself.
    private func opacity(of row: PaletteRow) -> Double {
        if row.isWorking { return 1 }
        return row.isEnabled && palette.restoringArchiveName == nil ? 1 : 0.5
    }

    private var isHistory: Bool { palette.mode == .history }
    private var historyRest: CommandPaletteModel.HistoryRest? { isHistory ? palette.historyRest : nil }
    private var isArchive: Bool { palette.mode == .archive }

    private var placeholder: String {
        switch palette.mode {
        case .goTo: String(localized: "Go to…")
        case .openFile: String(localized: "Open file…")
        case .history: String(localized: "Search history…")
        case .branches:
            if let name = palette.branchWorktreeName {
                String(localized: "Switch branch in \(name)…")
            } else {
                String(localized: "Switch to branch…")
            }
        case .archive: String(localized: "Search archive…")
        }
    }

    private var footer: some View {
        Group {
            if isHistory {
                HistoryFooterLine(footer: palette.historyFooter)
            } else if palette.mode == .branches {
                Text(verbatim: palette.branchFooter)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("palette.branches.footer")
            } else if isArchive {
                Text(verbatim: palette.archiveFooter)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("palette.archive.footer")
            } else {
                // Only keys that are not obvious from the field itself.
                Text("↩ to open  ·  ↑ ↓ or ⌃N ⌃P to move  ·  > for commands only")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, rowInset)
        .padding(.bottom, 8)
        .padding(.top, 2)
    }

    @ViewBuilder
    private var results: some View {
        if palette.rows.isEmpty {
            emptyText
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
                .accessibilityIdentifier("palette.empty")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(palette.rows.enumerated()), id: \.element.id) { index, row in
                            PaletteRowView(row: row, isSelected: index == palette.selection, cornerRadius: Chrome.panelRadius - rowInset)
                                .frame(height: rowHeight)
                                // Text on glass: a row that only faded would show through the one
                                // that moves up over it.
                                .transition(.disclosure)
                                .opacity(opacity(of: row))
                                .help(row.help ?? "")
                                .contentShape(.rect)
                                .onTapGesture { palette.activate(index) }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(row.spokenLabel)
                                .accessibilityAddTraits(index == palette.selection ? [.isButton, .isSelected] : .isButton)
                                .accessibilityIdentifier(row.accessibilityIdentifier)
                                .onContinuousHover { phase in
                                    if case .active = phase, pointer.hasMoved(), palette.selection != index { palette.selection = index }
                                }
                        }
                        if let rest = historyRest {
                            HistoryRestRow(rest: rest)
                                .frame(height: rowHeight)
                        }
                    }
                    .padding(.horizontal, rowInset)
                    // Only the panel height animates when the result count changes. Every keystroke
                    // brings different rows, so animating them makes rows cross each other, and the
                    // removed ones fade out below the panel as it shrinks. A deletion in History, or
                    // its undo, changes a single row and is the exception.
                    .motion(Motion.disclosure, value: palette.historyRowMoves)
                    .transaction { $0.animation = nil }
                }
                // No scroll bar, like Spotlight: the system's knob is near black in light mode and
                // sits heavy on the glass, and the selection already shows where in the list you are.
                // `.hidden` would still show it for anyone whose scroll bars are always on.
                .scrollIndicators(.never)
                // Margins and not padding on the rows: the arrow keys scroll the selected row to
                // the edge, and this keeps it clear of the fade there.
                .contentMargins(.vertical, rowInset, for: .scrollContent)
                .paletteEdgeFade()
                .frame(height: min(CGFloat(palette.rows.count + (historyRest == nil ? 0 : 1)), CGFloat(maxVisibleRows)) * rowHeight + rowInset * 2)
                .onChange(of: palette.selection) { _, selection in
                    guard palette.rows.indices.contains(selection) else { return }
                    proxy.scrollTo(palette.rows[selection].id)
                    // The arrow keys stop short of the line that would ask for more.
                    if isHistory, selection == palette.rows.count - 1 { palette.loadMoreHistory() }
                    // Rows are not focusable, so VoiceOver would not hear the arrow keys otherwise.
                    let row = palette.rows[selection]
                    CommandPaletteModel.announce([row.title, row.activity?.statusDescription].compactMap(\.self).joined(separator: ", "))
                }
                .onChange(of: palette.rows.first?.id) {
                    if let first = palette.rows.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyText: some View {
        if isHistory {
            let isBrowsing = palette.query.allSatisfy(\.isWhitespace)
            if palette.isLoadingHistory || (isBrowsing && historyRest == .more) {
                Text("Loading conversations")
                    .shimmer()
                    .modifier(LoadsMoreHistory(isActive: isBrowsing))
            } else if isBrowsing {
                Text("No earlier conversations in this worktree")
            } else {
                Text("No conversations match \u{201C}\(palette.query)\u{201D}")
            }
        } else if palette.mode == .branches {
            if let failure = palette.branchLoadFailure {
                Text(verbatim: failure)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
            } else if palette.isLoadingBranches {
                Text("Loading branches")
                    .shimmer()
            } else if palette.query.allSatisfy(\.isWhitespace) {
                Text("This repository has no branches yet")
            } else {
                Text("No branches match \u{201C}\(palette.query)\u{201D}")
            }
        } else if isArchive {
            if palette.query.allSatisfy(\.isWhitespace) {
                Text("Nothing is archived")
            } else {
                Text("Nothing in the archive matches \u{201C}\(palette.query)\u{201D}")
            }
        } else if palette.mode == .openFile, let failure = palette.filesFailure {
            Text(verbatim: failure)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
        } else {
            Text(emptyMessage)
        }
    }

    private var emptyMessage: String {
        if palette.isLoadingFiles { return String(localized: "Loading files…") }
        if palette.mode == .openFile, palette.query.isEmpty { return String(localized: "No files in this worktree") }
        return String(localized: "No results")
    }
}

/// A refused switch, shown under the branch list: a title, the reason, and the files in the way.
private struct BranchRefusalNotice: View {
    let refusal: BranchSwitchRefusal

    /// Past this many files the rest are only counted, to keep the panel short.
    private static let listedFiles = 3

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: refusal.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: refusal.explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                if !refusal.files.isEmpty {
                    files
                        .padding(.top, 4)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("palette.branches.failure")
    }

    private var files: some View {
        VStack(alignment: .leading, spacing: 3) {
            // git names a path once, so the path is a stable identity.
            ForEach(refusal.files.prefix(Self.listedFiles), id: \.self) { path in
                Label {
                    Text(verbatim: path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } icon: {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                }
            }
            let more = refusal.files.count - Self.listedFiles
            if more > 0 {
                Text("and \(more) more")
                    .foregroundStyle(.secondary)
                    .help(refusal.files.dropFirst(Self.listedFiles).joined(separator: "\n"))
            }
        }
        .font(.callout)
    }
}

/// Asks for the next page for as long as the view is on screen. A page can bring nothing for this
/// worktree, so having asked once is not enough.
private struct LoadsMoreHistory: ViewModifier {
    @Environment(CommandPaletteModel.self) private var palette
    var isActive = true

    func body(content: Content) -> some View {
        content.task(id: palette.isLoadingMoreHistory) {
            guard isActive, !palette.isLoadingMoreHistory else { return }
            // The rows of the last page push this out of sight, which ends the wait.
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return }
            palette.loadMoreHistory()
        }
    }
}

/// The end of History's list when there are more conversations than it shows. Not a row to select.
private struct HistoryRestRow: View {
    @Environment(CommandPaletteModel.self) private var palette
    let rest: CommandPaletteModel.HistoryRest

    var body: some View {
        Group {
            switch rest {
            case .more:
                Text("Loading more conversations")
                    .shimmer(isActive: palette.isLoadingMoreHistory)
                    .modifier(LoadsMoreHistory())
                    .accessibilityIdentifier("palette.history.more")
            case let .cut(agentName):
                Text("Older conversations aren't listed. Open a chat with \(agentName) to see them.")
                    .accessibilityIdentifier("palette.history.cut")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        // In line with the titles above.
        .padding(.leading, 40)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// History's line under the list: the keys, or a deletion Undo can take back, or what went wrong
/// with what to do about it. Always one line, so the panel does not jump.
private struct HistoryFooterLine: View {
    @Environment(CommandPaletteModel.self) private var palette
    let footer: CommandPaletteModel.HistoryFooter

    /// Which kind of line it is. The keys change with the selected row, and that should not fade.
    private var kind: Int {
        switch footer {
        case .hint: 0
        case .deleted: 1
        case .deletionFailed: 2
        case .loadFailed: 3
        case .needsAdapter: 4
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch footer {
            case let .hint(alternate):
                if let alternate {
                    Text("↩ to open  ·  ⌥↩ in \(alternate)  ·  ⌘⌫ to delete")
                        .foregroundStyle(.secondary)
                } else {
                    Text("↩ to open  ·  ⌘⌫ to delete")
                        .foregroundStyle(.secondary)
                }
            case let .deleted(title):
                Text("Deleted \u{201C}\(title)\u{201D}")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Button("Undo") { palette.undoDeletion() }
                    .buttonStyle(.link)
                    .help("Undo (\u{2318}Z)")
                    .accessibilityIdentifier("palette.history.undo")
            case let .deletionFailed(message):
                Text(verbatim: message)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
            case let .loadFailed(message, agentID):
                Text(verbatim: message)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                Button("Try Again") { palette.retryHistory(agentID: agentID) }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("palette.history.retry")
            case let .needsAdapter(agentName, agentID, isInstalling):
                Text("Install \(agentName)’s chat adapter to see its earlier conversations")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                if isInstalling {
                    Text("Installing…")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Install") { palette.installAdapter(agentID: agentID) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("palette.history.install")
                }
            }
        }
        // The rows follow the deletion a moment after this line, so it can't count on their animation.
        .motion(Motion.crossfade, value: kind)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("palette.history.footer")
        .onChange(of: footer) { _, footer in
            switch footer {
            case let .deletionFailed(message), let .loadFailed(message, _): CommandPaletteModel.announce(message)
            default: break
            }
        }
    }
}

/// Fades the rows out at an edge while more of them are cut off there, which is what says the list
/// goes on now that it has no scroll bar.
///
/// A mask, where the inspector's lists and the tab row lay their background color over the edge:
/// the panel is glass, so there is no one color to fade into.
private struct PaletteEdgeFade: ViewModifier {
    @State private var clipped = ClippedEdges()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let height: CGFloat = 24

    struct ClippedEdges: Equatable {
        var top = false
        var bottom = false
    }

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: ClippedEdges.self) { geometry in
                // Half a point of slack so rubber-banding and rounding do not flicker the fade.
                let top = geometry.contentOffset.y + geometry.contentInsets.top > 0.5
                let bottom = geometry.visibleRect.maxY < geometry.contentSize.height - 0.5
                return ClippedEdges(top: top, bottom: bottom)
            } action: { _, edges in
                withAnimation(reduceMotion ? nil : Motion.hover) { clipped = edges }
            }
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.black.opacity(clipped.top ? 0 : 1), .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.height)
                    Color.black
                    LinearGradient(colors: [.black, .black.opacity(clipped.bottom ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.height)
                }
            }
    }
}

private extension View {
    func paletteEdgeFade() -> some View {
        modifier(PaletteEdgeFade())
    }
}

private struct PaletteRowView: View {
    let row: PaletteRow
    let isSelected: Bool
    let cornerRadius: CGFloat

    var body: some View {
        HStack(spacing: 10) {
            Image(symbol: row.symbol)
                .frame(width: 20)
                .foregroundStyle(isSelected ? .primary : .secondary)
            Text.highlighting(row.title, matches: row.titleMatches, isSelected: isSelected)
                .lineLimit(1)
                .layoutPriority(1)
            if let subtitle = row.subtitle {
                Text.highlighting(subtitle, matches: row.subtitleMatches, isSelected: isSelected)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let activity = row.activity {
                StatusGlyph(activity: activity)
            }
            if let trailing = row.trailingText {
                Text(verbatim: trailing)
                    .font(.callout)
                    .shimmer(isActive: row.isWorking)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            if let hint = row.shortcutHint {
                ShortcutHint(hint)
            }
        }
        .padding(.horizontal, 10)
        // Without this the highlight only covers the text, not the whole row.
        .frame(maxHeight: .infinity)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.tint.opacity(0.22))
            }
        }
    }
}

/// Menu-style key glyphs: each key in its own fixed-width cell, so hints line
/// up down the list the way they do in a menu.
private struct ShortcutHint: View {
    let keys: [String]

    init(_ hint: String) {
        keys = hint.map(String.init)
    }

    var body: some View {
        HStack(spacing: 1) {
            // A shortcut never repeats a key, so the key itself is a stable identity.
            ForEach(keys, id: \.self) { key in
                Text(verbatim: key)
                    .frame(minWidth: 13)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: keys.joined()))
    }
}

// MARK: Text field

/// An AppKit text field rather than SwiftUI's, because the terminal underneath is an AppKit view that holds first
/// responder and SwiftUI's focus state does not reliably take it away.
private struct PaletteField: NSViewRepresentable {
    let placeholder: String
    let text: String
    /// `CommandPaletteModel.presentationCount`: a new value claims the keyboard again.
    let presentation: Int
    let onChange: (String) -> Void
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void
    /// Option-Return. Nil leaves it to the field.
    var onAlternateSubmit: (() -> Void)? = nil
    /// Command-Delete. Nil leaves it to the field, which deletes to the start of the line.
    var onDelete: (() -> Void)? = nil
    /// Brings back the deletion Command-Z is for.
    var undo: () -> Void = {}
    /// A deletion is waiting out its undo window, so Command-Z has something to undo.
    var canUndo = false

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusingTextField {
        let field = FocusingTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 20)
        field.lineBreakMode = .byTruncatingHead
        field.cell?.usesSingleLineMode = true
        field.delegate = context.coordinator
        field.setAccessibilityIdentifier("palette.query")
        return field
    }

    func updateNSView(_ field: FocusingTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.field = field
        field.presentation = presentation
        field.placeholderString = placeholder
        let isComposing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if field.stringValue != text, !isComposing { field.stringValue = text }
        if canUndo {
            coordinator.undoOffer.offer(named: String(localized: "Delete Conversation"), in: field)
        } else {
            coordinator.undoOffer.withdraw()
        }
    }

    static func dismantleNSView(_ field: FocusingTextField, coordinator: Coordinator) {
        coordinator.undoOffer.withdraw()
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteField
        weak var field: NSTextField?
        /// For the pending deletion.
        private(set) lazy var undoOffer = FieldUndoOffer { [weak self] in self?.parent.undo() }

        init(_ parent: PaletteField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.onChange(field.stringValue)
        }

        // Ctrl-P and Ctrl-N reach here as moveUp: and moveDown: through AppKit's default key bindings.
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            // Option-Return arrives as either, depending on the key bindings.
            case #selector(NSResponder.insertNewline(_:)) where NSApp.currentEvent?.modifierFlags.contains(.option) == true && parent.onAlternateSubmit != nil,
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)) where parent.onAlternateSubmit != nil:
                parent.onAlternateSubmit?()
            case #selector(NSResponder.deleteToBeginningOfLine(_:)) where parent.onDelete != nil:
                parent.onDelete?()
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel()
            // Tab would move first responder out of the field, and Escape would stop reaching it.
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): break
            default: return false
            }
            return true
        }
    }
}

final class FocusingTextField: NSTextField {
    /// `viewDidMoveToWindow` is not enough: reopened during its fade-out, the field never left the
    /// window, and the terminal already has the keyboard back.
    var presentation = 0 {
        didSet { if presentation != oldValue, window != nil { claimFocus(attempts: 4) } }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        claimFocus(attempts: 4)
    }

    /// Retries because the first attempt can race the terminal's own focus handling and SwiftUI's layout pass.
    private func claimFocus(attempts: Int) {
        Task { @MainActor [weak self] in
            guard let self, let window = self.window else { return }
            if self.currentEditor() == nil { window.makeFirstResponder(self) }
            guard attempts > 1 else { return }
            try? await Task.sleep(for: .milliseconds(40))
            if self.window != nil, self.currentEditor() == nil { self.claimFocus(attempts: attempts - 1) }
        }
    }
}

#if DEBUG
private func previewPalette(_ query: String) -> some View {
    let model = AppModel.preview()
    let window = model.activeWindow
    let actions = AppActions(model: model, pinnedWindow: window, updater: Updater(), openSettings: {})
    let commands = PaletteCommand.standard(model: model, actions: actions)
    window.palette.present(.goTo, in: window, commands: commands)
    window.palette.setQuery(query)
    return CommandPalette()
        .environment(window.palette)
        .previewEnvironment(model)
        .frame(width: 900, height: 600, alignment: .top)
        .background(.windowBackground)
}

#Preview("Empty Query") {
    previewPalette("")
}

#Preview("Results") {
    previewPalette("off")
}

#Preview("Results, Dark") {
    previewPalette("rev")
        .preferredColorScheme(.dark)
}

#Preview("Commands Only") {
    previewPalette(">split")
}

#Preview("No Results") {
    previewPalette("qwxz")
}

#Preview("Files, Machine Not Connected") {
    let model = AppModel.preview()
    let palette = model.activeWindow.palette
    palette.previewFiles(app: model, failure: "The machine isn't connected.")
    return CommandPalette()
        .environment(palette)
        .previewEnvironment(model)
        .frame(width: 900, height: 600, alignment: .top)
        .background(.windowBackground)
}

private func previewBranches(_ query: String = "", switchingTo: String? = nil, failure: String? = nil) -> some View {
    let model = AppModel.preview()
    let palette = model.activeWindow.palette
    palette.previewBranches(
        BranchList(
            current: "feat/offline-mode",
            local: ["main", "feat/offline-mode", "fix/login-crash", "release/2.0"],
            remote: ["origin/main", "origin/feat/sync-status", "origin/release/2.0"],
            elsewhere: ["fix/login-crash": PreviewFixtures.fixWorktree.path]
        ),
        in: model.activeWindow, query: query, switchingTo: switchingTo, failure: failure
    )
    return CommandPalette()
        .environment(palette)
        .previewEnvironment(model)
        .frame(width: 900, height: 600, alignment: .top)
        .background(.windowBackground)
}

#Preview("Branches") {
    previewBranches()
}

#Preview("Branches, Typing") {
    previewBranches("sync")
}

#Preview("Branches, Refused") {
    previewBranches(
        "main",
        failure: "Your local changes to the following files would be overwritten by checkout:\n\tSources/App/Sync.swift\nPlease commit your changes or stash them before you switch branches."
    )
}

#Preview("Branches, Refused, Many Files") {
    previewBranches(
        "main",
        failure: "Your local changes to the following files would be overwritten by checkout:\n    Sources/App/Sync.swift\n    Sources/App/Offline/Queue.swift\n    Sources/App/Offline/Store.swift\n    README.md\n    Package.swift\nPlease commit your changes or stash them before you switch branches."
    )
    .preferredColorScheme(.dark)
}

#Preview("Branches, Refused, Other Reason") {
    previewBranches("release/2.0", failure: "Invalid reference: release/2.0")
}

#Preview("Branches, Switching") {
    previewBranches("rel", switchingTo: "release/2.0")
        .preferredColorScheme(.dark)
}

private func previewHistory(hasMore: Bool = false, isCut: Bool = false) -> some View {
    func list(_ titles: [String], hoursAgo: Double) -> ChatHistory {
        let history = ChatHistory()
        let records = titles.enumerated().map { index, title in
            ChatHistory.Record(id: title, title: title, updatedAt: .now.addingTimeInterval(-3600 * (hoursAgo + Double(index) * 20)))
        }
        history.receive(records, hasMore: hasMore, isCut: isCut, replacing: true, at: .now)
        return history
    }
    let claude = list(["Fix the login screen's password field", "Explain the networking layer", "Profile the slow launch"], hoursAgo: 1)
    let codex = list(["Add retry with backoff to SessionStore", "Write tests for SessionStore expiry", "Plan the offline mode"], hoursAgo: 9)
    claude.openConversations = ["Explain the networking layer"]
    codex.runConversations = ["Plan the offline mode"]
    // As while the page is on its way.
    if hasMore { codex.beginLoading() }
    let model = AppModel.preview()
    let palette = model.activeWindow.palette
    palette.previewHistory([(ClaudeAdapter(), claude), (CodexAdapter(), codex)], in: model.activeWindow)
    return CommandPalette()
        .environment(palette)
        .previewEnvironment(model)
        .frame(width: 900, height: 600, alignment: .top)
        .background(.windowBackground)
}

#Preview("History") {
    previewHistory()
}

#Preview("History, More to Load") {
    previewHistory(hasMore: true)
}

#Preview("History, Older Not Listed") {
    previewHistory(isCut: true)
}

/// Two worktrees of Orbit and the Personal island in the archive, at different ages.
private func previewArchive(_ query: String = "", restoring: Bool = false) -> some View {
    var workspace = PreviewFixtures.workspace
    workspace.archiveWorktree(id: PreviewFixtures.fixWorktreeID, at: .now.addingTimeInterval(-3 * 86400))
    workspace.archiveWorktree(id: PreviewFixtures.featureWorktreeID, at: .now.addingTimeInterval(-2 * 3600))
    workspace.archiveIsland(id: PreviewFixtures.personalIslandID, at: .now.addingTimeInterval(-26 * 3600))
    let model = AppModel(preview: workspace, activities: PreviewFixtures.activities)
    if restoring { model.restoringWorktrees.insert(PreviewFixtures.featureWorktreeID) }
    let palette = CommandPaletteModel()
    palette.previewArchive(app: model, query: query, restoring: restoring ? PreviewFixtures.featureWorktree.displayName : nil)
    return CommandPalette()
        .environment(palette)
        .frame(width: 900, height: 600, alignment: .top)
        .background(.windowBackground)
}

#Preview("Archive") {
    previewArchive()
}

#Preview("Archive, Searching by Project") {
    previewArchive("orbit")
        .preferredColorScheme(.dark)
}

#Preview("Archive, Restoring") {
    previewArchive(restoring: true)
}

#Preview("Archive, No Matches") {
    previewArchive("qwxz")
}
#endif
