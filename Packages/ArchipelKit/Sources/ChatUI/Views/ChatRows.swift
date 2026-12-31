import ACPKit
import Foundation

/// One row of the transcript as it is drawn. Consecutive tool calls share a row, so a run of ten
/// reads is one quiet block instead of ten separate things.
enum ChatRow: Identifiable, Equatable, Sendable {
    case user(ChatMessage)
    /// `endsTurn` marks the reply the turn closed with, which is the one worth a Copy button.
    case agent(ChatMessage, isStreaming: Bool, endsTurn: Bool)
    case thought(ChatMessage, isStreaming: Bool)
    /// `steps` holds what the subagents among `calls` did, by the call that started each, and
    /// `subagents` how each of them stands.
    case tools(id: String, calls: [ToolCall], steps: [String: [ToolCall]] = [:], subagents: SubagentLookup = SubagentLookup())
    /// The line that stands for a finished stretch of tool calls and thoughts. While the fold
    /// is open its steps follow as rows of their own.
    case fold(ActivityFold)
    case turnStop(ChatTurnStop)
    case compaction(ChatCompaction)
    case question(ChatQuestionRecord)

    /// Stable while the row grows: a tool group is named after its first call.
    var id: String {
        switch self {
        case let .user(message), let .agent(message, _, _), let .thought(message, _): message.id
        case let .tools(id, _, _, _): id
        case let .fold(fold): fold.id
        case let .turnStop(stop): stop.id
        case let .compaction(compaction): compaction.id
        case let .question(question): question.id
        }
    }

    var fold: ActivityFold? {
        if case let .fold(fold) = self { fold } else { nil }
    }

    /// `openFolds` names the folds the reader opened, whose steps are rows again, and
    /// `closedFolds` those they closed that would open themselves.
    static func rows(for items: [ChatItem], isTurnRunning: Bool, openFolds: Set<String> = [], closedFolds: Set<String> = []) -> [ChatRow] {
        let (items, steps) = mainItems(of: items)
        var lookup = SubagentLookup()
        for case let .toolCall(call) in items where call.startsSubagent {
            lookup.statuses[call.toolCallId] = SubagentStatus(call: call)
        }
        return rows(main: items, steps: steps, subagents: lookup, isTurnRunning: isTurnRunning, openFolds: openFolds, closedFolds: closedFolds)
    }

    /// The rows of the whole transcript, subagents the protocol exposes included: each shows
    /// under the call that links to it, or a stand-in call where it was announced. `awaiting`
    /// names the subagents with a request open.
    static func rows(
        for transcript: ChatTranscript, isTurnRunning: Bool, openFolds: Set<String> = [], closedFolds: Set<String> = [], awaiting: Set<String> = []
    ) -> [ChatRow] {
        let (items, steps) = transcript.presentation()
        let stepCalls = steps.mapValues { $0.compactMap(\.toolCallValue) }
        let lookup = transcript.subagentLookup(for: items, steps: stepCalls, awaiting: awaiting)
        return rows(main: items, steps: stepCalls, subagents: lookup, isTurnRunning: isTurnRunning, openFolds: openFolds, closedFolds: closedFolds)
    }

    private static func rows(
        main items: [ChatItem], steps: [String: [ToolCall]], subagents: SubagentLookup, isTurnRunning: Bool, openFolds: Set<String>,
        closedFolds: Set<String>
    ) -> [ChatRow] {
        var rows: [ChatRow] = []
        rows.reserveCapacity(items.count)
        // The activity a running turn ends on is still being added to, and is shown in full:
        // it folds once the agent says something after it or the turn is over. Deciding by
        // stretch instead would fold lines and unfold them again as calls start and finish.
        let liveStart = isTurnRunning ? (items.lastIndex { $0.isSpoken }.map { $0 + 1 } ?? 0) : items.count
        let streamingID = isTurnRunning ? items.last?.id : nil
        /// The steps since the last row that could not go into a fold.
        var stretch: [ChatItem] = []
        /// The current run of tool calls. Added as one row when the run ends, because growing the last row
        /// call by call copies all earlier calls each time.
        var group = ToolGroup()

        func endGroup() {
            guard let row = group.row else { return }
            rows.append(row)
            group = ToolGroup()
        }

        func append(_ row: ChatRow) {
            endGroup()
            rows.append(row)
        }

        func appendActivity(_ item: ChatItem) {
            switch item {
            case let .agentThought(message):
                append(.thought(message, isStreaming: item.id == streamingID))
            case let .toolCall(call):
                if group.calls.isEmpty { group.id = item.id }
                group.calls.append(call)
                if let own = steps[call.toolCallId] { group.steps[call.toolCallId] = own }
                if let status = subagents.statuses[call.toolCallId] { group.subagents.statuses[call.toolCallId] = status }
                for (id, reference) in subagents.references(of: call) { group.subagents.references[id] = reference }
            case .userMessage, .agentMessage, .turnStop, .compaction, .question:
                break
            }
        }

        /// Adds the steps of an open fold. The next call starts a new group instead of joining the fold's
        /// last one.
        func appendSteps(_ items: [ChatItem]) {
            items.forEach(appendActivity)
            endGroup()
        }

        func flushStretch() {
            guard !stretch.isEmpty else { return }
            defer { stretch = [] }
            guard stretch.count >= ActivityFold.minimumSteps else {
                stretch.forEach(appendActivity)
                return
            }
            let fold = ActivityFold(items: stretch, isOpen: openFolds.contains(ActivityFold.id(firstItemID: stretch[0].id)))
            append(.fold(fold))
            if fold.isOpen { appendSteps(stretch) }
        }

        /// Subagents started side by side, from `start` on: their indices, which may skip
        /// replies with nothing in them. Empty unless there are enough to fold.
        func subagentRun(from start: Int) -> [Int] {
            var run: [Int] = []
            var index = start
            while index < items.count {
                let item = items[index]
                if let call = item.toolCallValue, subagents.statuses[call.toolCallId] != nil {
                    run.append(index)
                } else if case .agentMessage = item, !item.isSpoken {
                    // Not on the page, so not between them either.
                } else {
                    break
                }
                index += 1
            }
            return run.count >= SubagentGroup.minimumCount ? run : []
        }

        var index = 0
        while index < items.count {
            let item = items[index]
            defer { index += 1 }
            let isLast = index == items.count - 1
            // A subagent stays on the page like an edit does, whatever its call looks like.
            let isSubagent = item.toolCallValue.map { subagents.statuses[$0.toolCallId] != nil } ?? false
            if index < liveStart, !isSubagent, ActivityFold.canHold(item) {
                stretch.append(item)
                continue
            }
            if isSubagent {
                let run = subagentRun(from: index)
                if !run.isEmpty {
                    flushStretch()
                    let members = run.map { items[$0] }
                    let phases = members.compactMap { $0.toolCallValue.flatMap { subagents.statuses[$0.toolCallId]?.phase } }
                    let foldID = ActivityFold.id(firstItemID: item.id)
                    let fold = ActivityFold(
                        subagents: members, phases: phases, openedByReader: openFolds.contains(foldID), closedByReader: closedFolds.contains(foldID)
                    )
                    append(.fold(fold))
                    if fold.isOpen { appendSteps(members) }
                    index = run[run.count - 1]
                    continue
                }
            }
            switch item {
            case let .userMessage(message):
                flushStretch()
                append(.user(message))
            case let .agentMessage(message):
                // An empty message is not on the page, so it does not end a stretch either.
                guard item.isSpoken else { continue }
                flushStretch()
                // The line a stopped turn ends on goes under its reply, which still ends the turn.
                let next = items[(index + 1)...].first { if case .turnStop = $0 { false } else { true } }
                let nextIsPrompt = if case .userMessage = next { true } else { false }
                append(.agent(message, isStreaming: isLast && isTurnRunning, endsTurn: nextIsPrompt || (next == nil && !isTurnRunning)))
            case .agentThought, .toolCall:
                flushStretch()
                appendActivity(item)
            case let .turnStop(stop):
                flushStretch()
                append(.turnStop(stop))
            case let .compaction(compaction):
                flushStretch()
                append(.compaction(compaction))
            case let .question(question):
                flushStretch()
                append(.question(question))
            }
        }
        flushStretch()
        endGroup()
        return rows
    }

    /// A `tools` row that is still being put together.
    private struct ToolGroup {
        var id = ""
        var calls: [ToolCall] = []
        var steps: [String: [ToolCall]] = [:]
        var subagents = SubagentLookup()

        var row: ChatRow? {
            calls.isEmpty ? nil : .tools(id: id, calls: calls, steps: steps, subagents: subagents)
        }
    }

    /// The transcript without what subagents did, which is shown with the call that started
    /// each of them instead of in the conversation: a subagent in the background goes on for
    /// minutes while the main agent talks, and its steps would land between unrelated replies.
    static func mainItems(of items: [ChatItem]) -> (items: [ChatItem], steps: [String: [ToolCall]]) {
        let (main, steps) = ChatTranscript.withoutMetaSteps(items)
        return (main, steps.mapValues { $0.compactMap(\.toolCallValue) })
    }

    private enum Family {
        /// `note` is the line a stopped turn ends on, `divider` a compaction's line across the column.
        case user, agent, activity, note, divider
    }

    private var family: Family {
        switch self {
        case .user: .user
        case .agent: .agent
        case .thought, .tools, .fold, .question: .activity
        case .turnStop: .note
        case .compaction: .divider
        }
    }

    /// The room above this row. Rows of one turn sit close, a new prompt starts further down, and
    /// thoughts and tool calls run together as one stretch of activity.
    func spacing(after previous: ChatRow?) -> CGFloat {
        guard let previous else { return 0 }
        switch (previous.family, family) {
        case (_, .user):
            // The reply that ended the turn already keeps a line free under it for its Copy button.
            if case .agent(_, _, endsTurn: true) = previous { return 10 }
            return 28
        case (.user, _): return 20
        case (.activity, .activity): return 0
        // Straight under the reply's Copy line, so the note reads as the turn's last word.
        case (.agent, .note): return 0
        case (.activity, .note): return 6
        // A compaction can land between two tool calls. The line has room of its own inside its
        // row; a little more on each side keeps it from reading as an underline.
        case (.divider, .activity), (.activity, .divider): return 8
        default: return 14
        }
    }

    /// The room between the last row and the status line under it. After tool calls and thoughts
    /// the line stands a little apart. Under a reply it takes exactly the room the Copy button gets
    /// once the turn is over, since the transcript rests on its last line and any difference would
    /// move everything at the end of every turn.
    static func statusSpacing(after last: ChatRow?) -> CGFloat {
        switch last?.family {
        case nil: 0
        case .user: 20
        case .agent: ChatMetrics.replyFooterHeight - ChatMetrics.activityRowHeight
        case .activity, .note, .divider: 6
        }
    }

    // MARK: Find

    /// Whether the transcript item `itemID` is drawn in this row.
    func contains(itemID: String) -> Bool {
        switch self {
        case let .user(message), let .agent(message, _, _), let .thought(message, _):
            message.id == itemID
        case let .tools(_, calls, _, _):
            calls.contains { ChatItem.toolCall($0).id == itemID }
        case .fold:
            // Its steps are drawn by the rows after it, or not at all while it is closed.
            false
        case let .turnStop(stop):
            stop.id == itemID
        case let .compaction(compaction):
            compaction.id == itemID
        case let .question(question):
            question.id == itemID
        }
    }

    /// Roughly where in this row `match` sits, from 0 at the row's top to 1 at its bottom. Nil
    /// when the hit is in another row.
    func position(of match: ChatFindMatch) -> Double? {
        switch self {
        case let .user(message), let .agent(message, _, _), let .thought(message, _):
            return message.id == match.itemID ? match.position : nil
        case let .tools(_, calls, _, _):
            // The calls of a group are taken as equally tall, which is right until one is opened
            // and close enough after.
            guard let index = calls.firstIndex(where: { ChatItem.toolCall($0).id == match.itemID }) else { return nil }
            return (Double(index) + match.position) / Double(calls.count)
        case let .compaction(compaction):
            return compaction.id == match.itemID ? match.position : nil
        case let .question(question):
            return question.id == match.itemID ? match.position : nil
        case .fold, .turnStop:
            return nil
        }
    }

    /// Where to scroll for `match`: the row it is in, and how far down that row the hit sits,
    /// from 0 at its top to 1 at its end.
    static func scrollTarget(for match: ChatFindMatch, in rows: [ChatRow]) -> (rowID: String, position: Double)? {
        for row in rows {
            if let position = row.position(of: match) {
                return (row.id, min(max(position, 0), 1))
            }
        }
        return nil
    }

    /// The anchor that makes `scrollTo` bring the part of a row at `position` to rest inside the pane.
    ///
    /// A message can be several panes tall, so bringing the row into view is not enough. The hit
    /// lands as far down the pane as it is down its row. The outer tenths of the pane are left out,
    /// where the find bar and Jump to Latest float.
    ///
    /// `scrollTo` lines up the same unit point of the row and of the pane, so the hit comes to rest
    /// at `a * pane + hit - a * row` for an anchor `a`, and this solves for `a`. A fixed anchor would
    /// put the first and last lines of a row taller than the pane outside it. The result can lie
    /// outside 0...1, which `scrollTo` accepts. Without a height (the lazy stack never built the
    /// row) the anchor is the position itself, which lands inside the pane whatever the height is.
    ///
    /// `spacingAbove` is the room above the row that the view being scrolled to includes.
    static func scrollAnchor(position: Double, rowHeight: CGFloat?, paneHeight: CGFloat, spacingAbove: CGFloat = 0) -> Double {
        let position = min(max(position, 0), 1)
        guard let rowHeight, rowHeight > 0, paneHeight > 0 else { return position }
        let hit = spacingAbove + position * max(0, rowHeight - spacingAbove)
        // A row as tall as the pane fills it whatever the anchor.
        guard abs(paneHeight - rowHeight) >= 1 else { return hit / rowHeight }
        let rest = (0.12 + 0.76 * position) * paneHeight
        return (rest - hit) / (paneHeight - rowHeight)
    }

    /// Whether a row is on screen from its first line to its last, clear of the `covered` points
    /// at the pane's top that the find bar floats over. Stepping to a hit in such a row needs no
    /// scrolling: the mark moves, and the page should not.
    static func isInView(top: CGFloat, height: CGFloat, metrics: ScrollMetrics, covered: CGFloat) -> Bool {
        top - metrics.offset >= covered && top + height - metrics.offset <= metrics.viewportHeight
    }
}

/// Where a scroll view is, reduced to what following the newest content needs.
struct ScrollMetrics: Equatable, Sendable {
    var offset: CGFloat
    var contentHeight: CGFloat
    var viewportHeight: CGFloat

    var distanceFromBottom: CGFloat {
        max(0, contentHeight - offset - viewportHeight)
    }
}

/// Whether the transcript keeps its newest line in view as it grows.
enum ScrollFollowing {
    /// Within this distance of the end counts as being at the end.
    static let threshold: CGFloat = 40

    /// Following stops only when the reader moves up, and starts again at the bottom. Growth alone
    /// never stops it: new content moves the end away without the offset changing, and that is
    /// exactly when the view should follow rather than conclude the reader left.
    ///
    /// With `byReader`, while the reader is scrolling, even a few points up count. Otherwise every new
    /// line would pull someone who scrolls slowly back to the end.
    static func isFollowing(was: Bool, old: ScrollMetrics, new: ScrollMetrics, byReader: Bool = false) -> Bool {
        let contentShrank = new.contentHeight < old.contentHeight - 1
        // The offset also goes down as the view springs back from past its end.
        let isPastBounce = new.distanceFromBottom > 2
        if byReader, new.offset < old.offset, isPastBounce, !contentShrank { return false }
        if new.distanceFromBottom <= threshold {
            // After scrolling away, only moving down or reaching the very end starts it again.
            return was || new.offset > old.offset || !isPastBounce
        }
        let movedUp = new.offset < old.offset - 1
        if movedUp, !contentShrank { return false }
        return was
    }

    /// Where to scroll so the text stays where it is on screen while the room above the first row
    /// changes by `change`. Nil at the conversation's very start, where the text is meant to move: it
    /// rests below the find bar and comes back up when the bar goes.
    static func offset(keepingTextAt offset: CGFloat, whenTopInsetChangesBy change: CGFloat) -> CGFloat? {
        guard offset > 0 else { return nil }
        return max(0, offset + change)
    }
}

private extension ChatItem {
    /// A prompt or a reply with something in it: what ends a stretch of activity.
    var isSpoken: Bool {
        switch self {
        case .userMessage: true
        case let .agentMessage(message): !message.text.isEmpty || !message.attachments.isEmpty
        case .agentThought, .toolCall, .turnStop, .compaction, .question: false
        }
    }
}
