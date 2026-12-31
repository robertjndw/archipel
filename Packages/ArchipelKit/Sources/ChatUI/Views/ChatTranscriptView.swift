import ACPKit
import EditorUI
import SwiftUI
import UISupport

/// The conversation: a reading column that follows the newest content until the reader scrolls up.
struct ChatTranscriptView: View {
    let session: ChatSession
    let actions: ChatViewActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatGutter) private var gutter
    @Environment(\.contentZoom) private var zoom
    @State private var position: ScrollPosition
    @State private var isFollowing: Bool
    /// Whether the end is out of view. Waits for an opened row to settle: following is off for that
    /// long even when the end never leaves the pane, and the button would only flash.
    @State private var showsJumpButton: Bool
    /// Room kept free above the first row while the find bar floats there.
    @State private var topInset: CGFloat = 0
    /// Where the transcript is scrolled to and how tall its rows are, as last reported. Kept by
    /// reference: it changes with every scrolled point, and nothing drawn depends on it.
    @State private var scrolled: ScrollState
    /// Open tool calls and thoughts, by item id. Kept here rather than in the rows, which a lazy
    /// stack throws away and rebuilds as they scroll out and in.
    @State private var expanded: Set<String>
    /// Folds the reader closed that would otherwise open themselves, such as a group of subagents
    /// one of which waits on an answer.
    @State private var closedFolds: Set<String>
    /// The rows Find opened to show a hit. They close again when the search moves on, so a
    /// search does not leave the transcript longer than it found it.
    @State private var openedByFind: Set<String>
    @State private var selectionDelay = TextSelectionDelay()

    private nonisolated static let contentSpace = "chat.transcript.content"

    /// Starts where the reader left the chat; see `TranscriptReading`. Previews pass the items that
    /// start out open in `expanded`.
    init(session: ChatSession, actions: ChatViewActions, expanded: Set<String> = []) {
        self.session = session
        self.actions = actions
        let reading = session.viewState.reading
        _position = State(initialValue: reading.isFollowing ? ScrollPosition(edge: .bottom) : ScrollPosition())
        _isFollowing = State(initialValue: reading.isFollowing)
        _showsJumpButton = State(initialValue: !reading.isFollowing)
        _expanded = State(initialValue: expanded.union(reading.expanded))
        _closedFolds = State(initialValue: reading.closedFolds)
        _openedByFind = State(initialValue: reading.openedByFind)
        _scrolled = State(initialValue: ScrollState(isRestoring: !reading.isFollowing))
    }

    var body: some View {
        let items = session.transcript.items
        let rows = placedRows(openFolds: expanded)
        let rowIDs = rows.map(\.id)
        // A compaction under way says so in its own line, which would otherwise sit right above
        // a second line saying the same.
        let showsWorking = WorkingStatus.isShown(isAgentReplying: session.isAgentReplying, isAwaitingUser: session.isAwaitingUser)
            && !(rows.last?.row.isCompactionInProgress ?? false)
        let continuableStopID = continuableStopID(in: items)
        let find = session.viewState.find
        let request = FindRequest(find: find, transcript: session.transcript)
        let marks = FindMarks(find: find, rows: rows.map(\.row))

        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if session.isHistoryUnavailable {
                        EarlierMessagesNote()
                            .frame(maxWidth: .infinity)
                            .padding(.bottom, 20)
                    }
                    ForEach(rows) { placed in
                        ChatRowView(
                            row: placed.row,
                            expanded: placed.row.expandedIDs(in: expanded),
                            mark: marks.mark(for: placed.row),
                            offersContinue: placed.id == continuableStopID,
                            toggle: toggle,
                            toggleFold: toggleFold,
                            openFile: actions.openFile,
                            continueTurn: continueTurn,
                            cancelSubagent: cancelSubagent
                        )
                        .equatable()
                        .chatDetailIndent(placed.isInFold)
                        .padding(.top, placed.spacing)
                        // Find aims with these. Measured on the view the row's id names, room
                        // above included, in the content's own space, where scrolling changes
                        // nothing.
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.contentSpace)) } action: { frame in
                            scrolled.heights[placed.id] = frame.height
                            scrolled.tops[placed.id] = frame.minY
                        }
                        // A row that left the screen may be somewhere else when it comes back.
                        .onDisappear { scrolled.tops[placed.id] = nil }
                        .transition(transition(for: placed))
                    }
                    if let error = session.turnError {
                        TurnErrorView(message: error)
                            .padding(.top, 14)
                    }
                    if showsWorking {
                        WorkingStatusLine(
                            phrase: WorkingStatus.phrase(items: items, isCancelling: session.isCancelling),
                            anchor: session.viewState.turnClock.anchor
                        )
                        .padding(.top, ChatRow.statusSpacing(after: rows.last?.row))
                        // A new row fades in where this line was. If the line eased down it would
                        // overlap that row for the whole move, so it jumps out of the way.
                        .transaction(value: rowIDs) { $0.animation = nil }
                        .transition(workingLineTransition)
                    }
                }
                .chatColumn()
                .padding(.top, 20 + topInset)
                .padding(.bottom, 16)
                .coordinateSpace(.named(Self.contentSpace))
                // Keyed on which rows there are, so a new row eases in but text streaming into the last
                // row never animates: a layout animation per token would make the text swim. Their
                // number is not enough: two steps folding into one as a reply starts leaves it as it was.
                .animation(reduceMotion ? nil : Motion.disclosure, value: rowIDs)
                .animation(reduceMotion ? nil : Motion.hover, value: showsWorking)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            // Keep the end in place when the content height changes while following. A lazy stack
            // estimates the height of rows it has not built and corrects the estimate as it builds
            // the last ones. With a top anchor the scroll view was then no longer at the end and
            // built about ten rows above the viewport for nothing, every time a chat came on
            // screen.
            .defaultScrollAnchor(isFollowing ? .bottom : .top, for: .sizeChanges)
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollMetrics.self) { geometry in
                ScrollMetrics(
                    offset: geometry.contentOffset.y.rounded(),
                    contentHeight: geometry.contentSize.height.rounded(),
                    viewportHeight: geometry.containerSize.height.rounded()
                )
            } action: { old, new in
                scrolled.metrics = new
                // While a toggled row settles, the reported heights are intermediate and say
                // nothing about where the reader is. `toggle` decides once they are final.
                guard !scrolled.isRestoring else { return }
                let follows = scrolled.togglesInFlight > 0 ? isFollowing : ScrollFollowing.isFollowing(
                    was: isFollowing, old: old, new: new, byReader: scrolled.isReaderScrolling
                )
                if follows != isFollowing { isFollowing = follows }
                updateJumpButton()
                noteReadingPlace()
                // Content grew or the pane changed size (a permission card opening takes room from
                // below): stay on the last line. Without animation, or it would lag behind the text.
                // Not while Find scrolls to a hit: in its first frames that scroll is still within
                // reach of the end, and a reply streaming in would pull it straight back.
                let resized = new.contentHeight != old.contentHeight || new.viewportHeight != old.viewportHeight
                if follows, resized, new.distanceFromBottom > 0, scrolled.revealsInFlight == 0, scrolled.togglesInFlight == 0 {
                    if new.viewportHeight != old.viewportHeight {
                        // scrollTo(edge:) uses the viewport height from before the resize, and a
                        // card docking over the composer takes its room in several steps, so the
                        // last lines ended up under the card. Aim with the reported height instead
                        // and check again once the pane has its final one.
                        position.scrollTo(y: new.contentHeight - new.viewportHeight)
                        followEndOnceSettled()
                    } else {
                        position.scrollTo(edge: .bottom)
                    }
                }
            }
            // Not while momentum plays out: a flick to the end springs back up from past it, and a line that
            // arrives just then would make that look like the reader leaving.
            .onScrollPhaseChange { _, phase in scrolled.isReaderScrolling = phase == .tracking || phase == .interacting }
            // The initial anchor alone leaves a transcript that is only a little taller than the pane
            // at its top (seen on macOS 27.2), so the first position is set by hand as well. Never
            // animated, even when the transcript arrives inside an animated change such as the
            // chat fading in from its starting view.
            .onAppear {
                var instant = Transaction()
                instant.disablesAnimations = true
                withTransaction(instant) {
                    if scrolled.isRestoring { returnToReadingPlace(in: rows, with: proxy) } else { position.scrollTo(edge: .bottom) }
                }
            }
            .onChange(of: isFollowing) {
                updateJumpButton()
                noteReadingPlace()
            }
            .onChange(of: expanded) { session.viewState.reading.expanded = expanded }
            .onChange(of: closedFolds) { session.viewState.reading.closedFolds = closedFolds }
            .onChange(of: openedByFind) { session.viewState.reading.openedByFind = openedByFind }
            // Sending from the composer brings the reader back to the conversation's end, wherever
            // they were. A prompt sent some other way, such as the queue's next one going out at a
            // turn's end, only does while the reader follows: one who scrolled up stays put.
            .onChange(of: session.viewState.composerSends) { jumpToLatest(animated: false) }
            .onChange(of: userMessageCount(items)) { old, new in
                if new > old, isFollowing { jumpToLatest(animated: false) }
            }
            // Find reads the transcript here. With the bar closed the value never changes, so
            // nothing is compared or searched.
            .onChange(of: request, initial: true) { _, request in
                guard let request else { return }
                find.search(request.items, workingDirectory: session.configuration?.workingDirectory)
            }
            .onChange(of: find.revealRequests) {
                reveal(find.current, in: rows, with: proxy)
            }
            // A row elsewhere, such as the background work list, asked to see an item.
            .onChange(of: session.viewState.itemReveal) { _, request in
                guard let request else { return }
                reveal(ChatFindMatch(itemID: request.itemID, field: 0, occurrence: 0, isInDetails: false, position: 0, text: ""), in: rows, with: proxy)
            }
            .onChange(of: find.isPresented, initial: true) { old, isPresented in
                // The first call is for a tab that comes back with its bar open, not for a bar
                // that opens.
                makeRoomForFindBar(isPresented, animated: old != isPresented)
                // The row the search ended on stays open: it holds what was looked for.
                if !isPresented { openedByFind = [] }
            }
            .overlay(alignment: .bottom) {
                if showsJumpButton {
                    Button {
                        jumpToLatest(animated: true)
                    } label: {
                        Image(systemName: "arrow.down")
                            .fontWeight(.medium)
                            .zoomedFrame(width: 18, height: 18)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .help("Jump to Latest")
                    .accessibilityLabel("Jump to Latest")
                    .accessibilityIdentifier("chat.jumpToLatest")
                    .padding(.bottom, 10)
                    .transition(reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.8)))
                }
            }
            .animation(reduceMotion ? nil : Motion.hover, value: showsJumpButton)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Conversation")
            .accessibilityIdentifier("chat.transcript")
        }
        // Over the conversation rather than above it, the way glass bars float: the text goes
        // on under the bar, and only the conversation's very start rests below it.
        .overlay(alignment: .topTrailing) {
            if find.isPresented {
                ChatFindBar(find: find, close: { session.dismissFind() })
                    // Kept out of the zoom, like a browser's find bar: it stays the size of every
                    // other field in the app.
                    .environment(\.contentZoom, ContentZoom.actualSize)
                    .font(.body)
                    .padding(.top, 10)
                    .padding(.horizontal, gutter)
                    .transition(reduceMotion ? .crossfade : .opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
            }
        }
        .animation(reduceMotion ? nil : Motion.disclosure, value: find.isPresented)
        .environment(\.textSelectionDelay, selectionDelay)
    }

    /// Keeps the first rows clear of the find bar. Scrolled all the way up, or in a conversation
    /// shorter than the pane, the bar would cover the first prompt, which cannot be scrolled
    /// out from under it.
    private func makeRoomForFindBar(_ isPresented: Bool, animated: Bool) {
        let inset = isPresented ? ChatFindBar.height : 0
        guard inset != topInset else { return }
        // Nothing to keep in place before the scroll view has reported.
        guard animated, let metrics = scrolled.metrics else {
            topInset = inset
            return
        }
        guard let offset = ScrollFollowing.offset(keepingTextAt: metrics.offset, whenTopInsetChangesBy: inset - topInset) else {
            // At the conversation's very start, which is where one that fits the pane always
            // is, the text moves with the bar: down as it comes, back up as it goes.
            withAnimation(reduceMotion ? nil : Motion.disclosure) { topInset = inset }
            return
        }
        // Elsewhere the room opens above what is on screen. The position moves by the same
        // amount in the same step, without animation, so the text being read stays put.
        topInset = inset
        if isFollowing {
            position.scrollTo(edge: .bottom)
        } else {
            position.scrollTo(y: offset)
        }
    }

    private func placedRows(openFolds: Set<String>) -> [PlacedRow] {
        PlacedRow.place(
            ChatRow.rows(
                for: session.transcript, isTurnRunning: session.isAgentReplying, openFolds: openFolds, closedFolds: closedFolds,
                awaiting: session.subagentsAwaitingUser
            ),
            heights: scrolled.heights,
            zoom: zoom
        )
    }

    /// Brings the hit Find is on into view, opening what hides it first: the fold its step is
    /// in, and its row when the hit is in a thought or in a tool call's details.
    private func reveal(_ match: ChatFindMatch?, in rows: [PlacedRow], with proxy: ScrollViewProxy) {
        guard let match else { return }
        var rows = rows
        let fold = rows.lazy.compactMap(\.row.fold).first { $0.itemIDs.contains(match.itemID) }
        // Rows open and close here without animation: the scroll aims at where they will be.
        // Disabled rather than merely left out, or the stack's animation keyed on which rows
        // there are would ease a fold's steps in and out all the same.
        var instant = Transaction()
        instant.disablesAnimations = true
        // Rows the search opened and has moved out of close behind it.
        let left = openedByFind.subtracting([match.itemID, fold?.id].compactMap(\.self))
        var heightsChange = !left.isEmpty
        withTransaction(instant) {
            expanded.subtract(left)
            openedByFind.subtract(left)
        }
        if let fold, !fold.isOpen {
            isFollowing = false
            withTransaction(instant) {
                expanded.insert(fold.id)
                closedFolds.remove(fold.id)
                openedByFind.insert(fold.id)
            }
            heightsChange = true
        }
        // Folds that opened or closed changed which rows there are.
        if heightsChange { rows = placedRows(openFolds: expanded) }
        guard let target = ChatRow.scrollTarget(for: match, in: rows.map(\.row)) else { return }
        actions.userInteracted()
        if match.isInDetails, !expanded.contains(match.itemID) {
            // Following would pull the transcript back to its end the moment the row opens. If the
            // hit turns out to be at the end, the scroll view reports that and following resumes.
            isFollowing = false
            withTransaction(instant) {
                expanded.insert(match.itemID)
                openedByFind.insert(match.itemID)
            }
            heightsChange = true
        }
        let id = target.rowID
        let spacing = rows.first { $0.id == id }?.spacing ?? 0
        let animation: Animation? = reduceMotion ? nil : Motion.scroll
        func anchor(rowHeight: CGFloat?) -> UnitPoint {
            UnitPoint(x: 0.5, y: ChatRow.scrollAnchor(
                position: target.position, rowHeight: rowHeight,
                paneHeight: scrolled.metrics?.viewportHeight ?? 0, spacingAbove: spacing
            ))
        }
        scrolled.revealsInFlight += 1
        let heightsChanged = heightsChange
        // A step later, once the rows that opened and closed are laid out.
        Task { @MainActor in
            defer { scrolled.revealsInFlight -= 1 }
            var waitsForLayout = heightsChanged
            if !heightsChanged, let metrics = scrolled.metrics, let top = scrolled.tops[id], let height = scrolled.heights[id],
               ChatRow.isInView(top: top, height: height, metrics: metrics, covered: topInset > 0 ? topInset + 10 : 0)
            {
                return
            }
            if scrolled.heights[id] == nil {
                // The lazy stack never built this row, so there is no height to aim with. Jump
                // to where the hit is inside the pane whatever the height, which builds the row.
                proxy.scrollTo(id, anchor: anchor(rowHeight: nil))
                waitsForLayout = true
            }
            // Long enough for the rows to be laid out and to report.
            if waitsForLayout { try? await Task.sleep(for: .milliseconds(50)) }
            // The height a row reported before it opened, or while it was off screen, need not
            // be the one it has once the scroll brings it in. Then it is aimed at once more.
            for _ in 0..<2 {
                let height = scrolled.heights[id]
                withAnimation(animation) {
                    proxy.scrollTo(id, anchor: anchor(rowHeight: height))
                }
                // Until the scroll has come to rest; see where the transcript follows its end.
                try? await Task.sleep(for: .milliseconds(animation == nil ? 50 : 350))
                if scrolled.heights[id] == height { break }
            }
        }
    }

    /// Kept up to date while the transcript is on screen. By the time it goes away, the rows have
    /// gone first and taken their places with them.
    private func noteReadingPlace() {
        session.viewState.reading.isFollowing = isFollowing
        guard !isFollowing else {
            session.viewState.reading.anchor = nil
            return
        }
        guard let metrics = scrolled.metrics, metrics.viewportHeight > 0,
              let anchor = TranscriptReading.anchor(offset: metrics.offset, tops: scrolled.tops, heights: scrolled.heights)
        else { return }
        session.viewState.reading.anchor = anchor
    }

    /// A lazy stack only guesses how tall the rows above are, so the row is brought on screen first
    /// and then put where it was. Building the rows around it can move it again, until none are new.
    private func returnToReadingPlace(in rows: [PlacedRow], with proxy: ScrollViewProxy) {
        // Its step may have been folded away in the meantime, and the row is then the one holding it.
        guard let anchor = session.viewState.reading.anchor, let id = (rows.first { $0.id == anchor.rowID }
            ?? rows.first { $0.row.contains(itemID: anchor.rowID) || $0.row.fold?.itemIDs.contains(anchor.rowID) == true })?.id
        else {
            scrolled.isRestoring = false
            return jumpToLatest(animated: false)
        }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { proxy.scrollTo(id, anchor: .top) }
        Task { @MainActor in
            var stillFor = 0
            for _ in 0..<40 where stillFor < 3 {
                try? await Task.sleep(for: .milliseconds(10))
                guard let top = scrolled.tops[id], let metrics = scrolled.metrics else {
                    withTransaction(instant) { proxy.scrollTo(id, anchor: .top) }
                    continue
                }
                let offset = max(0, min(top + anchor.depth, metrics.contentHeight - metrics.viewportHeight))
                stillFor = abs(offset - metrics.offset) < 1 ? stillFor + 1 : 0
                if stillFor == 0 { withTransaction(instant) { position.scrollTo(y: offset) } }
            }
            scrolled.isRestoring = false
            updateJumpButton()
            noteReadingPlace()
        }
    }

    private func updateJumpButton() {
        guard isFollowing || scrolled.togglesInFlight == 0 else { return }
        let shows = !isFollowing && scrolled.metrics.map { $0.distanceFromBottom > ScrollFollowing.threshold } ?? true
        if shows != showsJumpButton { showsJumpButton = shows }
    }

    private func followEndOnceSettled() {
        scrolled.followCheck?.cancel()
        scrolled.followCheck = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, isFollowing, scrolled.revealsInFlight == 0, scrolled.togglesInFlight == 0 else { return }
            guard let metrics = scrolled.metrics, metrics.distanceFromBottom > 0 else { return }
            position.scrollTo(edge: .bottom)
        }
    }

    /// Quick to go: the error of a failed turn fades in on the same spot.
    private var workingLineTransition: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(insertion: .opacity, removal: .opacity.animation(.easeOut(duration: 0.08)))
    }

    private func transition(for placed: PlacedRow) -> AnyTransition {
        if reduceMotion { return .opacity }
        if let place = placed.reveal { return FoldStepReveal.transition(place) }
        // A row the lazy stack builds because something above it closed has nowhere to slide in
        // from: it appears at its final spot, which is still covered by what is closing. So it
        // waits until that is nearly gone.
        if scrolled.togglesInFlight > 0 { return .opacity.animation(.easeOut(duration: 0.15).delay(0.12)) }
        // A row leaves faster than the next one comes in, because both are drawn in the same spot.
        return .asymmetric(insertion: .opacity.combined(with: .offset(y: 6)), removal: .opacity.animation(.easeOut(duration: 0.08)))
    }

    private func toggle(_ id: String) {
        toggle(id, isOpen: expanded.contains(id))
    }

    /// A fold can be open without being in `expanded`, so it is turned from what it shows.
    private func toggleFold(_ fold: ActivityFold) {
        toggle(fold.id, isOpen: fold.isOpen)
    }

    private func toggle(_ id: String, isOpen: Bool) {
        // The opened content grows down from the clicked row, which should stay under the pointer.
        // Following would scroll it away by the opened height, off screen for a long diff.
        // Following resumes below if the end is still within reach.
        if !isOpen, isFollowing { isFollowing = false }
        scrolled.togglesInFlight += 1
        withAnimation(reduceMotion ? nil : Motion.disclosure) {
            FoldToggle.toggle(id, isOpen: isOpen, expanded: &expanded, closedFolds: &closedFolds)
        }
        // From here on the row is open or closed because the reader said so.
        openedByFind.remove(id)
        actions.userInteracted()
        // The lazy stack reports its new height in several steps, and not always in the same
        // direction. A scroll to the end issued in between overshoots when the content then
        // shrinks, and the scroll view bounces back. An intermediate height can also be within the
        // follow threshold when the final one is not. So following is decided after the rows have
        // settled, and the scroll is animated because nothing else is moving by then.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 50 : 250))
            scrolled.togglesInFlight -= 1
            guard scrolled.togglesInFlight == 0 else { return }
            if let metrics = scrolled.metrics, metrics.distanceFromBottom <= ScrollFollowing.threshold { isFollowing = true }
            updateJumpButton()
            guard isFollowing, let metrics = scrolled.metrics, metrics.distanceFromBottom > 0 else { return }
            withAnimation(reduceMotion ? nil : Motion.disclosure) {
                position.scrollTo(edge: .bottom)
            }
        }
    }

    /// The turn end line that can offer Continue: the last one, once nothing runs, and only while
    /// the conversation has not moved on past the turn it ends.
    private func continuableStopID(in items: [ChatItem]) -> String? {
        guard !session.isTurnRunning, session.phase.isReady,
              let reason = session.transcript.lastStopReason, reason == .maxTokens || reason == .maxTurnRequests,
              case let .turnStop(stop) = items.last(where: { if case .userMessage = $0 { true } else if case .turnStop = $0 { true } else { false } })
        else { return nil }
        return stop.id
    }

    private func continueTurn() {
        actions.userInteracted()
        if session.continueTurn() { jumpToLatest(animated: false) }
    }

    private func cancelSubagent(_ id: String) {
        actions.userInteracted()
        Task { await session.cancelSubagent(id) }
    }

    private func jumpToLatest(animated: Bool) {
        isFollowing = true
        withAnimation(animated && !reduceMotion ? Motion.scroll : nil) {
            position.scrollTo(edge: .bottom)
        }
    }

    private func userMessageCount(_ items: [ChatItem]) -> Int {
        items.count { if case .userMessage = $0 { true } else { false } }
    }
}

private final class ScrollState {
    /// Nil until the scroll view first reports.
    var metrics: ScrollMetrics?
    /// How tall each row was when it was last laid out, by row id. A row the lazy stack never
    /// built has none.
    var heights: [String: CGFloat] = [:]
    /// Where the rows on screen start, in the scrolled content.
    var tops: [String: CGFloat] = [:]
    /// Scrolls to a hit that have not finished yet.
    var revealsInFlight = 0
    /// Rows the reader opened or closed that are still animating.
    var togglesInFlight = 0
    /// The reader is scrolling by hand, momentum not included.
    var isReaderScrolling = false
    /// Until the transcript is back where the reader left it.
    var isRestoring: Bool
    /// See `followEndOnceSettled()`.
    var followCheck: Task<Void, Never>?

    init(isRestoring: Bool) { self.isRestoring = isRestoring }
}

/// A row with the room above it, which depends on the row before.
private struct PlacedRow: Identifiable {
    var row: ChatRow
    var spacing: CGFloat
    /// A step of an open fold, which is set in under the fold's line.
    var isInFold = false
    /// For a step of an open fold: its offset below the fold's line and the combined height of all
    /// steps, as far as that is known before layout.
    var reveal: FoldStepReveal.Place?

    var id: String { row.id }

    /// `heights` are the heights rows were last laid out with, for those that have been. The rest
    /// get a guess, scaled by `zoom` like the rows themselves.
    static func place(_ rows: [ChatRow], heights: [String: CGFloat] = [:], zoom: CGFloat = 1) -> [PlacedRow] {
        var placed: [PlacedRow] = []
        placed.reserveCapacity(rows.count)
        var foldSteps: Set<String> = []
        /// Steps of the fold currently being walked, and their height so far.
        var steps: Range<Int> = 0..<0
        var stepsHeight: CGFloat = 0
        func closeFold() {
            for index in steps { placed[index].reveal?.total = stepsHeight }
            steps = placed.count..<placed.count
            stepsHeight = 0
        }
        for row in rows {
            if let fold = row.fold { foldSteps = Set(fold.itemIDs) }
            // A thought's row and a tool group are both named after their first item.
            let isInFold = row.fold == nil && foldSteps.contains(row.id)
            if !isInFold { closeFold() }
            var next = PlacedRow(row: row, spacing: row.spacing(after: placed.last?.row), isInFold: isInFold)
            if isInFold {
                next.reveal = FoldStepReveal.Place(top: stepsHeight, total: 0)
                stepsHeight += heights[row.id] ?? next.spacing + row.closedHeight * zoom
                steps = steps.lowerBound..<placed.count + 1
            }
            placed.append(next)
        }
        closeFold()
        return placed
    }
}

/// Transition for a fold's steps: revealed from the top as the rows after the fold move down to
/// make room, and covered again as they move back up. The steps enter or leave the layout at once
/// while those rows are still moving, so with a plain fade the rows slide across the steps and text
/// overlaps.
///
/// The clip edge sits where the first row after the steps is, so as far down the steps as the
/// animation has come. Each step shows what it has above that edge.
private struct FoldStepReveal: ViewModifier, Animatable {
    struct Place: Equatable {
        /// From the first step's top to this one's.
        var top: CGFloat
        /// Combined height of the fold's steps.
        var total: CGFloat
    }

    var progress: CGFloat
    let place: Place

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        // At rest the step is not clipped at all: opening one of its calls can make it taller than
        // the height it was placed with.
        let shown = progress >= 1 ? 100_000 : max(0, place.total * progress - place.top)
        content
            // Wider than the step, for the hover fills that reach past the column's edges.
            .clipShape(Rectangle().size(width: 10_000, height: shown).offset(x: -100))
            .opacity(min(1, progress * 2))
    }

    static func transition(_ place: Place) -> AnyTransition {
        .modifier(active: FoldStepReveal(progress: 0, place: place), identity: FoldStepReveal(progress: 1, place: place))
    }
}

private extension ChatRow {
    /// Height of the row with nothing opened, at 100% zoom: one line for a thought, one per call.
    var closedHeight: CGFloat {
        switch self {
        case let .tools(_, calls, _, _): CGFloat(calls.count) * ChatMetrics.activityRowHeight
        case .user, .agent, .thought, .fold, .turnStop, .compaction, .question: ChatMetrics.activityRowHeight
        }
    }

    /// The open items that belong to this row, so a row is only redrawn for its own.
    var isCompactionInProgress: Bool {
        if case let .compaction(compaction) = self { compaction.status == .inProgress } else { false }
    }

    func expandedIDs(in expanded: Set<String>) -> Set<String> {
        guard !expanded.isEmpty else { return [] }
        switch self {
        case .user, .agent, .fold, .turnStop:
            return []
        case let .thought(message, _):
            return expanded.contains(message.id) ? [message.id] : []
        case let .question(question):
            return expanded.contains(question.id) ? [question.id] : []
        case let .compaction(compaction):
            return expanded.contains(compaction.id) ? [compaction.id] : []
        case let .tools(_, calls, _, _):
            return expanded.intersection(calls.map { ChatItem.toolCall($0).id })
        }
    }
}

/// What the transcript hands Find to search: the string and the items, or nothing while the
/// bar is closed or its field holds nothing to look for.
private struct FindRequest: Equatable {
    var query: String
    var items: [ChatItem]

    @MainActor
    init?(find: ChatFindModel, transcript: ChatTranscript) {
        guard find.isPresented, ChatFindSearch.isSearchable(find.query) else { return nil }
        query = find.query
        // As the conversation shows it: a subagent no call stands for is searched by its
        // stand-in. What subagents did is not in the conversation, so it is not searched either.
        items = transcript.presentation().items
    }
}

/// What Find marks in one row.
struct RowFindMark: Equatable {
    /// The search string, and the current hit when it is in this row's text.
    var highlight: TextHighlight
    /// The tool call the current hit is in, when it is one of this row's. Its line is marked as
    /// a whole besides the hit itself, which a title cut short or a detail scrolled out of its
    /// block may not show.
    var currentCall: String?

    /// What one call of the row marks in its text. A hit is told by the text it is in, and the
    /// calls of a run often read alike ("Read ChatView.swift" twice over), so only the call the
    /// search is on gets to show the current hit.
    func highlight(forCall id: String) -> TextHighlight {
        id == currentCall ? highlight : TextHighlight(query: highlight.query)
    }
}

/// Find's marks for the rows of one pass over the transcript.
struct FindMarks {
    private var query: String?
    private var current: ChatFindMatch?
    private var currentRowID: String?

    /// `query` is the string to mark, nil while there is none; `current` the hit the search is
    /// on among `rows`.
    init(query: String?, current: ChatFindMatch?, rows: [ChatRow]) {
        self.query = query
        guard query != nil, let current else { return }
        self.current = current
        currentRowID = rows.first { $0.contains(itemID: current.itemID) }?.id
    }

    /// `rows` is only asked for while there is a hit to place, which is rarely.
    @MainActor
    init(find: ChatFindModel, rows: @autoclosure () -> [ChatRow]) {
        guard find.isPresented, ChatFindSearch.isSearchable(find.query) else {
            self.init(query: nil, current: nil, rows: [])
            return
        }
        // The text is marked for the string as it is typed. Which hit is the current one is only
        // known for the string the last search answered.
        guard find.isUpToDate, let current = find.current else {
            self.init(query: find.query, current: nil, rows: [])
            return
        }
        self.init(query: find.query, current: current, rows: rows())
    }

    func mark(for row: ChatRow) -> RowFindMark? {
        guard let query else { return nil }
        guard let current, row.id == currentRowID else { return RowFindMark(highlight: TextHighlight(query: query)) }
        var mark = RowFindMark(highlight: TextHighlight(query: query))
        // A reply's fields are its Markdown pieces one for one, so the field says which of
        // several cells that read alike the hit is in. Other rows tell it by the text alone.
        let piece: Int? = switch row {
        case .agent, .compaction: current.field
        default: nil
        }
        mark.highlight.current = .init(text: current.text, occurrence: current.occurrence, piece: piece)
        if case .tools = row { mark.currentCall = current.itemID }
        return mark
    }
}

/// One transcript row. Equatable on what it shows, so while a reply streams in only the row that
/// grows is evaluated again; the closures never change what a row looks like.
private struct ChatRowView: View, Equatable {
    let row: ChatRow
    let expanded: Set<String>
    let mark: RowFindMark?
    /// For a turn's end line: whether it offers to go on, which only the last one can.
    var offersContinue = false
    let toggle: (String) -> Void
    let toggleFold: (ActivityFold) -> Void
    let openFile: (URL, Int?) -> Void
    var continueTurn: @MainActor () -> Void = {}
    var cancelSubagent: (String) -> Void = { _ in }

    nonisolated static func == (lhs: ChatRowView, rhs: ChatRowView) -> Bool {
        lhs.row == rhs.row && lhs.expanded == rhs.expanded && lhs.mark == rhs.mark && lhs.offersContinue == rhs.offersContinue
    }

    var body: some View {
        content
            // The text views below mark Find's hits themselves, each in its own text.
            .environment(\.textHighlight, mark?.highlight)
    }

    @ViewBuilder private var content: some View {
        switch row {
        case let .user(message):
            UserMessageView(message: message)
        case let .agent(message, isStreaming, endsTurn):
            AgentMessageView(message: message, isStreaming: isStreaming, showsCopyButton: endsTurn && !isStreaming)
        case let .thought(message, _):
            ThoughtRow(message: message, isExpanded: expanded.contains(message.id), toggle: { toggle(message.id) })
        case let .tools(_, calls, steps, subagents):
            ToolCallGroup(
                calls: calls, steps: steps, subagents: subagents, expanded: expanded, mark: mark,
                toggle: toggle, openFile: openFile, cancelSubagent: cancelSubagent
            )
        case let .fold(fold):
            ActivityFoldRow(fold: fold, toggle: { toggleFold(fold) })
        case let .turnStop(stop):
            TurnEndNote(reason: stop.reason, continueTurn: offersContinue ? continueTurn : nil)
        case let .compaction(compaction):
            CompactionDivider(compaction: compaction, isExpanded: expanded.contains(compaction.id), toggle: { toggle(compaction.id) })
        case let .question(question):
            QuestionRecordRow(record: question, isExpanded: expanded.contains(question.id), toggle: { toggle(question.id) })
        }
    }
}
