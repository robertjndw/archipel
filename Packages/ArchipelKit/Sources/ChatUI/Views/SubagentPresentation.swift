import ACPKit
import Foundation

/// How a subagent's work stands, in the terms its row uses. The same for a subagent the protocol
/// exposes as a session of its own and for one only known from Claude's grouping of its steps.
enum SubagentPhase: Equatable, Sendable {
    case running
    /// It waits on the user: it said so, or one of its requests is open.
    case needsAnswer
    /// Done the way work normally ends.
    case finished
    /// Done, but short of what it set out to do.
    case stopped(SubagentStop)
    /// Nobody can say: never reported, or the agent lost track of it. The row claims nothing.
    case unknown

    /// Work is going on, so the row may offer to stop it.
    var isWorking: Bool {
        switch self {
        case .running, .needsAnswer: true
        case .finished, .stopped, .unknown: false
        }
    }
}

/// Why a subagent stopped before it was done.
enum SubagentStop: Equatable, Sendable {
    case outputLimit
    case stepLimit
    case declined
    case cancelled
    /// With the agent's own words on what went wrong, when it gave any.
    case failed(String?)
}

/// What a subagent's row says about it besides its steps.
struct SubagentStatus: Equatable, Sendable {
    /// Its session id; nil for a subagent only known from Claude's grouping of its steps.
    var sessionID: String?
    /// What its parent said it is for, when that adds to the row's title.
    var description: String?
    var phase: SubagentPhase
    /// The agent lets the user stop it, and there is something to stop.
    var canCancel: Bool

    init(sessionID: String? = nil, description: String? = nil, phase: SubagentPhase, canCancel: Bool = false) {
        self.sessionID = sessionID
        self.description = description
        self.phase = phase
        self.canCancel = canCancel && phase.isWorking
    }

    /// A subagent known only from the call that started it: Claude's own grouping, where the
    /// call's status is all there is to go by.
    init(call: ToolCall) {
        self.init(phase: Self.phase(of: call, state: nil, isStandIn: false, isRunning: call.isStillWorking, awaitsUser: false))
    }

    /// `subagent` is the session `call` links to or stands in for. `isRunning` is the
    /// transcript's word on it, and `awaitsUser` whether one of its requests is open.
    init(call: ToolCall, subagent: ChatSubagent, isRunning: Bool, awaitsUser: Bool) {
        let title = call.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = subagent.description?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            sessionID: subagent.id,
            // A stand-in is titled with the description when there is no title, and saying it
            // twice says nothing.
            description: description.flatMap { $0.isEmpty || $0 == title ? nil : $0 },
            phase: Self.phase(
                of: call, state: subagent.state, isStandIn: call.toolCallId == subagent.standInCallID,
                isRunning: isRunning, awaitsUser: awaitsUser
            ),
            canCancel: subagent.canCancel
        )
    }

    static func phase(of call: ToolCall, state: SubagentState?, isStandIn: Bool, isRunning: Bool, awaitsUser: Bool) -> SubagentPhase {
        // An open request outranks what was last reported: the agent may never say
        // `requires_action`, and the user is who it waits on either way.
        if awaitsUser { return .needsAnswer }
        switch state {
        case .running?: return .running
        case .requiresAction?: return .needsAnswer
        case let .idle(reason, error)?: return idle(reason, error: error)
        case .unknown?, .other?: return .unknown
        case nil: break
        }
        if isRunning { return .running }
        // A stand-in's status is made up from the subagent's state, which is not known.
        if isStandIn { return .unknown }
        switch call.status {
        case .completed: return .finished
        case .failed: return .stopped(.failed(nil))
        case .cancelled: return .stopped(.cancelled)
        // The call is open but the subagent behind it is not at work: nothing to claim.
        case .pending, .inProgress: return .unknown
        }
    }

    private static func idle(_ reason: SubagentStopReason?, error: JSONRPCError?) -> SubagentPhase {
        switch reason {
        case nil, .endTurn?, .unknown?: .finished
        case .maxTokens?: .stopped(.outputLimit)
        case .maxTurnRequests?: .stopped(.stepLimit)
        case .refusal?: .stopped(.declined)
        case .cancelled?: .stopped(.cancelled)
        case .error?: .stopped(.failed(error?.message))
        }
    }

    // MARK: Words

    /// The tertiary words after the title: the step it is on while it runs, what it did once
    /// it is done, and why it stopped when that was not the normal end. Nil when there is
    /// nothing to say.
    static func note(phase: SubagentPhase, steps: [ToolCall], workingDirectory: String? = nil) -> String? {
        switch phase {
        case .running:
            steps.last?.displayTitle(relativeTo: workingDirectory)
        case .needsAnswer:
            String(localized: "Needs your answer")
        case .finished, .unknown:
            stepCount(steps.count)
        case let .stopped(stop):
            switch stop {
            case .outputLimit: String(localized: "Stopped at the output limit")
            case .stepLimit: String(localized: "Stopped at the step limit")
            case .declined: String(localized: "Declined")
            case .cancelled: String(localized: "Canceled")
            case .failed: String(localized: "Failed")
            }
        }
    }

    /// "12 steps"; nil for none.
    static func stepCount(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: String(localized: "1 step")
        default: String(localized: "\(count) steps")
        }
    }

    /// The tooltip of the row's status: the error, when the agent gave one.
    static func help(for phase: SubagentPhase) -> String {
        switch phase {
        case .running: String(localized: "Running")
        case .needsAnswer: String(localized: "Waiting for your answer")
        case .finished: String(localized: "Completed")
        case let .stopped(stop):
            switch stop {
            case .outputLimit: String(localized: "Stopped at the output limit")
            case .stepLimit: String(localized: "Stopped at the step limit")
            case .declined: String(localized: "Declined to continue")
            case .cancelled: String(localized: "Canceled")
            case let .failed(message): message.map { String(localized: "Failed: \($0)") } ?? String(localized: "Failed")
            }
        case .unknown: String(localized: "State unknown")
        }
    }

    /// For VoiceOver, after the title.
    static func spokenState(of phase: SubagentPhase) -> String {
        switch phase {
        case .running: String(localized: "running")
        case .needsAnswer: String(localized: "needs your answer")
        case .finished: String(localized: "completed")
        case let .stopped(stop):
            switch stop {
            case .outputLimit: String(localized: "stopped at the output limit")
            case .stepLimit: String(localized: "stopped at the step limit")
            case .declined: String(localized: "declined")
            case .cancelled: String(localized: "canceled")
            case .failed: String(localized: "failed")
            }
        case .unknown: String(localized: "state unknown")
        }
    }
}

/// Which steps an open subagent row lists while the subagent runs: the newest few, under a line
/// counting the rest. The window keeps the row one height as steps arrive; a row of the lazy
/// transcript that grows does so in visible steps.
enum SubagentStepWindow {
    static let size = 5

    /// The steps shown out of `count`, and how many earlier ones the line above them counts.
    static func window(count: Int, size: Int = size) -> (hidden: Int, shown: Range<Int>) {
        let hidden = max(0, count - size)
        return (hidden, hidden..<max(count, hidden))
    }

    /// "7 earlier steps".
    static func earlierLine(_ hidden: Int) -> String {
        hidden == 1 ? String(localized: "1 earlier step") : String(localized: "\(hidden) earlier steps")
    }
}

/// A subagent another call only refers to, such as one that waits for it, with what its line
/// needs.
struct SubagentReference: Equatable, Sendable {
    var title: String
    var status: SubagentStatus
    var steps: [ToolCall]
}

/// What the subagent rows of one transcript row need beyond the calls.
struct SubagentLookup: Equatable, Sendable {
    /// The calls that start a subagent, by call id.
    var statuses: [String: SubagentStatus] = [:]
    /// Subagents that other calls refer to with `session` content, by session id.
    var references: [String: SubagentReference] = [:]

    var isEmpty: Bool { statuses.isEmpty && references.isEmpty }

    /// The references `call` makes.
    func references(of call: ToolCall) -> [String: SubagentReference] {
        guard !references.isEmpty else { return [:] }
        return call.sessionReferences.reduce(into: [:]) { result, id in result[id] = references[id] }
    }

    mutating func merge(_ other: SubagentLookup) {
        statuses.merge(other.statuses) { $1 }
        references.merge(other.references) { $1 }
    }
}

/// The counts shown in the line of a subagent group.
struct SubagentTally: Equatable, Sendable {
    var count: Int
    var running: Int
    var needsAnswer: Int
    var failed: Int

    init(_ phases: [SubagentPhase]) {
        count = phases.count
        running = phases.count { $0 == .running }
        needsAnswer = phases.count { $0 == .needsAnswer }
        failed = phases.count { if case .stopped(.failed) = $0 { true } else { false } }
    }

    /// The closed line: "5 subagents, 3 running".
    var summary: String {
        var parts = [String(localized: "\(count) subagents")]
        if running > 0 { parts.append(String(localized: "\(running) running")) }
        if needsAnswer > 0 { parts.append(needsAnswer == 1 ? String(localized: "1 needs your answer") : String(localized: "\(needsAnswer) need your answer")) }
        if failed > 0 { parts.append(String(localized: "\(failed) failed")) }
        return parts.joined(separator: ", ")
    }
}

/// Four or more subagents started side by side fold into one line, the way a stretch of reads
/// does: five rows that all shimmer say less than one that counts them.
enum SubagentGroup {
    static let minimumCount = 4

    /// The line shimmers while any of them is at work on its own.
    static func isWorking(_ phases: [SubagentPhase]) -> Bool {
        phases.contains(.running)
    }

    /// A group opens itself while one of its subagents waits on the user, whose answer is
    /// docked over the composer and should be traceable to its row. The reader can still close
    /// it, and then it stays closed until they open it again.
    static func isOpen(_ phases: [SubagentPhase], openedByReader: Bool, closedByReader: Bool = false) -> Bool {
        !closedByReader && (openedByReader || phases.contains(.needsAnswer))
    }
}

/// The words of the background work button.
enum BackgroundWorkLabel {
    /// "3 running", or "1 needs you" while something waits on the user, which matters more and is
    /// not work going on.
    static func text(count: Int, needingAnswer: Int) -> String {
        switch needingAnswer {
        case 0: String(localized: "\(count) running")
        case 1: String(localized: "1 needs you")
        default: String(localized: "\(needingAnswer) need you")
        }
    }

    static func isWorking(needingAnswer: Int) -> Bool {
        needingAnswer == 0
    }
}

/// One line of the background work list: the call, and for a subagent how it stands, what it
/// did and where its row is.
struct BackgroundWorkEntry: Equatable, Identifiable {
    var call: ToolCall
    /// Nil for a shell.
    var status: SubagentStatus?
    var steps: [ToolCall]
    /// The transcript item whose row stands for it, to scroll to.
    var itemID: String?

    var id: String { call.toolCallId }

    static func entries(in transcript: ChatTranscript, awaiting: Set<String>) -> [BackgroundWorkEntry] {
        let work = transcript.backgroundWork
        guard !work.isEmpty else { return [] }
        let steps = transcript.stepCalls()
        let awaiting = transcript.withAncestors(awaiting)
        return work.map { call in
            guard let subagent = transcript.subagent(forToolCall: call.toolCallId) else {
                let status = call.startsSubagent ? SubagentStatus(call: call) : nil
                return BackgroundWorkEntry(call: call, status: status, steps: steps[call.toolCallId] ?? [], itemID: ChatItem.toolCall(call).id)
            }
            return BackgroundWorkEntry(
                call: call,
                status: SubagentStatus(call: call, subagent: subagent, isRunning: transcript.isRunning(subagent), awaitsUser: awaiting.contains(subagent.id)),
                steps: transcript.presentation(of: subagent.id).items.compactMap(\.toolCallValue),
                itemID: transcript.rowItemID(ofSubagent: subagent)
            )
        }
    }
}

extension ChatTranscript {
    /// The title a request of the subagent `id` is attributed to.
    func attributionTitle(ofSubagent id: String?) -> String? {
        guard let id else { return nil }
        let subagent = subagent(id: id)
        for text in [subagent?.title, subagent?.description] {
            if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return String(localized: "Subagent")
    }

    /// `ids` and every subagent above them: a subagent's row says it waits on the user when one
    /// of its own does, since only the outermost one is on the page.
    func withAncestors(_ ids: Set<String>) -> Set<String> {
        guard !ids.isEmpty else { return ids }
        var result = ids
        for id in ids {
            var seen: Set<String> = [id]
            var parent = subagent(id: id)?.parentSessionId
            while let next = parent, seen.insert(next).inserted {
                result.insert(next)
                parent = subagent(id: next)?.parentSessionId
            }
        }
        return result
    }

    /// The item of the conversation whose row shows the subagent `subagent`, or the outermost
    /// subagent around it: the call that links to it, or its stand-in.
    func rowItemID(ofSubagent subagent: ChatSubagent) -> String? {
        var current = subagent
        var seen: Set<String> = [current.id]
        while let parent = current.parentSessionId, parent != sessionID {
            guard let next = self.subagent(id: parent), seen.insert(next.id).inserted else { return nil }
            current = next
        }
        if let callID = current.toolCallId, let call = toolCall(id: callID) { return ChatItem.toolCall(call).id }
        return ChatItem.toolCall(Self.placeholderCall(for: current)).id
    }

    /// A call with the id of the subagent's stand-in, for when its own call is not at hand. An
    /// outermost subagent's stand-in has no item scope, so this one names the same item.
    static func placeholderCall(for subagent: ChatSubagent) -> ToolCall {
        ToolCall(toolCallId: subagent.standInCallID, title: subagent.title ?? "", kind: .think, status: .inProgress)
    }

    /// What the subagent rows among `items` (from `presentation()`) need: each subagent call's
    /// status, and the subagents other calls refer to. `awaiting` names the subagents with an
    /// open request.
    func subagentLookup(for items: [ChatItem], steps: [String: [ToolCall]], awaiting: Set<String>) -> SubagentLookup {
        var lookup = SubagentLookup()
        let hasSubagents = !subagents.isEmpty
        let awaiting = hasSubagents ? withAncestors(awaiting) : []
        for case let .toolCall(call) in items {
            if hasSubagents, let subagent = subagent(forToolCall: call.toolCallId) {
                lookup.statuses[call.toolCallId] = SubagentStatus(
                    call: call, subagent: subagent, isRunning: isRunning(subagent), awaitsUser: awaiting.contains(subagent.id)
                )
                continue
            }
            if call.startsSubagent {
                lookup.statuses[call.toolCallId] = SubagentStatus(call: call)
                continue
            }
            guard hasSubagents else { continue }
            for id in call.sessionReferences where lookup.references[id] == nil {
                guard let subagent = subagent(id: id) else { continue }
                let shown = presentation(of: id).items.compactMap(\.toolCallValue)
                let call = subagent.toolCallId.flatMap { toolCall(id: $0, in: subagent.parentSessionId) } ?? Self.placeholderCall(for: subagent)
                lookup.references[id] = SubagentReference(
                    title: attributionTitle(ofSubagent: id) ?? id,
                    status: SubagentStatus(call: call, subagent: subagent, isRunning: isRunning(subagent), awaitsUser: awaiting.contains(id)),
                    steps: shown
                )
            }
        }
        return lookup
    }
}

extension ToolCall {
    /// The sessions the call's content names.
    var sessionReferences: [String] {
        content.compactMap { item in
            if case let .session(id) = item { id } else { nil }
        }
    }

    /// What a subagent call's row shows as the subagent's answer: its text, as Markdown.
    var subagentReply: String? {
        let text = textContent.joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }
}
