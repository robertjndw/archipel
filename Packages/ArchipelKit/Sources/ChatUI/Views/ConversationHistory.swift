import AppKit
import SwiftUI
import UISupport

/// When a conversation last changed, as the history shows it: "Just now", "5 minutes ago",
/// "Yesterday". Nothing for a conversation the agent gave no time for.
public enum HistoryTime {
    public static func text(for date: Date?, now: Date = .now) -> String {
        guard let date else { return "" }
        if now.timeIntervalSince(date) < 60 { return String(localized: "Just now") }
        let text = date.formatted(.relative(presentation: .named, unitsStyle: .wide))
        // "yesterday" stands alone in a column of times, where it reads as a label.
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

// MARK: Recent conversations

/// The latest few conversations under the welcome's composer, to carry on where the user left
/// off. No surface of its own: rows like the transcript's tool rows, under a small header.
///
/// The slot keeps its height from the moment the chat is ready, empty or not, so the composer
/// above it never moves when the list arrives; the rows fade in instead.
struct RecentConversations: View {
    let history: ChatViewActions.History
    /// The tab's own conversation, which is not "recent" to itself.
    let current: String?
    let showAll: @MainActor () -> Void
    /// How long a load may take before it is shown as one. A list read over the chat's open
    /// connection mostly arrives sooner, and a shimmer for a blink is only noise.
    var loadingDelay: Duration = .milliseconds(400)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isLoadingShown = false

    static let limit = 4
    private static let headerHeight: CGFloat = 22
    /// The rows, the header and room for Show All.
    static var height: CGFloat { headerHeight + CGFloat(limit + 1) * ChatMetrics.activityRowHeight }

    var body: some View {
        let model = history.model
        let entries = model.entries(current: current).filter { !$0.isCurrent }
        let isLoading = model.phase == .loading && !model.hasLoaded
        let isShown = !entries.isEmpty

        VStack(alignment: .leading, spacing: 0) {
            if isShown {
                header
                ForEach(entries.prefix(Self.limit)) { entry in
                    RecentConversationRow(entry: entry) { history.open(entry) }
                }
                if entries.count > Self.limit {
                    RecentRowButton(identifier: "chat.recents.showAll", action: showAll) {
                        Text("Show All")
                    }
                    .accessibilityHint("Opens the conversation history")
                }
            } else if isLoading && isLoadingShown {
                header
                Text("Loading conversations")
                    .shimmer()
                    .zoomedFont(.callout)
                    .zoomedFrame(height: ChatMetrics.activityRowHeight, alignment: .leading)
                    .accessibilityIdentifier("chat.recents.loading")
            }
        }
        .padding(.horizontal, Self.textInset)
        .zoomedFrame(height: Self.height, alignment: .top)
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(reduceMotion ? nil : Motion.disclosure, value: isShown)
        .animation(reduceMotion ? nil : Motion.hover, value: isLoadingShown)
        .task(id: isLoading) {
            guard isLoading else {
                isLoadingShown = false
                return
            }
            do {
                try await Task.sleep(for: loadingDelay)
            } catch {
                return
            }
            isLoadingShown = true
        }
        // The chat is ready when this appears, so its own connection can answer without
        // starting anything.
        .task { history.refresh(.welcome) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recent Conversations")
        .accessibilityIdentifier("chat.recents")
    }

    /// Where the composer's text starts, so the titles line up under it.
    static let textInset: CGFloat = 14

    private var header: some View {
        Text("Recent")
            .zoomedFont(.caption, weight: .medium)
            .foregroundStyle(.secondary)
            .zoomedFrame(height: Self.headerHeight, alignment: .bottomLeading)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
            .transition(.opacity)
    }
}

private struct RecentConversationRow: View {
    let entry: ChatHistory.Entry
    let open: @MainActor () -> Void

    var body: some View {
        let time = HistoryTime.text(for: entry.updatedAt)
        RecentRowButton(identifier: "chat.recents.row.\(entry.id)", action: open) {
            HStack(spacing: 10) {
                Text(verbatim: entry.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if entry.isInRun || entry.isOpenElsewhere {
                    Text(entry.isInRun ? "In a run" : "Open")
                        .foregroundStyle(.tertiary)
                }
                Text(verbatim: time)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .help(entry.title)
        .accessibilityLabel(entry.title)
        .accessibilityValue(ConversationAccessibility.value(time: time, entry: entry))
        .accessibilityHint(entry.isInRun ? "Shows the run" : entry.isOpenElsewhere ? "Shows the tab it is open in" : "Opens the conversation")
    }
}

/// A row under the welcome: text that brightens and a fill that reaches past it on both sides
/// while the pointer is over it, as tool rows in the transcript do.
private struct RecentRowButton<Label: View>: View {
    let identifier: String
    let action: @MainActor () -> Void
    @ViewBuilder let label: Label

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            label
                .foregroundStyle(isHovered ? .primary : .secondary)
                .zoomedFont(.callout)
                .zoomedFrame(height: ChatMetrics.activityRowHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
                .background {
                    RoundedRectangle(cornerRadius: ChatMetrics.blockRadius, style: .continuous)
                        .fill(.quinary)
                        .padding(.horizontal, -6)
                        .opacity(isHovered ? 1 : 0)
                }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : Motion.hover, value: isHovered)
        .accessibilityIdentifier(identifier)
    }
}

/// What VoiceOver says about a conversation besides its title.
enum ConversationAccessibility {
    static func value(time: String, entry: ChatHistory.Entry) -> String {
        var parts: [String] = []
        if !time.isEmpty { parts.append(time) }
        if entry.isCurrent { parts.append(String(localized: "open in this chat")) }
        if entry.isInRun {
            parts.append(String(localized: "used by a run"))
        } else if entry.isOpenElsewhere {
            parts.append(String(localized: "open in another tab"))
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: Panel

/// Every earlier conversation of the agent in this worktree, in a glass panel over the composer
/// where the command list opens, and as wide.
///
/// The keyboard moves into the panel's own search field, as it does in the model list: what is
/// typed filters by title, and Return and Esc must not reach the composer, where they would send
/// a message or stop the agent. Up and Down move, Return opens, Command-Delete deletes the
/// selected conversation, Command-Z brings it back while it can, and Esc closes and hands the
/// keyboard back to the composer. So does a click anywhere outside the field.
struct ConversationHistoryPanel: View {
    let history: ChatViewActions.History
    /// The tab's own conversation.
    let current: String?
    let close: @MainActor () -> Void
    /// Read by the field so a new request reaches it; the presentation keeps count of which
    /// were answered.
    var focusRequests = 0
    var takeFocusRequest: @MainActor () -> Bool = { false }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var selectedID: String?
    /// Counts moves made with the keyboard. The list scrolls to follow those, not the pointer.
    @State private var keyboardMoves = 0
    @State private var pointer = PointerLocation()

    static let rowHeight: CGFloat = 30
    static let inset: CGFloat = 6
    static let fieldHeight: CGFloat = 36
    static let footerHeight: CGFloat = 30
    static let minimumRows = 4
    static let maximumRows = 7
    private static let radius = ChatMetrics.surfaceRadius

    var body: some View {
        let model = history.model
        let all = model.entries(current: current)
        let entries = ChatHistory.filter(all, query: query)
        let selection = selectedIndex(in: entries)
        let footer = Footer(model: model)

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                HistorySearchField(
                    text: $query, focusRequests: focusRequests, takeFocusRequest: takeFocusRequest,
                    undo: { history.undoDelete() }, canUndo: model.pendingDeletion != nil
                ) { key in
                    handle(key, entries: entries, selection: selection)
                }
            }
            .padding(.horizontal, 14)
            .zoomedFrame(height: Self.fieldHeight)
            Divider()
                .frame(height: Self.dividerHeight)
            list(entries: entries, all: all, selection: selection)
                .zoomedFrame(height: listHeight(rows: all.count, hasFooter: footer != nil))
            if let footer {
                footerLine(footer)
                    .zoomedFrame(height: Self.footerHeight)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: Self.radius))
        .animation(reduceMotion ? nil : Motion.disclosure, value: footer)
        .animation(reduceMotion ? nil : Motion.disclosure, value: min(max(all.count, Self.minimumRows), Self.maximumRows))
        .onChange(of: query) {
            // Back to the top match, which is what Return should open after typing.
            selectedID = nil
            keyboardMoves += 1
        }
        // A search only sees the pages loaded so far.
        .onChange(of: model.shouldLoadMore(forQuery: query), initial: true) { _, should in
            if should { history.loadMore() }
        }
        .onChange(of: model.pendingDeletion) { old, new in
            if let new {
                ChatAnnouncement.post(String(localized: "Deleted \(new.title)"))
            } else if let old, model.records.contains(where: { $0.id == old.record.id }), !model.deleting.contains(old.record.id) {
                ChatAnnouncement.post(String(localized: "Restored \(old.title)"))
            }
        }
        .onChange(of: model.deletionError) { _, error in
            if let error { ChatAnnouncement.post(error) }
        }
        .onChange(of: selectedEntryAnnouncement(entries: entries, selection: selection)) { _, text in
            if let text { ChatAnnouncement.post(text) }
        }
        .task { history.refresh(.panel) }
        // Closing is what sends a deletion still waiting out its undo window.
        .onDisappear { model.commitPendingDeletion() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversation History")
        .accessibilityIdentifier("chat.history")
    }

    // MARK: List

    private func listHeight(rows: Int, hasFooter: Bool) -> CGFloat {
        let shown = min(max(rows, Self.minimumRows), Self.maximumRows)
        // The footer takes its room from the list, so the field above keeps its place.
        return CGFloat(shown) * Self.rowHeight + Self.inset * 2 - (hasFooter ? Self.footerHeight : 0)
    }

    /// Known without measuring, so the composer can place the panel above itself. `rows` counts
    /// the conversations before any search.
    static func height(rows: Int, zoom: CGFloat) -> CGFloat {
        let shown = min(max(rows, minimumRows), maximumRows)
        return (fieldHeight + CGFloat(shown) * rowHeight + inset * 2) * zoom + dividerHeight
    }

    static let dividerHeight: CGFloat = 1

    @ViewBuilder
    private func list(entries: [ChatHistory.Entry], all: [ChatHistory.Entry], selection: Int?) -> some View {
        let model = history.model
        if !all.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            HistoryRow(
                                entry: entry, isSelected: index == selection, canDelete: model.canDelete,
                                open: { open(entry) },
                                delete: { delete(entry, among: entries) },
                                hovered: {
                                    guard pointer.moved(to: NSEvent.mouseLocation) else { return }
                                    selectedID = entry.id
                                }
                            )
                            .zoomedFrame(height: Self.rowHeight)
                            .id(entry.id)
                            .transition(reduceMotion ? .fadeIn : .disclosure)
                        }
                        if model.hasMore {
                            // Asks for the next page as it scrolls into view.
                            Text("Loading more conversations")
                                .shimmer(isActive: model.phase == .loading)
                                .zoomedFont(.callout)
                                .padding(.horizontal, 8)
                                .zoomedFrame(height: Self.rowHeight)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .onAppear { if model.phase != .loading { history.loadMore() } }
                                .accessibilityIdentifier("chat.history.more")
                        }
                    }
                    .padding(Self.inset)
                    .animation(reduceMotion ? nil : Motion.disclosure, value: entries.map(\.id))
                }
                .overlay {
                    // Only once the search has stopped fetching pages: a match may be on the next.
                    if entries.isEmpty, model.phase != .loading, !model.shouldLoadMore(forQuery: query) {
                        placeholder(Text("No conversations match \u{201C}\(query)\u{201D}"))
                    }
                }
                .onChange(of: keyboardMoves) {
                    guard let selection, entries.indices.contains(selection) else { return }
                    proxy.scrollTo(entries[selection].id)
                }
            }
        } else if case let .failed(message) = model.phase {
            VStack(spacing: 6) {
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try Again") { history.refresh(.retry) }
                    .buttonStyle(.link)
                    .accessibilityIdentifier("chat.history.retry")
            }
            .zoomedFont(.callout)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("chat.history.error")
        } else if model.hasLoaded && model.phase != .loading {
            placeholder(Text("No earlier conversations in this worktree"))
                .accessibilityIdentifier("chat.history.empty")
        } else {
            placeholder(Text("Loading conversations").shimmer())
                .accessibilityIdentifier("chat.history.loading")
        }
    }

    private func placeholder(_ text: some View) -> some View {
        text
            .foregroundStyle(.secondary)
            .zoomedFont(.callout)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Footer

    /// The one line under the list: a deletion that can still be undone, or what went wrong.
    private enum Footer: Equatable {
        case deleted(String)
        case deletionFailed(String)
        case loadFailed(String)

        @MainActor init?(model: ChatHistory) {
            if let pending = model.pendingDeletion {
                self = .deleted(pending.title)
            } else if let error = model.deletionError {
                self = .deletionFailed(error)
            } else if case let .failed(message) = model.phase, model.hasLoaded, !model.records.isEmpty {
                // With nothing to show, the list area says it, with Try Again.
                self = .loadFailed(message)
            } else {
                return nil
            }
        }
    }

    private func footerLine(_ footer: Footer) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            switch footer {
            case let .deleted(title):
                Text("Deleted \u{201C}\(title)\u{201D}")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Button("Undo") { history.undoDelete() }
                    .buttonStyle(.link)
                    .help("Undo (\u{2318}Z)")
                    .accessibilityIdentifier("chat.history.undo")
            case let .deletionFailed(message), let .loadFailed(message):
                Text(verbatim: message)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
                if case .loadFailed = footer {
                    Button("Try Again") { history.refresh(.retry) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("chat.history.retry")
                }
            }
            Spacer(minLength: 0)
        }
        .zoomedFont(.callout)
        .padding(.horizontal, 14)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.history.footer")
    }

    // MARK: Keys

    private func selectedIndex(in entries: [ChatHistory.Entry]) -> Int? {
        guard !entries.isEmpty else { return nil }
        if let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }) { return index }
        return 0
    }

    private func handle(_ key: HistorySearchField.Key, entries: [ChatHistory.Entry], selection: Int?) {
        switch key {
        case let .move(step):
            guard !entries.isEmpty else { return }
            let index = CompletionSelection.index(selection ?? 0, movedBy: step, count: entries.count)
            selectedID = entries[index].id
            keyboardMoves += 1
        case .open:
            if let selection { open(entries[selection]) }
        case .delete:
            if let selection { delete(entries[selection], among: entries) }
        case .close:
            close()
        }
    }

    private func open(_ entry: ChatHistory.Entry) {
        close()
        history.open(entry)
    }

    /// Nothing at all for a conversation open in a tab: no deletion, and no beep either.
    private func delete(_ entry: ChatHistory.Entry, among entries: [ChatHistory.Entry]) {
        guard history.model.canDelete, !entry.isOpen, let index = entries.firstIndex(of: entry) else { return }
        // The selection moves on to the row that slides up into the deleted one's place.
        let rest = entries.filter { $0.id != entry.id }
        selectedID = rest.isEmpty ? nil : rest[min(index, rest.count - 1)].id
        history.delete(entry)
    }

    private func selectedEntryAnnouncement(entries: [ChatHistory.Entry], selection: Int?) -> String? {
        guard let selection, entries.indices.contains(selection) else { return nil }
        let entry = entries[selection]
        let value = ConversationAccessibility.value(time: HistoryTime.text(for: entry.updatedAt), entry: entry)
        let place = String(localized: "\(selection + 1) of \(entries.count)")
        return [entry.title, value, place].filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// One conversation in the panel: a checkmark for the tab's own, the title, "Open" for one in
/// another tab or "In a run", when it last changed, and a trash button on the selected row.
private struct HistoryRow: View {
    let entry: ChatHistory.Entry
    let isSelected: Bool
    let canDelete: Bool
    let open: @MainActor () -> Void
    let delete: @MainActor () -> Void
    let hovered: @MainActor () -> Void

    private static let checkWidth: CGFloat = 12
    private static let radius = CornerRadius.concentric(ChatMetrics.surfaceRadius, inset: ConversationHistoryPanel.inset)

    private var isDeletable: Bool { canDelete && !entry.isOpen }

    var body: some View {
        let time = HistoryTime.text(for: entry.updatedAt)
        HStack(spacing: 0) {
            Button(action: open) {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark")
                        .zoomedFont(.caption, weight: .semibold)
                        .zoomedFrame(width: Self.checkWidth)
                        .opacity(entry.isCurrent ? 1 : 0)
                        .accessibilityHidden(true)
                    Text(verbatim: entry.title)
                        .foregroundStyle(entry.hasTitle ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    Spacer(minLength: 10)
                    if entry.isInRun || entry.isOpenElsewhere {
                        Text(entry.isInRun ? "In a run" : "Open")
                            .foregroundStyle(.tertiary)
                            .padding(.trailing, 4)
                    }
                    Text(verbatim: time)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(entry.title)
            .accessibilityLabel(entry.title)
            .accessibilityValue(ConversationAccessibility.value(time: time, entry: entry))
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .modifier(DeleteAction(isAvailable: isDeletable, delete: delete))
            .accessibilityIdentifier("chat.history.row.\(entry.id)")

            // Its column is always there, so the times stay in one line whichever row is selected.
            Button("Delete Conversation", systemImage: "trash", action: delete)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .zoomedFont(.caption)
                .foregroundStyle(.secondary)
                .zoomedFrame(width: 26)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .opacity(isDeletable && isSelected ? 1 : 0)
                .allowsHitTesting(isDeletable && isSelected)
                .help("Delete Conversation (\u{2318}\u{232B})")
                // The row offers it as an action, for every row it applies to.
                .accessibilityHidden(true)
                .accessibilityIdentifier("chat.history.delete")
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
                    .fill(.tint.opacity(0.22))
            }
        }
        // Continuous, so a nudge of the pointer takes the selection back from the keyboard.
        .onContinuousHover { phase in
            if case .active = phase { hovered() }
        }
    }
}

private struct DeleteAction: ViewModifier {
    let isAvailable: Bool
    let delete: @MainActor () -> Void

    func body(content: Content) -> some View {
        if isAvailable {
            content
                .accessibilityAction(named: "Delete Conversation", delete)
                .contextMenu {
                    Button("Delete Conversation", systemImage: "trash", role: .destructive, action: delete)
                }
        } else {
            content
        }
    }
}

// MARK: Placement

extension View {
    /// The history panel over the top edge of the view, which is the composer: where the command
    /// list opens, and as wide.
    func conversationHistoryPanel(session: ChatSession, actions: ChatViewActions) -> some View {
        modifier(ConversationHistoryOverlay(session: session, actions: actions))
    }
}

private struct ConversationHistoryOverlay: ViewModifier {
    let session: ChatSession
    let actions: ChatViewActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.contentZoom) private var zoom

    func body(content: Content) -> some View {
        let presentation = session.viewState.history
        let history = actions.history.flatMap { $0.model.isSupported && session.offersHistory ? $0 : nil }
        let isShown = presentation.isPresented && history != nil
        content
            .overlay(alignment: .top) {
                if isShown, let history {
                    let rows = history.model.entries(current: session.agentSessionID).count
                    ConversationHistoryPanel(
                        history: history, current: session.agentSessionID, close: { session.dismissHistory() },
                        focusRequests: presentation.focusRequests, takeFocusRequest: { presentation.takeFocusRequest() }
                    )
                    // Above the composer without taking room, as the command list sits.
                    .offset(y: -(ConversationHistoryPanel.height(rows: rows, zoom: zoom) + 8))
                    .transition(reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.98, anchor: .bottom)))
                }
            }
            .animation(reduceMotion ? nil : Motion.disclosure, value: isShown)
            // A panel that went away by itself, because the agent turned out not to list
            // conversations, must not leave the keyboard nowhere.
            .onChange(of: isShown) { _, shown in
                if !shown, presentation.isPresented { session.dismissHistory() }
            }
    }
}

// MARK: Search field

/// The panel's search field. An AppKit field like Find's, because the panel needs Return, Esc,
/// the arrows and Command-Delete as the field editor reports them, after an input method had its
/// turn, and none of them may reach the composer.
private struct HistorySearchField: NSViewRepresentable {
    enum Key: Equatable {
        case move(Int)
        case open
        case delete
        case close
    }

    @Binding var text: String
    let focusRequests: Int
    let takeFocusRequest: @MainActor () -> Bool
    /// Brings back the deletion Command-Z is for.
    let undo: @MainActor () -> Void
    /// A deletion is waiting out its undo window, so Command-Z has something to undo.
    let canUndo: Bool
    let perform: @MainActor (Key) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.placeholderString = String(localized: "Search Conversations")
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.setAccessibilityLabel(String(localized: "Search Conversations"))
        field.setAccessibilityIdentifier("chat.history.search")
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.field = field
        if field.stringValue != text { field.stringValue = text }
        coordinator.offerUndo(canUndo)
        guard takeFocusRequest() else { return }
        // A step later: a field that was only just made is not in its window yet, and a command
        // palette that sent the request is still handing the keyboard back.
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.offerUndo(false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextField, context: Context) -> CGSize? {
        let height = nsView.intrinsicContentSize.height
        guard let width = proposal.width, width.isFinite else { return CGSize(width: 200, height: height) }
        return CGSize(width: width, height: height)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HistorySearchField
        weak var field: NSTextField?
        /// The undo manager the deletion was registered with, to take it off again.
        private weak var registeredWith: UndoManager?

        init(_ parent: HistorySearchField) {
            self.parent = parent
        }

        /// Command-Z goes to the field editor, which hands it to the window's undo manager. The
        /// pending deletion is put there for as long as it can be undone, on top of whatever the
        /// user typed into the field before it, so Undo takes back the latest thing either way.
        func offerUndo(_ isOffered: Bool) {
            if isOffered {
                guard registeredWith == nil, let manager = field?.window?.undoManager else { return }
                manager.registerUndo(withTarget: self) { coordinator in
                    coordinator.registeredWith = nil
                    coordinator.parent.undo()
                }
                manager.setActionName(String(localized: "Delete Conversation"))
                registeredWith = manager
            } else if let manager = registeredWith {
                manager.removeAllActions(withTarget: self)
                registeredWith = nil
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        /// The keyboard went elsewhere, such as into the composer: the panel goes with it, as a
        /// popover would.
        func controlTextDidEndEditing(_ notification: Notification) {
            parent.perform(.close)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch NSStringFromSelector(selector) {
            case "moveUp:": parent.perform(.move(-1))
            case "moveDown:": parent.perform(.move(1))
            case "insertNewline:", "insertLineBreak:", "insertNewlineIgnoringFieldEditor:": parent.perform(.open)
            case "cancelOperation:": parent.perform(.close)
            case "deleteToBeginningOfLine:": parent.perform(.delete)
            default: return false
            }
            return true
        }
    }
}

// MARK: Previews

#if DEBUG
extension ChatHistory {
    /// Conversations of the sample project, newest first, for previews.
    static func preview(
        count: Int = 9, phase: Phase? = nil, open: Set<String> = ["c3"], pendingDeletion: String? = nil, hasMore: Bool = false
    ) -> ChatHistory {
        let titles = [
            "Fix the login screen's password field", "Add retry with backoff to SessionStore",
            "Why does CI fail on the release branch?", "Rename LoginViewModel's published properties",
            "Write tests for SessionStore expiry", "Explain the networking layer",
            "Bump the minimum deployment target and fix the warnings that come with it",
            "", "Profile the slow launch",
        ]
        let now = Date.now
        let offsets: [TimeInterval] = [40, 60 * 12, 60 * 60 * 2, 60 * 60 * 26, 60 * 60 * 24 * 3, 60 * 60 * 24 * 6, 60 * 60 * 24 * 12, 60 * 60 * 24 * 30, 60 * 60 * 24 * 70]
        let history = ChatHistory(undoWindow: .seconds(3600))
        let records = (0..<min(count, titles.count)).map { index in
            Record(id: "c\(index)", title: titles[index].isEmpty ? nil : titles[index], updatedAt: now.addingTimeInterval(-offsets[index]))
        }
        if count > 0 || phase == nil {
            history.receive(records, hasMore: hasMore, replacing: true, at: .now)
        }
        history.openConversations = open
        history.runConversations = ["c5"]
        if let pendingDeletion { history.delete(pendingDeletion) }
        switch phase {
        case .loading?: history.beginLoading()
        case let .failed(message)?: history.fail(.message(message))
        case .idle?, nil: break
        }
        return history
    }
}

extension ChatViewActions.History {
    static func preview(_ model: ChatHistory) -> Self {
        Self(model: model, refresh: { _ in }, loadMore: {}, open: { _ in })
    }
}

private struct PanelPreview: View {
    let model: ChatHistory
    var current: String? = "c1"

    var body: some View {
        VStack {
            Spacer()
            ConversationHistoryPanel(history: .preview(model), current: current, close: {})
        }
        .padding(24)
        .frame(width: 560, height: 360)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

#Preview("History Panel") {
    PanelPreview(model: .preview())
}

#Preview("History Panel, Dark") {
    PanelPreview(model: .preview())
        .preferredColorScheme(.dark)
}

#Preview("History Panel, Loading") {
    PanelPreview(model: .preview(count: 0, phase: .loading))
}

#Preview("History Panel, Loading, Dark") {
    PanelPreview(model: .preview(count: 0, phase: .loading))
        .preferredColorScheme(.dark)
}

#Preview("History Panel, Empty") {
    PanelPreview(model: .preview(count: 0))
}

#Preview("History Panel, Empty, Dark") {
    PanelPreview(model: .preview(count: 0))
        .preferredColorScheme(.dark)
}

#Preview("History Panel, Error") {
    PanelPreview(model: .preview(count: 0, phase: .failed("Sign in to Claude Code to see earlier conversations.")))
}

#Preview("History Panel, Error, Dark") {
    PanelPreview(model: .preview(count: 0, phase: .failed("Sign in to Claude Code to see earlier conversations.")))
        .preferredColorScheme(.dark)
}

#Preview("History Panel, Undo") {
    PanelPreview(model: .preview(pendingDeletion: "c4"))
}

#Preview("History Panel, Undo, Dark") {
    PanelPreview(model: .preview(pendingDeletion: "c4"))
        .preferredColorScheme(.dark)
}

private struct RecentsPreview: View {
    let model: ChatHistory

    var body: some View {
        RecentConversations(history: .preview(model), current: nil, showAll: {}, loadingDelay: .zero)
            .frame(width: 560)
            .padding(24)
            .background(Color(nsColor: .textBackgroundColor))
    }
}

#Preview("Recent Conversations") {
    RecentsPreview(model: .preview())
}

#Preview("Recent Conversations, Dark") {
    RecentsPreview(model: .preview())
        .preferredColorScheme(.dark)
}

#Preview("Recent Conversations, Loading") {
    RecentsPreview(model: .preview(count: 0, phase: .loading))
}

#Preview("Recent Conversations, Loading, Dark") {
    RecentsPreview(model: .preview(count: 0, phase: .loading))
        .preferredColorScheme(.dark)
}

@MainActor private func welcomePreview(_ model: ChatHistory) -> some View {
    let session = ChatSession.preview(.empty)
    return ChatView(session: session, actions: ChatViewActions(history: .preview(model)))
        .frame(width: 900, height: 640)
}

#Preview("Welcome with Recent Conversations") {
    welcomePreview(.preview())
}

#Preview("Welcome with Recent Conversations, Dark") {
    welcomePreview(.preview())
        .preferredColorScheme(.dark)
}

#Preview("Welcome with History Open") {
    let session = ChatSession.preview(.empty)
    session.showHistory()
    return ChatView(session: session, actions: ChatViewActions(history: .preview(.preview())))
        .frame(width: 900, height: 640)
}

#Preview("Welcome with History Open, Dark") {
    let session = ChatSession.preview(.empty)
    session.showHistory()
    return ChatView(session: session, actions: ChatViewActions(history: .preview(.preview())))
        .frame(width: 900, height: 640)
        .preferredColorScheme(.dark)
}
#endif
