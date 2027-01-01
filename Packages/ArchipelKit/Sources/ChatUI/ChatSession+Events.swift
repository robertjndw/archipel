import ACPKit
import ArchipelCore
import Foundation
import Synchronization

/// Events read from a client and not yet folded into the session.
///
/// The reader appends from a background task and asks for a drain only when none is pending, so
/// a burst of streamed chunks ends up in one drain and one view update instead of one per token.
///
/// Each drain updates the whole chat, and agents stream text faster than anyone can read it. After a
/// drain that only had streamed text, more text waits a moment. Any other event drains right away,
/// together with the text queued before it.
final class EventInbox: Sendable {
    /// What the caller has to do after appending an event.
    enum Request: Equatable {
        case nothing
        case drain
        case drainAfter(Duration)
        /// The event was an `ACPEvent.read` that can be acknowledged right away. It isn't queued.
        case confirmRead
    }

    private enum Drain {
        case none
        /// A delayed drain is scheduled for queued text.
        case later
        case now
    }

    private struct State {
        var events: [ACPEvent] = []
        var drain = Drain.none
        /// The earliest time for the next drain of only text.
        var nextText: ContinuousClock.Instant?
        /// Bytes acknowledged while their events are still queued.
        var confirmedBytes = 0
    }

    /// A remote agent pauses when too much of its output is unacknowledged. Queued text shouldn't slow it
    /// down, but without a limit it could fill memory while the main thread is busy.
    static let confirmedBytesLimit = 256 << 10

    private let state = Mutex(State())
    private let textInterval: Duration
    private let now: @Sendable () -> ContinuousClock.Instant

    init(textInterval: Duration = .zero, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.textInterval = textInterval
        self.now = now
    }

    func append(_ event: ACPEvent) -> Request {
        state.withLock { state in
            if case let .read(bytes) = event, state.drain == .later, state.confirmedBytes + bytes <= Self.confirmedBytesLimit {
                state.confirmedBytes += bytes
                return .confirmRead
            }
            state.events.append(event)
            guard state.drain != .now else { return .nothing }
            if event.isStreamedText {
                if state.drain == .later { return .nothing }
                if let next = state.nextText {
                    let wait = next - now()
                    if wait > .zero {
                        state.drain = .later
                        return .drainAfter(wait)
                    }
                }
            }
            state.drain = .now
            return .drain
        }
    }

    /// Whether queued text is waiting for its delayed drain.
    var holdsText: Bool { state.withLock { $0.drain == .later } }

    /// Can return less than expected, or nothing, if another drain got there first.
    func takeAll() -> [ACPEvent] {
        state.withLock { state in
            state.drain = .none
            state.confirmedBytes = 0
            defer { state.events = [] }
            let others = state.events.filter { if case .read = $0 { false } else { true } }
            if !others.isEmpty { state.nextText = others.allSatisfy(\.isStreamedText) ? now() + textInterval : nil }
            return state.events
        }
    }
}

private extension ACPEvent {
    /// A text chunk of a reply or a thought. These can wait, nothing else depends on them.
    var isStreamedText: Bool {
        guard case let .sessionUpdate(notification) = self else { return false }
        switch notification.update {
        case let .agentMessageChunk(chunk), let .agentThoughtChunk(chunk):
            if case .text = chunk.content { return true }
            return false
        default:
            return false
        }
    }
}

extension ChatSession {
    /// Reads `client.events` for the client's whole life. Order is kept: one reader, one FIFO,
    /// and each drain takes everything queued so far.
    func startReading(_ client: ACPClient, into inbox: EventInbox) {
        let events = client.events
        Task.detached { [weak self] in
            for await event in events {
                let wait: Duration
                switch inbox.append(event) {
                case .nothing: continue
                case .drain: wait = .zero
                case let .drainAfter(time): wait = time
                case .confirmRead:
                    if case let .read(bytes) = event { client.handled(bytes) }
                    continue
                }
                Task { @MainActor [weak self] in
                    if wait > .zero { try? await Task.sleep(for: wait) }
                    let events = inbox.takeAll()
                    self?.fold(events, from: inbox)
                    // Also what nobody wants any more. The agent waits for it.
                    for case let .read(bytes) in events { client.handled(bytes) }
                }
            }
        }
    }

    func drain(_ inbox: EventInbox) {
        let events = inbox.takeAll()
        fold(events, from: inbox)
        guard inbox === self.inbox, let client else { return }
        for case let .read(bytes) in events { client.handled(bytes) }
    }

    /// Applies everything the agent has said so far. Call it before anything that depends on that or
    /// appends to the transcript, but never from inside a drain. It can end the chat, so check things like
    /// `canAcceptPrompt` afterwards.
    func drainEvents() {
        if let inbox { drain(inbox) }
    }

    /// Applies waiting text, but only if no other event waits with it. For code that ends or stops a turn:
    /// if the turn already ended by itself, the regular drain handles that and takes the stop into account.
    func drainHeldText() {
        if let inbox, inbox.holdsText { drain(inbox) }
    }

    private func fold(_ all: [ACPEvent], from inbox: EventInbox) {
        // Most of a long message's pieces come with nothing else, and nothing changes then.
        let events = all.filter { if case .read = $0 { false } else { true } }
        guard inbox === self.inbox, !events.isEmpty else { return }

        // Folded on a uniquely held copy and stored once, so observers see one change per drain
        // and appending to a long message never copies the transcript.
        var working = transcript
        transcript = ChatTranscript()
        // Which updates are the chat's own, and which its subagents', depends on it.
        if working.sessionID != agentSessionID { working.sessionID = agentSessionID }
        var effects: [Event] = []
        var reportedActivity = false
        let workBefore = BackgroundWork(working)
        let missed = catchUp
        let wasTurnRunning = isTurnRunning
        let isBehind = past != nil || catchUp != nil
        var activeSubagents: Set<String> = []
        var followUp = past?.followUp ?? catchUp?.followUp ?? FollowUp()
        for event in events {
            let runningBefore = isBehind ? Self.backgroundCalls(changedBy: event, in: working) : []
            let wasInTurn = isTurnRunning
            fold(event, into: &working, effects: &effects, reportedActivity: &reportedActivity, activeSubagents: &activeSubagents)
            if isBehind {
                noteMissed(event, runningBefore: runningBefore, wasInTurn: wasInTurn, in: &followUp, transcript: working)
            } else {
                note(event, in: &followUp, transcript: working)
            }
        }
        let work = BackgroundWork(working)
        if past != nil {
            past?.followUp = followUp
            effects = []
        } else if catchUp != nil {
            catchUp?.withheld += effects
            catchUp?.followUp = followUp
            effects = []
        } else if isBehind {
            if followUp.goesOn, !isTurnRunning, closeReason == nil {
                // The end of the turn before the reply is old news. The reply has its own.
                effects.removeAll {
                    switch $0 {
                    case .agent(.turnFinished), .agent(.turnFailed), .agent(.turnInterrupted): true
                    default: false
                    }
                }
            }
            settle(work, since: missed?.reportedWork ?? workBefore, active: activeSubagents, followUp: followUp, afterTurn: false, into: &effects)
            if !isTurnRunning, followUpTask == nil { record(.reported) }
        } else {
            // Claude starts replying on its own when a background task ends between turns. During a
            // turn it may handle the end right there.
            if work.hasEnded(since: workBefore) {
                if wasTurnRunning { hasUnseenEnd = true } else { followUp.goesOn = true }
            }
            if wasTurnRunning, !isTurnRunning {
                lastTurnEnd = Date()
                if hasUnseenEnd, !followUp.goesOn, working.lastStopReason == .endTurn { holdTurnEnd(in: &effects) }
                hasUnseenEnd = false
            }
            settle(work, since: workBefore, active: activeSubagents, followUp: followUp, afterTurn: wasTurnRunning, into: &effects)
            if wasTurnRunning, !isTurnRunning, followUpTask == nil { record(.reported) }
        }
        if effects.contains(.agent(.turnInterrupted)) { effects += work.subagentsStillRunning }
        transcript = working
        if transcript.isMissingBeginning, !isHistoryUnavailable { isHistoryUnavailable = true }
        for case let .sessionUpdate(notification) in events { toolCallWeight += notification.update.toolCallWeight }
        storeOldContents()
        refreshPermissionToolCalls()
        reportTitleAndUsage(into: &effects)
        emit(effects)
    }

    /// Delays the end of a turn when Claude is about to start another one.
    private func holdTurnEnd(in effects: inout [Event]) {
        guard let index = effects.lastIndex(where: { if case .agent(.turnFinished) = $0 { true } else { false } }) else { return }
        effects.remove(at: index)
        record(.held)
        followUpWait = .pickup
        scheduleFollowUpEnd()
    }

    /// What a drain contained about a reply without a prompt.
    struct FollowUp {
        var goesOn = false
        var isDone = false
        /// The end may already have been handled in the last turn.
        var isUncertain = false
    }

    /// The calls that `event` is about and that run in the background.
    private static func backgroundCalls(changedBy event: ACPEvent, in transcript: ChatTranscript) -> Set<String> {
        guard case let .sessionUpdate(notification) = event, !transcript.isReplaying else { return [] }
        if case .subagent = notification.update { return BackgroundWork(transcript).subagents }
        guard let id = notification.update.toolCallID, let call = transcript.toolCall(id: id) else { return [] }
        // A subagent's last call is what ends the one that started it.
        let calls = [call, call.parentToolCallId.flatMap { transcript.toolCall(id: $0) }].compactMap(\.self)
        return Set(calls.filter { $0.isRunningInBackground || $0.startsSubagent && !$0.status.isFinished }.map(\.toolCallId))
    }

    /// The same as `note` and `fold(_:from:)` do for what happens now, for a recording and the time
    /// nobody was there. Whole turns can come in one drain then, so this goes event by event.
    private func noteMissed(_ event: ACPEvent, runningBefore: Set<String>, wasInTurn: Bool, in followUp: inout FollowUp, transcript: ChatTranscript) {
        // A new prompt leaves nothing of what was before it.
        if wasInTurn { followUp = FollowUp() }
        switch event {
        case .recorded(.promptSent):
            followUp = FollowUp()
            return
        case let .recorded(.note(Self.replyKey, data?)):
            // What the run before made of it counts, not what can be told from the events.
            switch ReplyState(data) {
            case .reported?, nil:
                followUp = FollowUp()
            case .open? where !isTurnRunning, .held? where !isTurnRunning:
                mayFollowUp = true
                followUp = FollowUp(goesOn: true, isDone: followUp.isDone, isUncertain: ReplyState(data) == .held)
            default:
                break
            }
            return
        default:
            break
        }
        let running = Self.backgroundCalls(changedBy: event, in: transcript)
        if !running.isEmpty { mayFollowUp = true }
        note(event, in: &followUp, transcript: transcript)
        if !runningBefore.isSubset(of: running) {
            if isTurnRunning { hasUnseenEnd = true } else { followUp = FollowUp(goesOn: true) }
        }
        if wasInTurn, !isTurnRunning {
            lastTurnEnd = Date()
            if hasUnseenEnd, transcript.lastStopReason == .endTurn { followUp = FollowUp(goesOn: true, isUncertain: true) }
            hasUnseenEnd = false
        }
    }

    private func note(_ event: ACPEvent, in followUp: inout FollowUp, transcript: ChatTranscript) {
        if case let .sessionUpdate(notification) = event, case .toolCall = notification.update,
           transcript.target(of: notification.sessionId) == .main { hasUnseenEnd = false }
        guard !isTurnRunning, mayFollowUp, !transcript.isReplaying, case let .sessionUpdate(notification) = event,
              transcript.target(of: notification.sessionId) == .main
        else { return }
        switch notification.update {
        case .agentMessageChunk, .agentThoughtChunk:
            followUp = FollowUp(goesOn: true)
        case let .toolCall(call) where transcript.toolCall(id: call.toolCallId)?.parentToolCallId == nil:
            followUp = FollowUp(goesOn: true)
        case let .usage(usage) where usage.cost != nil:
            // The adapter sends the cost with every turn result. For a turn without a prompt that
            // is the only sign of its end.
            followUp.isDone = true
        default:
            break
        }
    }

    /// Adds background changes and follow-up replies to `effects`, ordered so the owner never sees
    /// the session as finished in between.
    private func settle(
        _ work: BackgroundWork, since old: BackgroundWork, active: Set<String>,
        followUp: FollowUp, afterTurn: Bool, into effects: inout [Event]
    ) {
        if !work.isEmpty || !old.isEmpty { mayFollowUp = true }
        var changes: [Event] = []
        work.report(since: old, active: active, into: &changes)
        guard closeReason == nil else {
            // The exit goes first, or the ended tasks would release a "finished" result.
            effects += changes
            return
        }
        let begins = followUp.goesOn && !isTurnRunning && followUpTask == nil
        if begins { record(followUp.isUncertain ? .held : .open) }
        // An open request keeps the session waiting. Its answer reports the reply as under way.
        let reportsReply = begins && nextRequestToAnnounce == nil
        if reportsReply, !afterTurn { changes.insert(.agent(.activity), at: 0) }
        // Before the other events, in case the turn ends in the same drain.
        effects = changes + effects
        if reportsReply, afterTurn { effects.append(.agent(.activity)) }

        guard !isTurnRunning, begins || followUpTask != nil else { return }
        // A subagent that goes on must not put off the end of a reply that was stopped.
        if isCancelling, !followUp.goesOn, !followUp.isDone { return }
        if followUp.goesOn { followUpWait = followUp.isUncertain ? .pickup : .reply }
        if followUp.isDone {
            followUpWait = .settle
            lastFollowUpEnd = Date()
        }
        scheduleFollowUpEnd()
    }

    func scheduleFollowUpEnd() {
        followUpTask?.cancel()
        let timing = configuration?.timing ?? Timing()
        let delay = switch followUpWait {
        // A stopped agent has nothing left to think about, so a short silence is enough.
        case _ where isCancelling: timing.followUpSettle
        case .reply: timing.followUpQuiet
        case .pickup: timing.followUpPickup
        case .settle: timing.followUpSettle
        }
        followUpTask = Task { [weak self] in
            while true {
                let outages = self?.outages
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                // If there was more of the reply, applying it cancels this task.
                self.drainEvents()
                guard !Task.isCancelled else { return }
                if self.hadOutage(since: outages) {
                    // The rest of the reply may be waiting on the other machine.
                    await self.waitUntilReachable()
                    guard !Task.isCancelled else { return }
                } else if !self.isMidFollowUp {
                    let wasStopped = self.isCancelling
                    self.endFollowUp()
                    self.record(.reported)
                    if wasStopped {
                        self.transcript.endTurn(.cancelled)
                        return self.reportInterruption()
                    }
                    self.emit(.agent(.turnFinished(message: self.transcript.lastAgentTextOfTurn)))
                    return
                }
            }
        }
    }

    /// The adapter doesn't report when workflows and monitors end, so the owner reads it from the
    /// transcript. Claude replies to each one that wasn't stopped, unless it already has.
    public func backgroundTasksEnded(_ ends: [TaskEnd]) {
        drainEvents()
        let old = BackgroundWork(transcript)
        let known = ends.filter { end in old.tasks.contains { $0.id == end.id } }
        guard !known.isEmpty, closeReason == nil, past == nil, catchUp == nil else { return }
        transcript.endBackgroundTasks(Set(known.map(\.id)))
        let news = isTurnRunning ? [] : known.filter { !$0.wasStopped && $0.date > (lastFollowUpEnd ?? .distantPast) }
        let isUncertain = news.allSatisfy { $0.date <= (lastTurnEnd ?? .distantPast) }
        var effects: [Event] = []
        settle(BackgroundWork(transcript), since: old, active: [], followUp: FollowUp(goesOn: !news.isEmpty, isUncertain: isUncertain), afterTurn: false, into: &effects)
        emit(effects)
    }

    private var isMidFollowUp: Bool {
        if transcript.hasUnfinishedToolCall { return true }
        // Stop leaves a subagent's requests open, and they can outlast the reply.
        return !isCancelling && (!permissionRequests.isEmpty || !elicitations.isEmpty)
    }

    func endFollowUp() {
        followUpTask?.cancel()
        followUpTask = nil
        followUpWait = .reply
        if !isTurnRunning { endCancel() }
    }

    private func fold(
        _ event: ACPEvent,
        into transcript: inout ChatTranscript,
        effects: inout [Event],
        reportedActivity: inout Bool,
        activeSubagents: inout Set<String>
    ) {
        if past != nil, foldPast(event, transcript: &transcript) { return }
        switch event {
        case let .sessionUpdate(notification):
            let target = transcript.apply(notification.update, from: notification.sessionId)
            switch target {
            case .dropped:
                return
            case let .subagent(id):
                if let subagent = transcript.subagent(id: id) { activeSubagents.insert(subagent.workID) }
            case .main:
                if let id = notification.update.toolCallID, let parent = transcript.toolCall(id: id)?.parentToolCallId {
                    activeSubagents.insert(transcript.subagent(forToolCall: parent)?.workID ?? parent)
                }
            }
            if case let .subagent(update) = notification.update, !transcript.isReplaying {
                let open = pendingRequestCount
                subagentChanged(update, transcript: &transcript)
                requestsChanged(from: open, effects: &effects)
            }
            if target == .main, case let .notice(notice) = notification.update, !transcript.isReplaying, past == nil {
                let shown = ChatAgentNotice(severity: notice.severity, title: notice.title, description: notice.description)
                agentNotices.append(shown)
                agentNotices.removeFirst(max(0, agentNotices.count - Self.maximumAgentNotices))
                effects.append(.agentNotice(shown))
            }
            guard isTurnRunning, !transcript.isReplaying else { return }
            confirmSessionID(into: &effects)
            // While a request is open the agent waits, whatever else it goes on with.
            if nextRequestToAnnounce == nil, !reportedActivity, activityReportIsDue() {
                reportedActivity = true
                effects.append(.agent(.activity))
            }

        case let .permissionRequest(id, request):
            let subagentID: String?
            switch transcript.target(of: request.sessionId) {
            case .main where isCancelling:
                // Asked before the agent noticed the stop, which is the answer.
                if let client { Task { await client.answerAsCancelled(id) } }
                return
            case .main:
                subagentID = nil
            case let .subagent(child):
                subagentID = child
            case .dropped:
                // Nobody here can answer it, and an agent waits for an answer for good.
                if let client { Task { await client.answerAsCancelled(id) } }
                return
            }
            // The row the card belongs to has to exist; Codex asks before announcing the call.
            transcript.ensureToolCall(request.toolCall, in: subagentID)
            var permission = ChatPermissionRequest(
                id: id,
                options: request.options,
                toolCall: Self.displayToolCall(request.toolCall, known: transcript.toolCall(id: request.toolCall.toolCallId, in: subagentID)),
                requestedToolCall: request.toolCall,
                subagentID: subagentID
            )
            permission.arrival = nextArrival()
            permissionRequests.append(permission)
            guard !transcript.isReplaying else { return }
            announceArrival(effects: &effects)

        case let .permissionRequestWithdrawn(id):
            let open = pendingRequestCount
            permissionRequests.removeAll { $0.id == id }
            requestsChanged(from: open, effects: &effects)

        case let .elicitationRequest(id, request):
            receiveElicitation(id: id, request, transcript: &transcript, effects: &effects)

        case let .elicitationWithdrawn(id):
            let open = pendingRequestCount
            elicitationWithdrawn(id, transcript: &transcript)
            requestsChanged(from: open, effects: &effects)

        case let .elicitationCompleted(elicitationId):
            let open = pendingRequestCount
            elicitationCompleted(elicitationId, transcript: &transcript)
            requestsChanged(from: open, effects: &effects)

        case let .promptFinished(sessionId, result):
            guard isOwnSession(sessionId), isTurnRunning else { return }
            finishTurn(result, transcript: &transcript, effects: &effects)

        case let .replayStarted(sessionId):
            guard isOwnSession(sessionId) else { return }
            transcript.beginReplay()

        case let .sessionLoaded(sessionId, _):
            // Success or not, the replay is over; `openSession` decides what the result means.
            guard isOwnSession(sessionId) else { return }
            if transcript.isReplaying { transcript.endReplay() }
            replayEnded()

        case let .promptDelivered(sessionId):
            guard isOwnSession(sessionId), isTurnRunning else { return }
            promptDelivered()

        case .authStatus, .pastEnded, .read:
            break

        case let .recorded(action):
            foldRecorded(action, transcript: &transcript)

        case .caughtUp:
            caughtUp(effects: &effects)

        case let .closed(reason):
            connectionClosed(reason, transcript: &transcript, effects: &effects)
        }
    }

    /// What the owner hears while `request` waits for an answer.
    static func attentionEvent(for request: ChatPermissionRequest) -> Event {
        let title = request.toolCall.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return .agent(.attentionRequested(.permission, message: title.isEmpty ? nil : title, request: ChatPendingRequest.key(of: request.id)))
    }

    /// The owner hears of the request the chat shows, which is the oldest one. A newer one gets its
    /// turn when that is answered.
    func announceArrival(effects: inout [Event]) {
        if let request = nextRequestToAnnounce { effects.append(Self.attentionEvent(for: request)) }
    }

    private func requestsChanged(from count: Int, effects: inout [Event]) {
        if pendingRequestCount != count, let next = nextAnnouncement { effects.append(next) }
    }

    /// A prompt result or a replay for another session than ours could only come from a confused
    /// agent; updates and requests go by `ChatTranscript.target(of:)`, which knows the subagents.
    /// Before a session id is known, everything is ours: `session/new` may stream updates before
    /// it answers.
    func isOwnSession(_ sessionId: String) -> Bool {
        agentSessionID == nil || agentSessionID == sessionId
    }

    private func activityReportIsDue() -> Bool {
        let now = ContinuousClock.now
        if let last = lastActivityReport, now - last < Self.activityInterval { return false }
        lastActivityReport = now
        return true
    }

    func confirmSessionID(into effects: inout [Event]) {
        guard !isAgentSessionIDConfirmed, let agentSessionID else { return }
        isAgentSessionIDConfirmed = true
        effects.append(.agentSessionIDConfirmed(agentSessionID))
    }

    private func finishTurn(_ result: Result<PromptResponse, ACPError>, transcript: inout ChatTranscript, effects: inout [Event]) {
        switch result {
        case let .success(response):
            isCheckingSignIn = false
            confirmSessionID(into: &effects)
            transcript.endTurn(response.stopReason)
            // Only a turn that ran to its end is followed by what was typed ahead, and not if Stop
            // was pressed just as it did. The owner then hears nothing yet: to whoever waits for a
            // notification, the agent is done when the last queued prompt is.
            let continues = response.stopReason == .endTurn && !isCancelling && !queuedPrompts.isEmpty
            endTurnState(continuesWithQueue: continues, transcript: &transcript)
            if response.stopReason == .cancelled {
                effects.append(.agent(.turnInterrupted))
            } else if !continues {
                effects.append(.agent(.turnFinished(message: transcript.lastAgentTextOfTurn)))
            }
            announceArrival(effects: &effects)

        case let .failure(error) where error.isAuthenticationRequired:
            // Claude lets a signed-out user open a session and only refuses the first prompt.
            // The bubble stays; after sign-in the same prompt goes out again without a second one.
            transcript.endTurn(nil)
            let prompt = runningPrompt
            endTurnState(transcript: &transcript)
            if let prompt, let blocks = prompt.blocks {
                pendingRetry = .prompt(blocks, prompt.source)
                refusalJournal = journal
            }
            let failure = signInFailure()
            if past != nil {
                past?.failure = failure
                return
            }
            phase = .failed(failure)
            reportUnfinishedSignIn()
            effects.append(.failed(failure))

        case .failure(.connectionClosed):
            // `.closed` follows right behind and ends the turn with the reason.
            break

        case let .failure(error) where error.isCancelled && isCancelling:
            // Some agents answer Stop by failing the prompt as cancelled rather than ending it
            // with the `cancelled` stop reason. It is the same outcome, not a failure.
            isCheckingSignIn = false
            confirmSessionID(into: &effects)
            transcript.endTurn(.cancelled)
            endTurnState(transcript: &transcript)
            effects.append(.agent(.turnInterrupted))
            announceArrival(effects: &effects)

        case let .failure(error):
            isCheckingSignIn = false
            transcript.endTurn(nil)
            endTurnState(transcript: &transcript)
            turnError = Self.readableTurnError(error)
            effects.append(.agent(.turnFailed(message: turnError)))
            announceArrival(effects: &effects)
        }
    }

    func endTurnState(continuesWithQueue: Bool = false) {
        endTurnState(continuesWithQueue: continuesWithQueue, transcript: &transcript)
    }

    /// Takes `transcript` because a drain folds into a copy, and this has to record the
    /// questions it ends in that copy.
    func endTurnState(continuesWithQueue: Bool = false, transcript: inout ChatTranscript) {
        if past != nil {
            // Whatever became of the queue is recorded too, or is settled at the recording's end.
            if !continuesWithQueue { past?.returnQueue(&queuedPrompts) }
        } else if continuesWithQueue, !queuedPrompts.isEmpty {
            // After the events at hand: they are still being applied to the transcript the next
            // prompt's bubble goes into.
            Task { [weak self] in
                // By now another prompt may have gone out, or the agent ended.
                guard let self, !self.sendNextQueuedPrompt(), self.canAcceptPrompt else { return }
                // The queue was emptied, so this was the last turn after all.
                self.emit(.agent(.turnFinished(message: self.transcript.lastAgentTextOfTurn)))
            }
        } else {
            returnQueueToDraft()
        }
        isTurnRunning = false
        endCancel()
        runningPrompt = nil
        // A request still open after its turn can never be answered usefully, and the agent may
        // still be waiting on it: it is told, as for a cancel. Questions tied to one of the chat's
        // own requests end with that request instead. A subagent can work on after the turn, so
        // its requests stay for it.
        let unanswered = permissionRequests.filter { $0.subagentID == nil }.map(\.id)
            + dropElicitations(where: { $0.sessionId != nil && $0.subagentID == nil }, transcript: &transcript)
        permissionRequests.removeAll { $0.subagentID == nil }
        if let client, !unanswered.isEmpty {
            Task {
                for id in unanswered { await client.answerAsCancelled(id) }
            }
        }
    }

    private func endCancel() {
        isCancelling = false
        isCancelIgnored = false
        cancelGraceTask?.cancel()
        cancelGraceTask = nil
    }

    /// Ends every request and question, subagents' too, for when the agent is gone or let go:
    /// nothing can answer them now.
    func dropAllRequests(transcript: inout ChatTranscript) {
        permissionRequests.removeAll()
        dropElicitations(where: { _ in true }, transcript: &transcript)
        viewState.questions.removeAll()
    }

    private func connectionClosed(_ reason: ACPCloseReason, transcript: inout ChatTranscript, effects: inout [Event]) {
        closeReason = reason
        endFollowUp()
        connectedCapabilities = nil
        // Shells and subagents go with the process.
        transcript.endBackgroundWork()
        if transcript.isReplaying { transcript.endReplay() }
        replayEnded()
        endPast()
        if isTurnRunning {
            takeBackUndeliveredPrompt(transcript: &transcript)
            transcript.endTurn(nil)
        }
        endTurnState(transcript: &transcript)
        dropAllRequests(transcript: &transcript)
        // Nothing comes after this, so there is nothing left to catch up with.
        defer { if catchUp != nil { caughtUp(effects: &effects) } }
        // While starting, the step that was waiting on the agent fails and reports it, and a
        // failure already on screen says more than "it quit".
        switch phase {
        case .starting, .failed, .ended:
            return
        case .ready:
            break
        }
        let ending = makeEnding(reason)
        phase = .ended(ending)
        // The process is gone; holding on to it would keep its object until the app quits.
        client = nil
        connection = nil
        effects.append(.agent(.processExited(code: Self.exitCode(reportedFor: reason))))
    }

    func makeEnding(_ reason: ACPCloseReason) -> ChatEnding {
        let stderr = stderrTail()
        switch reason {
        case .exited(code: 0), .closedByClient:
            return ChatEnding(exitCode: reason == .closedByClient ? nil : 0, isClean: true, message: String(localized: "\(agentName) has quit."))
        case let .exited(code):
            return ChatEnding(
                exitCode: code, isClean: false,
                message: String(localized: "\(agentName) quit unexpectedly (exit code \(code))."), details: stderr
            )
        case .signaled:
            return ChatEnding(exitCode: nil, isClean: false, message: String(localized: "\(agentName) was stopped unexpectedly."), details: stderr)
        case .endOfStream, .protocolError, .transportError:
            return ChatEnding(exitCode: nil, isClean: false, message: String(localized: "The connection to \(agentName) was lost."), details: stderr)
        }
    }

    /// The status for `.processExited`, which needs one even when the process was not seen to exit.
    /// Signals follow the shell's 128 + n; an unexplained end counts as a failure.
    static func exitCode(reportedFor reason: ACPCloseReason) -> Int32 {
        switch reason {
        case let .exited(code): code
        case let .signaled(signal): 128 + signal
        case .closedByClient: 0
        case .endOfStream, .protocolError, .transportError: 1
        }
    }

    /// The last lines of the agent's stderr, or nil when it printed nothing.
    func stderrTail() -> String? {
        connection?.stderrTail()
    }

    // MARK: Permission display

    /// The transcript's call with the request's own fields on top.
    static func displayToolCall(_ requested: ToolCallUpdate, known: ToolCall?) -> ToolCall {
        guard var call = known else { return requested.asToolCall }
        call.merge(requested)
        return call
    }

    /// Keeps cards in step with updates to their tool calls that arrived after the request.
    func refreshPermissionToolCalls() {
        guard !permissionRequests.isEmpty else { return }
        for index in permissionRequests.indices {
            let request = permissionRequests[index]
            let refreshed = Self.displayToolCall(
                request.requestedToolCall,
                known: transcript.toolCall(id: request.requestedToolCall.toolCallId, in: request.subagentID)
            )
            if refreshed != request.toolCall { permissionRequests[index].toolCall = refreshed }
        }
    }

    // MARK: Title and usage

    /// Reports title and usage when they changed, but not before the chat is ready: replayed
    /// values go out once, after `.sessionStarted`.
    func reportTitleAndUsage(into effects: inout [Event]) {
        guard !transcript.isReplaying, !isReplayPending, past == nil, catchUp == nil else { return }
        if case .starting = phase { return }
        if let title = transcript.title, title != reportedTitle {
            reportedTitle = title
            effects.append(.titleChanged(title))
        }
        if let usage = transcript.usage, usage.used != reportedUsage?.used || usage.size != reportedUsage?.size {
            reportedUsage = usage
            effects.append(.usageChanged(used: usage.used, size: usage.size))
        }
    }

    // MARK: Replay

    /// Returns once `.sessionLoaded` or `.closed` was folded. A connection that closed before the
    /// load was even sent yields neither again, so a known close returns at once.
    func waitForReplayEnd() async {
        guard isReplayPending, closeReason == nil, inbox != nil else {
            isReplayPending = false
            return
        }
        await withCheckedContinuation { replayWaiters.append($0) }
    }

    func replayEnded() {
        isReplayPending = false
        let waiters = replayWaiters
        replayWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: Messages

    static func readableTurnError(_ error: ACPError) -> String {
        if case let .rpc(rpc) = error, !rpc.message.isEmpty {
            return String(localized: "The response couldn't be completed: \(rpc.message)")
        }
        return String(localized: "The response couldn't be completed.")
    }
}

/// What the agent has running besides its turn, as the owner hears of it: the same events a
/// terminal session's hooks report, so tabs and the sidebar badge a chat alike.
struct BackgroundWork {
    var tasks: [BackgroundTask] = []
    var subagents: Set<String> = []

    var isEmpty: Bool { tasks.isEmpty && subagents.isEmpty }

    init() {}

    init(_ transcript: ChatTranscript) {
        // Replayed history says what was started once, not what is running.
        guard !transcript.isReplaying else { return }
        for call in transcript.backgroundWork {
            if let subagent = transcript.subagent(forToolCall: call.toolCallId) {
                // The id it was first heard of under, so a call that links to it late does not
                // start it a second time.
                subagents.insert(subagent.workID)
            } else if call.startsSubagent || call.startedBackgroundSubagent {
                subagents.insert(call.toolCallId)
            } else {
                tasks.append(BackgroundTask(
                    id: call.backgroundTaskId ?? call.startedTaskID ?? call.toolCallId,
                    kind: call.toolName == "Workflow" ? .job : .command,
                    command: call.rawInput?["command"]?.stringValue
                ))
            }
        }
    }

    /// For after a `.turnInterrupted`, which makes the owner forget every subagent. The ones in the
    /// background go on.
    var subagentsStillRunning: [ChatSession.Event] {
        subagents.sorted().map { .agent(.subagentStarted(id: $0)) }
    }

    func hasEnded(since old: BackgroundWork) -> Bool {
        !Set(old.tasks.map(\.id)).isSubset(of: tasks.map(\.id)) || !old.subagents.isSubset(of: subagents)
    }

    /// `active` holds the subagents that made a tool call since `old`. The owner drops one it
    /// has not heard of for a while.
    func report(since old: BackgroundWork, active: Set<String>, into effects: inout [ChatSession.Event]) {
        for id in subagents.subtracting(old.subagents).sorted() { effects.append(.agent(.subagentStarted(id: id))) }
        for id in active.intersection(subagents).intersection(old.subagents).sorted() { effects.append(.agent(.subagentActivity(id: id))) }
        for id in old.subagents.subtracting(subagents).sorted() { effects.append(.agent(.subagentFinished(id: id))) }
        if tasks != old.tasks { effects.append(.agent(.backgroundTasksChanged(tasks))) }
    }
}

private extension SessionUpdate {
    var toolCallID: String? {
        switch self {
        case let .toolCall(call): call.toolCallId
        case let .toolCallUpdate(update): update.toolCallId
        default: nil
        }
    }
}
