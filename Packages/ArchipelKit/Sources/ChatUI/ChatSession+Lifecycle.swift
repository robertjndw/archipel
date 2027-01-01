import ACPKit
import ArchipelCore
import Foundation

extension ChatSession {
    // MARK: Starting

    /// Installs the agent if needed, starts it and opens the conversation: the one to restore
    /// when the configuration names one, a new one otherwise. Returns once the chat is ready or
    /// failed. Call once; `retry()` starts again after a failure.
    ///
    /// Goes on with the agent of an earlier run instead when `Configuration.continuation` has one.
    /// The chat is then ready before this returns, which is when its agent is attached.
    public func start() async {
        guard let configuration, !hasStarted, !isShuttingDown else { return }
        hasStarted = true
        followReachability()
        await runStart(restoring: configuration.existingAgentSessionID, continuing: configuration.continuation)
    }

    /// Starts over after `phase` became `.failed` or `.ended`, such as after a terminal sign-in or
    /// a crash. Restores the conversation when there is one worth restoring, and resends a prompt
    /// that was refused for want of a sign-in.
    ///
    /// Pass `afterSignIn` once a terminal sign-in the app ran has finished. If the agent still
    /// wants a sign-in, while opening the session or for the prompt that is resent, the chat asks
    /// again and `notice` says the sign-in didn't finish. An agent that opens sessions signed out
    /// and has no prompt to resend cannot be caught out this way; it asks at the next prompt.
    public func retry(afterSignIn: Bool = false) async {
        guard let configuration, hasStarted, !isShuttingDown else { return }
        switch phase {
        case .failed(let failure):
            // The request to sign in stays up until a start works.
            if case .signInRequired = failure.reason { break }
            emit(.agent(.launched))
        case .ended: break
        case .starting, .ready: return
        }
        isCheckingSignIn = afterSignIn
        let restoring: String? = if isAgentSessionIDConfirmed {
            agentSessionID
        } else if let restoringID {
            // A restore that never finished, which the user still expects back.
            restoringID
        } else if agentSessionID == nil {
            configuration.existingAgentSessionID
        } else {
            // A new session that never saw a prompt: nothing in it to restore.
            nil
        }
        discardClient()
        await runStart(restoring: restoring)
    }

    /// Runs `launch` as a task of its own that `cancelStart()` can cancel wherever it waits.
    /// Cancelling the caller cancels it too.
    private func runStart(restoring existingID: String?, continuing find: (@Sendable () async -> ChatContinuation?)? = nil) async {
        startTask?.cancel()
        let task = Task {
            var restoring = existingID
            if let find {
                guard case let .failed(conversation) = await self.continueAgent(find, restoring: existingID) else { return }
                restoring = conversation
            }
            await self.launch(restoring: restoring)
        }
        startTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if startTask == task { startTask = nil }
    }

    /// Stops starting, wherever it is: installing, connecting, opening the conversation or
    /// signing in. A sign-in goes back to asking; anything else ends in a failure with Try Again.
    public func cancelStart() {
        guard configuration != nil, !isShuttingDown, case let .starting(step) = phase else { return }
        if step == .signingIn {
            cancelSignIn()
        } else {
            abandonStart(message: String(localized: "Starting \(agentName) was canceled."), reason: .canceled)
        }
    }

    /// Gives up on the start under way: whatever it was waiting for is cancelled or fails, since
    /// the agent is stopped, and the chat shows a failure with Try Again. The start's own code
    /// finds itself out of date after its await and returns without reporting anything.
    func abandonStart(message: String, reason: ChatFailure.Reason = .couldNotStart) {
        let details = stderrTail()
        generation += 1
        signInAttempt += 1
        startTask?.cancel()
        startTask = nil
        discardClient()
        var failure = ChatFailure.couldNotStart(agentName: agentName, message: message, details: details)
        failure.reason = reason
        fail(failure)
    }

    /// Gives the agent `limit` to answer `request`, a step of the start. When it does not, the
    /// start is abandoned; that stops the agent, which fails `request` through the closed
    /// connection, so nothing is left waiting and nothing is resumed twice.
    ///
    /// While the agent waits on the user for a question it asked, the clock stops; once the
    /// question is answered, the agent gets `limit` again. The same goes for time during which its
    /// machine was offline.
    func withDeadline<Result>(_ limit: Duration, launchID: Int, _ request: () async throws -> Result) async throws -> Result {
        let timer = Task { [weak self] in
            while true {
                let outages = self?.outages
                do {
                    try await Task.sleep(for: limit)
                } catch {
                    return
                }
                guard let self, self.isCurrent(launchID) else { return }
                if self.hadOutage(since: outages) {
                    self.heldDeadlines += 1
                    await self.waitUntilReachable()
                    continue
                }
                if !self.elicitations.isEmpty {
                    self.heldDeadlines += 1
                    await self.waitUntilNoElicitations()
                    continue
                }
                if let read = self.connection?.readStderr {
                    await read()
                    guard !Task.isCancelled, self.isCurrent(launchID) else { return }
                }
                self.abandonStart(message: String(localized: "\(self.agentName) didn't respond."))
                return
            }
        }
        defer { timer.cancel() }
        return try await request()
    }

    func launch(restoring existingID: String?) async {
        guard let configuration else { return }
        generation += 1
        let launchID = generation
        phase = .starting(.preparing)
        notice = nil
        connectedCapabilities = nil
        // A refused prompt survives a restart and goes out once the chat is ready; a refused
        // session setup is done again by this launch.
        if case .openSession = pendingRetry { pendingRetry = nil }

        // Progress goes through a stream so it is shown in the order it was reported, which
        // separate main actor tasks would not promise.
        let (progressUpdates, progressSink) = AsyncStream.makeStream(of: ChatLauncher.Progress.self, bufferingPolicy: .unbounded)
        let progressDisplay = Task { [weak self] in
            for await progress in progressUpdates {
                guard let self, self.isCurrent(launchID), case .starting = self.phase else { continue }
                self.showLaunchProgress(progress)
            }
        }
        let launch: ChatLaunch
        do {
            launch = try await configuration.resolveLaunch { progressSink.yield($0) }
            progressSink.finish()
            await progressDisplay.value
        } catch {
            progressSink.finish()
            await progressDisplay.value
            guard isCurrent(launchID) else { return }
            fail(launchFailure(error))
            return
        }
        guard isCurrent(launchID) else { return }
        resolvedLaunch = launch
        isBounded = launch.isBounded

        phase = .starting(.connecting)
        let connection: ChatAgentConnection
        do {
            connection = try await configuration.connect(launch, configuration.workingDirectory)
        } catch {
            guard isCurrent(launchID) else { return }
            fail(.couldNotStart(agentName: agentName, message: error.localizedDescription))
            return
        }
        guard isCurrent(launchID) else {
            // Started after the chat had given up on it.
            return leaveLate(connection)
        }
        agentProcesses.register(connection, owner: agentProcessOwner)
        journal = connection.journal
        let client = ACPClient(transport: connection.transport, limits: clientLimits)
        let inbox = EventInbox(textInterval: configuration.timing.textInterval)
        self.client = client
        self.connection = connection
        self.inbox = inbox
        closeReason = nil
        startReading(client, into: inbox)

        let response: InitializeResponse
        do {
            response = try await withDeadline(configuration.timing.request, launchID: launchID) {
                try await client.initialize(
                    clientInfo: configuration.clientInfo,
                    rendersTerminalOutput: configuration.rendersTerminalOutput,
                    features: configuration.features.subtracting(withheldFeatures)
                )
            }
        } catch {
            guard isCurrent(launchID) else { return }
            if case let .unsupportedProtocolVersion(version) = error as? ACPError {
                discardClient()
                fail(.unsupportedProtocolVersion(version, agentName: agentName))
            } else {
                await failToStart(error, launchID: launchID)
            }
            return
        }
        guard isCurrent(launchID) else { return }
        take(response)

        await openSession(restoring: existingID, launchID: launchID)
    }

    func take(_ response: InitializeResponse) {
        agentInfo = response.agentInfo
        agentCapabilities = response.agentCapabilities
        connectedCapabilities = response.agentCapabilities
        promptCapabilities = response.agentCapabilities.promptCapabilities
        authMethods = response.authMethods
    }

    private func showLaunchProgress(_ progress: ChatLauncher.Progress) {
        switch progress {
        case .checkingRegistry:
            phase = .starting(.preparing)
        case let .downloading(fraction):
            phase = .starting(.installing(agentName: agentName, fraction: fraction))
        case .installingPackages:
            phase = .starting(.installing(agentName: agentName, fraction: nil))
        case .done:
            phase = .starting(.connecting)
        }
    }

    /// Restores `existingID` the best way the agent offers, falling back to a new session when
    /// the agent no longer knows it, and makes the chat ready.
    func openSession(restoring existingID: String?, launchID: Int) async {
        guard let client, let configuration else { return }
        let directory = configuration.folder.agentPath
        let timing = configuration.timing
        restoringID = existingID
        if resolvedLaunch == nil {
            // An agent from an earlier run, whose session is opened again after a sign-in.
            let launch = try? await configuration.resolveLaunch { _ in }
            guard isCurrent(launchID) else { return }
            resolvedLaunch = launch
        }
        let meta = resolvedLaunch?.sessionMeta
        let offered = await configuration.mcpServers()
        guard isCurrent(launchID) else { return }
        let (servers, skipped) = MCPServer.supported(offered, by: agentCapabilities.mcpCapabilities)
        skippedMCPServers = skipped.compactMap(\.name)
        var hasRefusedPrompt = true
        do {
            var restored = false
            if let existingID, agentCapabilities.loadSession {
                phase = .starting(.restoringHistory)
                agentSessionID = existingID
                // The replay rebuilds the whole conversation; what is on screen from before a
                // retry would be shown twice otherwise.
                let previous = transcript
                transcriptBeforeLoad = previous
                transcript = newTranscript()
                isReplayPending = true
                do {
                    let setup = try await withDeadline(timing.loadSession, launchID: launchID) {
                        let setup = try await client.loadSession(id: existingID, cwd: directory, mcpServers: servers, meta: meta)
                        await waitForReplayEnd()
                        return setup
                    }
                    // Discarding the client mid-load already put the old transcript back.
                    guard isCurrent(launchID) else { return }
                    transcriptBeforeLoad = nil
                    transcript.apply(setup)
                    if case let .prompt(blocks, source) = pendingRetry {
                        hasRefusedPrompt = Self.hasRefusedPrompt(blocks, from: source, in: transcript, formerly: previous)
                    }
                    isHistoryUnavailable = transcript.isMissingBeginning
                    restored = true
                } catch {
                    await waitForReplayEnd()
                    guard isCurrent(launchID) else { return }
                    transcriptBeforeLoad = nil
                    transcript = previous
                    guard Self.isMissingSession(error) else { throw error }
                }
            } else if let existingID, agentCapabilities.sessionCapabilities.resume {
                agentSessionID = existingID
                do {
                    let setup = try await withDeadline(timing.request, launchID: launchID) {
                        try await client.resumeSession(id: existingID, cwd: directory, mcpServers: servers, meta: meta)
                    }
                    guard isCurrent(launchID) else { return }
                    transcript.apply(setup)
                    isHistoryUnavailable = transcript.items.isEmpty
                    restored = true
                } catch {
                    guard isCurrent(launchID) else { return }
                    guard Self.isMissingSession(error) else { throw error }
                }
            }

            if restored {
                isAgentSessionIDConfirmed = true
            } else {
                agentSessionID = nil
                let response = try await withDeadline(timing.request, launchID: launchID) {
                    try await client.newSession(cwd: directory, mcpServers: servers, meta: meta)
                }
                guard isCurrent(launchID) else { return }
                agentSessionID = response.sessionId
                isAgentSessionIDConfirmed = false
                transcript.apply(response.setup)
                isHistoryUnavailable = existingID != nil && transcript.items.isEmpty
            }
        } catch {
            guard isCurrent(launchID) else { return }
            if (error as? ACPError)?.isAuthenticationRequired == true {
                // Codex refuses `session/new` until signed in.
                pendingRetry = .openSession(restoring: existingID)
                fail(signInFailure())
                reportUnfinishedSignIn()
            } else {
                // Without an id it was the new session that failed.
                let isRestoring = existingID != nil && agentSessionID == existingID
                await failToStart(error, launchID: launchID, isRestoring: isRestoring)
            }
            return
        }

        restoringID = nil
        phase = .ready
        // A resent prompt is the agent's last chance to refuse; without one, the sign-in held.
        if case .prompt = pendingRetry {} else { isCheckingSignIn = false }
        if let message = Self.skippedServersNotice(skipped, agentName: agentName) { notice = message }
        var effects: [Event] = [.agent(.sessionStarted)]
        reportTitleAndUsage(into: &effects)
        emit(effects)
        if case let .prompt(blocks, source) = pendingRetry {
            pendingRetry = nil
            resubmit(blocks, from: source, isShown: hasRefusedPrompt, isKept: true)
        }
    }

    /// What to tell the user about servers that were left out, or nil when none were.
    static func skippedServersNotice(_ skipped: [MCPServer], agentName: String) -> String? {
        let names = skipped.compactMap(\.name)
        guard !names.isEmpty else { return nil }
        let list: String
        if names.count == 1 {
            list = names[0]
        } else {
            list = names.dropLast().joined(separator: ", ") + String(localized: " and ", comment: "Joins the last two names of a list") + names[names.count - 1]
        }
        if names.count == 1, let server = skipped.first(where: { $0.name != nil }) {
            let kind = switch server {
            case .http: String(localized: "HTTP servers")
            case .sse: String(localized: "SSE servers")
            default: String(localized: "this server type")
            }
            return String(localized: "\(list) wasn't connected: \(agentName) doesn't support \(kind).")
        }
        return String(localized: "\(list) weren't connected: \(agentName) doesn't support their server type.")
    }

    /// Whether the agent says that it does not have the session, as opposed to failing to load it.
    /// Agents report one they do not know in different ways: -32002, invalid params, or an internal
    /// error that says so only in its text, which some put into the error's data.
    static func isMissingSession(_ error: any Error) -> Bool {
        guard case let .rpc(error) = error as? ACPError else { return false }
        switch error.code {
        case JSONRPCError.resourceNotFound, JSONRPCError.invalidParams, JSONRPCError.methodNotFound: return true
        case JSONRPCError.authenticationRequired: return false
        default: break
        }
        let data = error.data.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
        let text = (error.message + " " + (data ?? "")).lowercased()
        // Both, since "command not found" says nothing about the session.
        return ["session", "conversation", "thread"].contains(where: text.contains)
            && ["not found", "no conversation", "no session", "no such", "no rollout", "unknown session", "invalid session", "not exist", "n't exist"]
            .contains(where: text.contains)
    }

    // MARK: Signing in

    /// Runs an agent-type sign-in method from `.failed` with `.signInRequired`, then carries on
    /// with what needed it: opening the session, or the prompt that was refused. Terminal-type
    /// methods are the app's to run; call `retry()` after them.
    public func authenticate(methodId: String) async {
        guard case let .failed(failure) = phase, case .signInRequired = failure.reason, !isShuttingDown else { return }
        guard let client, closeReason == nil else {
            await retry()
            return
        }
        let launchID = generation
        signInAttempt += 1
        let attempt = signInAttempt
        notice = nil
        phase = .starting(.signingIn)
        do {
            try await client.authenticate(methodId: methodId)
        } catch {
            guard isCurrent(launchID), attempt == signInAttempt else { return }
            if case .connectionClosed = error as? ACPError {
                await failToStart(error, launchID: launchID)
                return
            }
            phase = .failed(failure)
            notice = String(localized: "Signing in to \(agentName) didn't finish. \(Self.readableMessage(error))")
            return
        }
        guard isCurrent(launchID), attempt == signInAttempt else { return }
        let retry = pendingRetry
        pendingRetry = nil
        switch retry {
        case let .openSession(existingID):
            await openSession(restoring: existingID, launchID: launchID)
        case let .prompt(blocks, source):
            phase = .ready
            resubmit(blocks, from: source)
        case nil:
            phase = .ready
        }
    }

    /// Stops waiting for a sign-in started with `authenticate(methodId:)`, such as one in a
    /// browser the user gave up on, and asks again. There is no time limit on a sign-in, so this
    /// is the way out. The agent keeps running and may still finish the abandoned attempt; its
    /// answer is ignored, and signing in again asks it again.
    public func cancelSignIn() {
        guard case .starting(.signingIn) = phase, !isShuttingDown else { return }
        signInAttempt += 1
        notice = nil
        phase = .failed(signInFailure())
    }

    func signInFailure() -> ChatFailure {
        ChatFailure.signInRequired(agentName: agentName, methods: configuration?.signInMethods?(authMethods) ?? authMethods)
    }

    /// Says so when the agent refused right after `retry(afterSignIn: true)`. Call after the
    /// chat went back to asking.
    func reportUnfinishedSignIn() {
        guard isCheckingSignIn else { return }
        isCheckingSignIn = false
        notice = String(localized: "Signing in to \(agentName) didn't finish.")
    }

    // MARK: Stopping

    /// Ends the chat: cancels a running turn, closes the agent's input and gives it a few seconds
    /// to exit before stopping it. The transcript stays; no events are sent from here on.
    ///
    /// With `limit`, this returns once the agent exited or that much time passed, and sends
    /// SIGTERM to its process group if it is still running then. A restart needs that: it must not
    /// start a new agent on the same conversation while the old one may still be working on it.
    /// Without a limit, this returns when the agent is gone, after the usual grace period.
    ///
    /// `closingSession` also sends `session/close` when the agent offers it, so the agent frees
    /// what it holds for the conversation. Closing deletes nothing: the conversation can still be
    /// loaded later. For a chat that is going away, such as a closed tab; not for a restart, which
    /// reopens the same conversation right after. The agent gets at most a second for it, and at
    /// most half of `limit`.
    ///
    /// `deletingConversation` also has the agent forget the conversation, when it offers that, for
    /// one nobody will ever look for. After the close, since an agent may still write to a
    /// conversation it has open. It gets as long as the close.
    public func shutDown(exitWithin limit: Duration? = nil, closingSession: Bool = false, deletingConversation: Bool = false) async {
        guard !isShuttingDown else { return }
        drainHeldText()
        isShuttingDown = true
        let client = self.client
        let connection = self.connection
        let runningSession = isAgentReplying ? agentSessionID : nil
        let closableSession = closingSession && agentCapabilities.sessionCapabilities.close && closeReason == nil
            ? openAgentSessionID
            : nil
        let unwantedConversation = deletingConversation && canDeleteSessions ? openAgentSessionID : nil
        startTask?.cancel()
        agentProcesses.markEnding(connection)
        endContinuation()
        endLocally()
        guard let client else { return }
        // Closing the input alone leaves an agent in the middle of a turn free to run tools
        // until it notices; Claude's adapter takes seconds to.
        if let runningSession { await client.cancel(sessionId: runningSession) }
        let started = ContinuousClock.now
        let bound = min(Self.sessionCloseLimit, (limit ?? Self.sessionCloseLimit * 2) / (unwantedConversation == nil ? 2 : 3))
        if let closableSession {
            _ = await runBounded(bound) { try await client.closeSession(id: closableSession) }
        }
        if let unwantedConversation {
            _ = await runBounded(bound) { try await client.deleteSession(id: unwantedConversation) }
        }
        guard let limit, let connection else {
            await client.shutdown()
            return
        }
        // Both came out of the same budget: the caller is waiting on `limit` as a whole.
        await connection.stop(client, exitWithin: max(.zero, limit - (ContinuousClock.now - started)))
    }

    /// The longest `shutDown(closingSession: true)` waits for `session/close`.
    static let sessionCloseLimit: Duration = .seconds(1)

    /// The session open on the current agent, nil while one is still being opened or restored.
    var openAgentSessionID: String? {
        guard client != nil, connectedCapabilities != nil else { return nil }
        if case .starting = phase { return nil }
        return agentSessionID
    }

    /// Stops the agent at once without waiting, for app quit. One that goes on without the app is let
    /// go of instead, and `Configuration.continuation` finds it in the next run.
    ///
    /// Also after `shutDown()`, which may still be giving the agent time to exit, and for agents a
    /// retry or a cancelled start left exiting: those are signalled again, since nothing else
    /// would end them once the app is gone.
    ///
    /// `isComposerKept` says that the caller has what is in the composer and gives it to the next chat,
    /// which then leaves out what the journal knows of it.
    public func terminateNow(isComposerKept: Bool = false) {
        // Must come first: events that arrive once the agent has ended are ignored. Only text: a turn that
        // just failed would return its queue to the composer after the caller has read it. The journal
        // returns it in the next run instead.
        drainHeldText()
        // Before the agent is let go of, which closes the journal. While a recording is folded, the
        // composer doesn't have what that returns to it yet.
        if isComposerKept, !isShuttingDown, past == nil { journal?.setNote(Data(), for: Self.composerKey) }
        agentProcesses.terminate(owner: agentProcessOwner)
        guard !isShuttingDown else { return }
        isShuttingDown = true
        isLeaving = true
        // What ends here ends for this run only, and the next one must not read that it did.
        journal?.close()
        startTask?.cancel()
        endLocally()
    }

    /// At app quit: signals every agent process any chat started that may still be running,
    /// including those of chats already let go of while their agent was being stopped.
    public static func terminateAllAgents() {
        AgentProcessRegistry.shared.terminateAll()
    }

    private func endLocally() {
        endFollowUp()
        inbox = nil
        reachabilityTask?.cancel()
        endPast()
        catchUp = nil
        connectedCapabilities = nil
        abandonLoad()
        replayEnded()
        transcript.endCompactions()
        if isTurnRunning { transcript.endTurn(nil) }
        endTurnState()
        dropAllRequests(transcript: &transcript)
        // The process is stopped by whoever ended the chat; nothing here needs it any more.
        client = nil
        connection = nil
        if case .ended = phase { return }
        phase = .ended(ChatEnding(exitCode: nil, isClean: true, message: String(localized: "This chat has ended.")))
    }

    /// Lets go of the current client without hearing from it again, and stops its process.
    func discardClient() {
        drainHeldText()
        endFollowUp()
        let client = self.client
        agentProcesses.markEnding(connection)
        endContinuation()
        endPast()
        catchUp = nil
        self.client = nil
        connection = nil
        inbox = nil
        connectedCapabilities = nil
        abandonLoad()
        replayEnded()
        // A compaction goes with the process. Background calls are left to `.closed`, which
        // reports them as over to the owner.
        transcript.endCompactions()
        if isTurnRunning {
            takeBackUndeliveredPrompt(transcript: &transcript)
            transcript.endTurn(nil)
        }
        endTurnState()
        dropAllRequests(transcript: &transcript)
        if let client {
            Task { await client.shutdown() }
        }
    }

    /// Puts back the transcript a `session/load` under way was replacing. With the client gone,
    /// neither the end of the replay nor the load's failure is ever folded, so the half-replayed
    /// conversation would stay on screen, still taken for a replay.
    private func abandonLoad() {
        if let previous = transcriptBeforeLoad {
            transcriptBeforeLoad = nil
            transcript = previous
        }
        if transcript.isReplaying { transcript.endReplay() }
    }

    // MARK: Failing

    func fail(_ failure: ChatFailure) {
        phase = .failed(failure)
        emit(.failed(failure))
    }

    /// A start that broke after the process was spawned. The process is stopped, and its stderr
    /// usually says why.
    private func failToStart(_ error: any Error, launchID: Int, isRestoring: Bool = false) async {
        if let read = connection?.readStderr {
            await read()
            guard isCurrent(launchID) else { return }
        }
        let details = stderrTail()
        let message: String = if let reason = closeReason ?? (error as? ACPError).flatMap(Self.closeReason) {
            reason == .endOfStream || reason == .closedByClient
                ? String(localized: "\(agentName) quit while starting.")
                : String(localized: "\(agentName) quit while starting. \(reason.description).")
        } else {
            Self.readableMessage(error)
        }
        discardClient()
        if isRestoring, case .rpc = error as? ACPError {
            fail(.couldNotRestore(agentName: agentName, error: message, details: details))
        } else {
            fail(.couldNotStart(agentName: agentName, message: message, details: details))
        }
    }

    private static func closeReason(_ error: ACPError) -> ACPCloseReason? {
        if case let .connectionClosed(reason) = error { reason } else { nil }
    }

    func launchFailure(_ error: any Error) -> ChatFailure {
        Self.launchFailure(error, agentName: agentName)
    }

    nonisolated static func launchFailure(_ error: any Error, agentName: String) -> ChatFailure {
        let message = readableMessage(error)
        switch error as? ChatLaunchError {
        case .nodeMissing(_, .some):
            return ChatFailure(reason: .nodeMissing, title: String(localized: "Node.js Is Required"), message: message)
        case .nodeMissing:
            return ChatFailure(
                reason: .nodeMissing, title: String(localized: "Node.js Is Required"),
                message: String(localized: "\(agentName) needs Node.js to run as a chat. Install it from nodejs.org or with Homebrew, then try again.")
            )
        case let .installFailed(_, _, _, details):
            return ChatFailure(reason: .installFailed, title: String(localized: "Can't Install \(agentName)"), message: message, details: details)
        case .notInRegistry, .unsupportedDistribution:
            return ChatFailure(reason: .installFailed, title: String(localized: "Can't Install \(agentName)"), message: message)
        case .cliNotInstalled, .commandNotFound, .registryUnreachable, .adapterNotInstalled, .machineFailed, nil:
            return .couldNotStart(agentName: agentName, message: message)
        }
    }

    nonisolated static func readableMessage(_ error: any Error) -> String {
        if case let .rpc(rpc) = error as? ACPError, !rpc.message.isEmpty { return rpc.message }
        return error.localizedDescription
    }
}
