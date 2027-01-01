import ACPKit
import ArchipelCore
import Foundation

/// Going on with an agent that kept working while the app was closed.
///
/// What was said with it until then comes from a recording and rebuilds the chat without anyone
/// hearing of it a second time. The chat is ready from then on, even with the machine offline. Once
/// the agent is attached, what it said in the meantime follows, and the owner hears where that led.
extension ChatSession {
    /// What only matters while a recording is folded.
    struct Past {
        /// Set at the recording's end.
        var end: ACPPastEnd?
        var isInitialized = false
        var hasSession = false
        /// The chat was waiting for a sign-in.
        var failure: ChatFailure?
        var transcriptBeforeLoad: ChatTranscript?
        var couldNotLoad = false
        /// The user stopped the turn, and that never got on its way.
        var hasUnsentStop = false
        /// The queue a stopped or failed turn gives back to the composer.
        var returned: [QueuedPrompt] = []
        /// Prompts the earlier run took out of its queue. A returned one that isn't among them never reached
        /// the composer: the app quit after the turn's end was recorded but before acting on it.
        var takenOut: Set<QueuedPrompt.ID> = []
        /// Of a reply without a prompt that the owner may not have heard the end of.
        var followUp = FollowUp()

        mutating func returnQueue(_ queue: inout [QueuedPrompt]) {
            returned += queue
            queue = []
        }

        /// The journal doesn't say where text went once it was back in the composer. Most likely the next
        /// prompt has it, or whoever kept the composer.
        mutating func dropWhatTheComposerHad() {
            returned.removeAll { takenOut.contains($0.id) }
        }

        /// Whether the chat can go on from the recording's end. A start that was still under way is
        /// not worth it: nothing was said yet, and starting again does the same.
        var isUsable: Bool {
            guard let end, isInitialized, hasSession else { return false }
            let starting: Set = [ACPMethod.initialize, ACPMethod.sessionNew, ACPMethod.sessionLoad, ACPMethod.sessionResume]
            return starting.isDisjoint(with: end.unanswered)
        }
    }

    /// What the owner knows and doesn't know yet while the chat catches up with its agent.
    struct CatchUp {
        var withheld: [Event] = []
        var reportedWork = BackgroundWork()
        var reportedRequest: JSONRPCID?
        var reportedTurn = false
        /// Of a reply without a prompt.
        var followUp = FollowUp()
    }

    enum Continued {
        /// The chat goes on, has ended or was started over.
        case done
        /// A new agent is needed, for this conversation.
        case failed(restoring: String?)
    }

    /// Goes on with the agent `find` returns. Leaves nothing of it behind when that fails.
    func continueAgent(_ find: @Sendable () async -> ChatContinuation?, restoring existingID: String?) async -> Continued {
        generation += 1
        let launchID = generation
        phase = .starting(.preparing)
        let found = await find()
        guard isCurrent(launchID) else {
            // Quitting leaves it for the next run. Everything else that ends a start ends its agent.
            if !isLeaving { found?.end() } else { found?.journal.close() }
            return .done
        }
        guard let found else { return .failed(restoring: existingID) }

        let client = ACPClient(continuing: found.recording, limits: clientLimits)
        let inbox = EventInbox(textInterval: configuration?.timing.textInterval ?? .zero)
        (continuation, journal, self.client, self.inbox) = (found, found.journal, client, inbox)
        past = Past()
        closeReason = nil
        startReading(client, into: inbox)
        await waitForPastEnd()
        guard isCurrent(launchID) else { return .done }
        // After a crash the composer can have come along without a note that it did.
        if let takenOut = past?.takenOut { past?.returned.removeAll { takenOut.contains($0.id) && !$0.text.isEmpty && draft.contains($0.text) } }
        guard let past, past.isUsable else { return stopContinuing(restoring: existingID) }
        resumeWork(after: past, restoring: existingID)

        let attached: (connection: ChatAgentConnection, backlog: Int)
        do {
            attached = try await found.attach { [weak self] error in
                guard let self, isCurrent(launchID), !isAgentSilent else { return }
                isAgentSilent = true
                notice = error.localizedDescription
            }
        } catch {
            return isCurrent(launchID) ? stopContinuing(restoring: existingID) : .done
        }
        guard isCurrent(launchID), self.client === client else {
            leaveLate(attached.connection)
            return .done
        }
        continuation = nil
        isAttaching = false
        if isAgentSilent {
            isAgentSilent = false
            notice = nil
        }
        outages += 1
        agentProcesses.register(attached.connection, owner: agentProcessOwner)
        connection = attached.connection
        await client.attach(attached.connection.transport, backlog: attached.backlog)
        return .done
    }

    /// Makes the chat ready as the recording left it, and tells the owner.
    private func resumeWork(after past: Past, restoring existingID: String?) {
        self.past = nil
        if past.end?.isComplete == false { isHistoryUnavailable = true }
        isAttaching = true
        var catchUp = CatchUp()
        // Before the queue moves: what it returns to the composer was given back before already.
        if !past.returned.isEmpty {
            let queue = queuedPrompts
            queuedPrompts = past.returned
            returnQueueToDraft()
            queuedPrompts = queue
        }
        var effects: [Event] = [.agent(.sessionStarted)]
        phase = past.failure.map(Phase.failed) ?? .ready
        if isAgentSessionIDConfirmed, let agentSessionID, agentSessionID != existingID { effects.append(.agentSessionIDConfirmed(agentSessionID)) }
        reportTitleAndUsage(into: &effects)
        if let failure = past.failure {
            effects.append(.failed(failure))
        } else if isTurnRunning {
            catchUp.reportedTurn = true
            effects.append(.agent(.activity))
        } else if past.followUp.goesOn {
            catchUp.followUp = past.followUp
            effects.append(.agent(.activity))
        }
        if let request = nextRequestToAnnounce {
            catchUp.reportedRequest = request.id
            effects.append(Self.attentionEvent(for: request))
        }
        catchUp.reportedWork = BackgroundWork(transcript)
        catchUp.reportedWork.report(since: BackgroundWork(), active: [], into: &effects)
        self.catchUp = catchUp
        emit(effects)
        if isTurnRunning {
            if isCancelling, let configuration { startCancelGrace(configuration.timing.cancelGrace) }
            if past.hasUnsentStop, let client, let agentSessionID {
                Task { await client.cancel(sessionId: agentSessionID, note: ACPNote(clears: Self.stopKey)) }
            }
        } else {
            if past.hasUnsentStop {
                // The app was closed while the stopped prompt was still being put together.
                returnQueueToDraft()
                journal?.setNote(nil, for: Self.stopKey)
            }
            // The app was closed between a turn's end and the next prompt, or before a prompt was out.
            sendNextQueuedPrompt()
        }
    }

    /// Ends the old agent and puts the chat where a start can begin. What it shows stays until the
    /// conversation is loaded again, and prompts the agent never got go back to the composer.
    private func stopContinuing(restoring existingID: String?) -> Continued {
        let conversation = isAgentSessionIDConfirmed ? agentSessionID : existingID
        let wasReady = catchUp != nil
        let work = BackgroundWork(transcript)
        queuedPrompts = (past?.returned ?? []) + queuedPrompts
        // Refused until the user signs in, and the agent that would have got it then is gone.
        if case let .prompt(_, source?) = pendingRetry {
            transcript.removeLastPrompt()
            queuedPrompts.insert(source, at: 0)
        }
        let wasWorking = isTurnRunning || isAwaitingUser || catchUp?.followUp.goesOn == true
        discardClient()
        transcript.endBackgroundWork()
        pendingRetry = nil
        turnError = nil
        if wasReady {
            var effects: [Event] = []
            BackgroundWork(transcript).report(since: work, active: [], into: &effects)
            if wasWorking { effects.append(.agent(.turnInterrupted)) }
            emit(effects)
        }
        return .failed(restoring: conversation)
    }

    /// For a connection that comes after the chat stopped waiting for it.
    func leaveLate(_ connection: ChatAgentConnection) {
        if isLeaving, let letGo = connection.letGo { letGo() } else { connection.terminateNow() }
    }

    /// Ends an agent that was found and not attached yet.
    func endContinuation() {
        let found = continuation
        continuation = nil
        found?.end()
    }

    // MARK: Folding the recording

    private func waitForPastEnd() async {
        guard past != nil, past?.end == nil else { return }
        await withCheckedContinuation { pastWaiters.append($0) }
    }

    /// Also when the recording is given up in the middle.
    func endPast() {
        past = nil
        isAttaching = false
        isAgentSilent = false
        resumePastWaiters()
    }

    private func resumePastWaiters() {
        let waiters = pastWaiters
        pastWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// The events that mean something else in a recording. False for the others.
    func foldPast(_ event: ACPEvent, transcript: inout ChatTranscript) -> Bool {
        switch event {
        case let .pastEnded(end):
            past?.end = end
            resumePastWaiters()
        case let .replayStarted(sessionId):
            past?.transcriptBeforeLoad = transcript
            transcript = newTranscript()
            use(session: sessionId, in: &transcript)
            transcript.beginReplay()
        case let .sessionLoaded(_, result):
            if transcript.isReplaying { transcript.endReplay() }
            let previous = past?.transcriptBeforeLoad
            past?.transcriptBeforeLoad = nil
            past?.hasSession = false
            switch result {
            case let .success(setup):
                transcript.apply(setup)
                sessionOpened(isConfirmed: true)
                isHistoryUnavailable = transcript.isMissingBeginning
            case .failure:
                transcript = previous ?? transcript
                past?.couldNotLoad = true
            }
        default:
            return false
        }
        return true
    }

    private func use(session id: String, in transcript: inout ChatTranscript) {
        agentSessionID = id
        transcript.sessionID = id
    }

    private func sessionOpened(isConfirmed: Bool) {
        isAgentSessionIDConfirmed = isConfirmed
        past?.hasSession = true
        past?.failure = nil
        pendingRetry = nil
    }

    /// What this side did, folded to what doing it left behind. Also for an answer to a request of an
    /// earlier run that only comes now.
    func foldRecorded(_ action: ACPRecordedAction, transcript: inout ChatTranscript) {
        switch action {
        case let .initialized(response):
            take(response)
            past?.isInitialized = true

        case let .sessionOpened(sessionId, setup, isNew):
            // Too late when the chat has gone another way since.
            guard past != nil else { return }
            use(session: sessionId, in: &transcript)
            transcript.apply(setup)
            sessionOpened(isConfirmed: !isNew)
            isHistoryUnavailable = transcript.items.isEmpty && (!isNew || past?.couldNotLoad == true)

        case let .promptSent(request, note):
            guard isOwnSession(request.sessionId) else { return }
            let shown = note.map { try? JSONDecoder().decode(ShownPrompt.self, from: $0) } ?? ShownPrompt(bubble: Self.bubble(for: request.prompt))
            if let bubble = shown?.bubble { transcript.appendUserPrompt(bubble) }
            transcript.dropPromptSuggestions()
            past?.dropWhatTheComposerHad()
            past?.failure = nil
            pendingRetry = nil
            turnError = nil
            isTurnRunning = true
            isCancelling = false
            hasUnseenEnd = false
            mayFollowUp = !transcript.backgroundWork.isEmpty
            turnCount += 1
            past?.hasUnsentStop = false
            runningPrompt = RunningPrompt(source: shown?.prompt.map(Self.prompt), blocks: request.prompt, isSent: true)

        case let .cancelSent(sessionId):
            // The connection answered the open requests with it, unless the app died in between.
            let unanswered: [JSONRPCID]
            if isOwnSession(sessionId) {
                guard isTurnRunning else { return }
                isCancelling = true
                unanswered = permissionRequests.filter { $0.subagentID == nil }.map(\.id)
                    + dropElicitations(where: { $0.sessionId != nil && $0.subagentID == nil }, transcript: &transcript)
                permissionRequests.removeAll { $0.subagentID == nil }
            } else {
                unanswered = dropRequests(ofSubagent: sessionId, transcript: &transcript)
            }
            if let client, !unanswered.isEmpty {
                Task {
                    for id in unanswered { await client.answerAsCancelled(id) }
                }
            }

        case let .permissionAnswered(id, outcome):
            guard let index = permissionRequests.firstIndex(where: { $0.id == id }) else { return }
            let request = permissionRequests.remove(at: index)
            if case let .selected(optionId) = outcome { markIfRefused(request, optionId: optionId, transcript: &transcript) }

        case let .elicitationAnswered(id, response):
            guard let elicitation = openElicitation(id) else { return }
            let outcome: ChatQuestionRecord.Outcome
            switch (response, elicitation.content) {
            case (.accept, .url):
                setElicitation(id) { $0.isAwaitingCompletion = true }
                outcome = .openedLink
            case let (.accept(content), .form(schema)):
                removeElicitation(id)
                outcome = .answered(Self.answers(content ?? [:], in: schema))
            case (.decline, _):
                removeElicitation(id)
                outcome = .declined
            case (.cancel, _):
                removeElicitation(id)
                outcome = .cancelled
            }
            if let recordID = elicitation.recordID { transcript.setQuestionOutcome(outcome, id: recordID) }

        case let .modeSet(sessionId, modeId):
            guard isOwnSession(sessionId) else { return }
            transcript.setCurrentMode(modeId)

        case let .configOptionSet(sessionId, configId, value, options):
            guard isOwnSession(sessionId) else { return }
            transcript.setConfigOption(configId, to: value, answer: options)

        case .loggedOut:
            pendingRetry = isAgentSessionIDConfirmed ? agentSessionID.map { .openSession(restoring: $0) } : nil
            if past != nil { past?.failure = signInFailure() } else if phase.isReady { phase = .failed(signInFailure()) }

        case .note(Self.stopKey, let data):
            past?.hasUnsentStop = data != nil
            if data != nil, let agentSessionID { foldRecorded(.cancelSent(sessionId: agentSessionID), transcript: &transcript) }

        case .noteCleared(Self.stopKey):
            past?.hasUnsentStop = false

        case .note(Self.deliveredKey, let data):
            if let id = runningPrompt?.source?.id, data == Data(id.uuidString.utf8) { runningPrompt?.isDelivered = true }

        case .note(Self.replyKey, _):
            break

        case .note(Self.composerKey, _):
            past?.dropWhatTheComposerHad()

        case let .note(key, data):
            guard let data else {
                queuedPrompts.removeAll { $0.id.uuidString == key }
                if let id = UUID(uuidString: key) { past?.takenOut.insert(id) }
                return
            }
            guard let prompt = (try? JSONDecoder().decode(KeptPrompt.self, from: data)).map(Self.prompt) else { return }
            past?.dropWhatTheComposerHad()
            if past?.returned.isEmpty == false, !isTurnRunning {
                // Queued before that run knew the turn had failed, so it goes back to the composer too.
                past?.returned.append(prompt)
                return
            }
            if let index = queuedPrompts.firstIndex(where: { $0.id == prompt.id }) { queuedPrompts[index] = prompt } else { queuedPrompts.append(prompt) }

        case let .noteCleared(key):
            queuedPrompts.removeAll { $0.id.uuidString == key }
        }
    }

    // MARK: Catching up

    /// Tells the owner what came of the time nobody was there: how a turn that ended then ended, and
    /// what the agent waits for now.
    func caughtUp(effects: inout [Event]) {
        guard let catchUp else { return }
        self.catchUp = nil
        let held = catchUp.withheld + effects
        effects = held.filter { if case .agentSessionIDConfirmed = $0 { true } else { false } }
        var isOver = false
        func last(_ matches: (Event) -> Bool) {
            guard let event = held.last(where: matches) else { return }
            effects.append(event)
            isOver = true
        }
        if !isTurnRunning {
            last {
                switch $0 {
                case .agent(.turnFinished), .agent(.turnFailed), .agent(.turnInterrupted): true
                default: false
                }
            }
            last { if case .failed = $0 { true } else { false } }
            last { if case .agent(.processExited) = $0 { true } else { false } }
        }
        if let request = nextRequestToAnnounce {
            if isOver || request.id != catchUp.reportedRequest { effects.append(Self.attentionEvent(for: request)) }
        } else if isTurnRunning, catchUp.reportedRequest != nil || !catchUp.reportedTurn {
            effects.append(.agent(.activity))
        } else if !isTurnRunning, !isOver, catchUp.reportedRequest != nil {
            effects.append(.agent(.attentionSettled))
        }
    }

    static func attentionEvent(for request: ChatPendingRequest) -> Event {
        switch request {
        case let .permission(request): attentionEvent(for: request)
        case let .elicitation(elicitation): attentionEvent(for: elicitation)
        }
    }

    // MARK: Keeping prompts

    /// A prompt as the journal keeps it from the moment the composer lets go of it until it is sent.
    private struct KeptPrompt: Codable {
        var id: UUID
        var text: String
        var attachments: [URL]
        var displayedAs: String?

        init(_ prompt: QueuedPrompt) {
            (id, text, attachments, displayedAs) = (prompt.id, prompt.text, prompt.attachments, prompt.displayedAs)
        }
    }

    /// How a prompt that was sent looks in the transcript, and what it was made from. Without a bubble
    /// it was sent again.
    private struct ShownPrompt: Codable {
        var bubble: [ContentBlock]?
        var prompt: KeptPrompt?
    }

    /// The key of the note that the user stopped the turn. The prompts have their ids for keys.
    static let stopKey = "stop"
    /// The key of the note with the id of the last prompt that got where the agent runs.
    private static let deliveredKey = "delivered"
    /// The key of the note that the composer's text was kept when the app let go of the chat.
    static let composerKey = "composer"
    /// The key of the note with the `ReplyState`.
    static let replyKey = "reply"

    /// What the owner was told about the last turn, and a reply without a prompt after it. The next run
    /// can't tell from the conversation alone, and would report an end twice or not at all.
    enum ReplyState: String {
        /// Everything so far.
        case reported
        /// A reply goes on.
        case open
        /// A turn has ended and that is kept back, because a reply may follow.
        case held

        init?(_ data: Data) { self.init(rawValue: String(decoding: data, as: UTF8.self)) }
    }

    func record(_ state: ReplyState) {
        journal?.setNote(Data(state.rawValue.utf8), for: Self.replyKey)
    }

    func keep(_ prompt: QueuedPrompt) {
        guard let journal else { return }
        journal.setNote(try? JSONEncoder().encode(KeptPrompt(prompt)), for: prompt.id.uuidString)
    }

    func forget(_ prompt: QueuedPrompt) {
        journal?.setNote(nil, for: prompt.id.uuidString)
    }

    func promptDelivered() {
        runningPrompt?.isDelivered = true
        if let id = runningPrompt?.source?.id { journal?.setNote(Data(id.uuidString.utf8), for: Self.deliveredKey) }
    }

    /// Call when a turn ends with its agent. A prompt that never got to the other machine, or on this Mac
    /// was still being put together, moves from the transcript to the front of the queue, which goes back to
    /// the composer: the transcript only shows what was sent. An app's own prompt has no use there and is
    /// left to whoever sent it.
    func takeBackUndeliveredPrompt(transcript: inout ChatTranscript) {
        guard let running = runningPrompt, configuration?.folder.isRemote == true ? !running.isDelivered : running.blocks == nil,
              let prompt = running.source, prompt.displayedAs == nil || journal != nil
        else { return }
        transcript.removeLastPrompt()
        queuedPrompts.insert(prompt, at: 0)
        runningPrompt = nil
    }

    private static func prompt(_ kept: KeptPrompt) -> QueuedPrompt {
        var prompt = QueuedPrompt(id: kept.id, text: kept.text, attachments: kept.attachments)
        prompt.displayedAs = kept.displayedAs
        return prompt
    }

    static func note(showing bubble: [ContentBlock]?, of prompt: QueuedPrompt?) -> ACPNote {
        ACPNote(data: try? JSONEncoder().encode(ShownPrompt(bubble: bubble, prompt: prompt.map(KeptPrompt.init))), clears: prompt?.id.uuidString)
    }

    /// Files by name, as the composer shows them.
    static func bubble(for prompt: [ContentBlock]) -> [ContentBlock] {
        prompt.map { block in
            let address: String? = switch block {
            case let .image(_, _, uri): uri
            case let .resource(resource): resource.uri
            default: nil
            }
            return address.flatMap(URL.init(string:)).map { linkBlock(for: $0) } ?? block
        }
    }

    // MARK: Waiting for the machine

    func followReachability() {
        guard let states = configuration?.reachability?() else { return }
        reachabilityTask = Task { [weak self] in
            for await isReachable in states {
                guard let self, !self.isShuttingDown else { return }
                guard self.isMachineReachable != isReachable else { continue }
                self.isMachineReachable = isReachable
                if !isReachable { self.outages += 1 }
            }
        }
    }

    /// Whether the agent's machine was out of reach at any time since `count` outages were known.
    func hadOutage(since count: Int?) -> Bool {
        isWaitingForMachine || outages != count
    }

    func waitUntilReachable() async {
        // A machine that answers for an agent that doesn't is as reachable as it gets.
        for await isWaiting in Observations({ self.isWaitingForMachine && !self.isAgentSilent }) where !isWaiting { return }
    }
}
