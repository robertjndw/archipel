import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing
import TestSupport

/// Ways out of a chat that hangs: deadlines while starting, cancelling a start or a sign-in, a
/// turn that ignores Stop, and shutting down an agent in the middle of a turn.
@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatSessionStoppingTests {
    /// Short enough to wait out, long enough for an in-memory agent that does answer.
    private static let quickDeadlines = ChatSession.Timing(request: .milliseconds(400), loadSession: .milliseconds(400))
    private static let quickGrace = ChatSession.Timing(cancelGrace: .milliseconds(100))

    private static let authMethods: [JSONValue] = [
        ["id": "browser", "name": "Sign In with Browser", "type": "agent"],
    ]

    // MARK: Deadlines

    @Test func anAgentThatNeverInitializesFailsWithItsStderr() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .silent
        let harness = ChatHarness(script: script, stderr: "waiting for something\n", timing: Self.quickDeadlines)
        await harness.session.start()
        let failure = try #require(harness.session.phase.failure)
        #expect(failure.reason == .couldNotStart)
        #expect(failure.title == "Can't Start Fake Agent")
        #expect(failure.message == "Fake Agent didn't respond.")
        #expect(failure.details == "waiting for something")
        #expect(harness.events == [.failed(failure)])
        // The agent was stopped: its end of the pipe sees end of input.
        let agent = try harness.agent()
        try await waitUntil("the agent's input closes") { (try? agent.agentText("s-new", "late")) == nil }
        #expect(harness.session.connection == nil)
        #expect(harness.session.client == nil)
    }

    @Test func aSessionThatNeverOpensFailsAndTryAgainStartsOver() async throws {
        // The second start has the same limit as the first, which has to run out. A busy Mac may need a longer one.
        for limit in [0.4, 5, 25] {
            var script = ScriptedAgent.Script()
            script.newSession = [.silent]
            let harness = ChatHarness(script: script, timing: ChatSession.Timing(request: .seconds(limit), loadSession: .seconds(limit)))
            await harness.session.start()
            #expect(harness.session.phase.failure?.message == "Fake Agent didn't respond.")

            harness.editTemplate { $0.newSession = [.result(["sessionId": "s-2"])] }
            await harness.session.retry()
            if limit < 25, harness.session.phase.failure?.message == "Fake Agent didn't respond." { continue }
            #expect(harness.session.phase == .ready)
            #expect(harness.session.agentSessionID == "s-2")
            // Without the first of these the chat would go on being shown as failed while it starts.
            #expect(harness.events.suffix(2) == [.agent(.launched), .agent(.sessionStarted)])
            #expect(harness.launchCount == 2)
            await harness.session.shutDown()
            return
        }
    }

    @Test func aRestoreThatTimesOutIsRestoredAgainOnRetry() async throws {
        for limit in [0.4, 5, 25] {
            var script = ScriptedAgent.Script()
            script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
            script.load = .silent
            let timing = ChatSession.Timing(request: .seconds(limit), loadSession: .seconds(limit))
            let harness = ChatHarness(script: script, existingSessionID: "s-old", timing: timing)
            await harness.session.start()
            #expect(harness.session.phase.failure?.message == "Fake Agent didn't respond.")

            harness.editTemplate { $0.load = .result([:]) }
            await harness.session.retry()
            if limit < 25, harness.session.phase.failure?.message == "Fake Agent didn't respond." { continue }
            #expect(harness.session.phase == .ready)
            let agent = try harness.agent()
            #expect(agent.requests(ACPMethod.sessionLoad).first?.params["sessionId"] == "s-old")
            #expect(agent.requests(ACPMethod.sessionNew).isEmpty)
            await harness.session.shutDown()
            return
        }
    }

    @Test func aRestoreGivenUpOnMidReplayPutsTheEarlierConversationBack() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let first = try harness.agent()
        let promptID = try await harness.send("Hi")
        try first.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        first.close()
        try await waitUntil("the chat ends") { harness.session.phase.ending != nil }
        let before = harness.session.transcript.readableItems

        harness.editTemplate {
            $0.load = .silent
            $0.replay = [
                #"{"sessionUpdate":"user_message_chunk","content":{"type":"text","text":"Hi"}}"#,
                #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Half of"}}"#,
            ]
        }
        let retry = Task { await harness.session.retry() }
        try await waitUntil("part of the history is replayed") {
            harness.session.transcript.readableItems.contains("agent: Half of")
        }
        harness.session.cancelStart()
        await retry.value
        #expect(harness.session.phase.failure?.message == "Starting Fake Agent was canceled.")
        #expect(harness.session.transcript.readableItems == before)
        #expect(!harness.session.transcript.isReplaying)
    }

    // MARK: Cancelling a start

    @Test func cancellingWhileInstallingStopsTheInstall() async throws {
        let sawCancellation = Locked(false)
        let harness = ChatHarness(resolveLaunch: { progress in
            progress(.downloading(fraction: 0.1))
            // Stands in for a download, which ends when its task is cancelled.
            try? await Task.sleep(for: .seconds(30))
            sawCancellation.withLock { $0 = Task.isCancelled }
            throw CancellationError()
        })
        let start = Task { await harness.session.start() }
        try await waitUntil("installing shows") {
            harness.session.phase == .starting(.installing(agentName: "Fake Agent", fraction: 0.1))
        }
        harness.session.cancelStart()
        let failure = try #require(harness.session.phase.failure)
        #expect(failure.reason == .canceled)
        #expect(failure.message == "Starting Fake Agent was canceled.")
        // The user did it, so it is no news to them.
        #expect(failure.statusEvent == nil)
        await start.value
        #expect(sawCancellation.withLock { $0 })
        // Nothing the abandoned start does afterwards changes what is shown.
        #expect(harness.session.phase.failure == failure)
        #expect(harness.events == [.failed(failure)])
        #expect(harness.launchCount == 0)
    }

    @Test func cancellingWhileConnectingStopsTheAgent() async throws {
        var script = ScriptedAgent.Script()
        script.newSession = [.silent]
        let harness = ChatHarness(script: script)
        let start = Task { await harness.session.start() }
        try await waitUntil("the agent is asked for a session") {
            harness.launchCount == 1 && (try? harness.agent().requests(ACPMethod.sessionNew).isEmpty) == false
        }
        harness.session.cancelStart()
        await start.value
        #expect(harness.session.phase.failure?.message == "Starting Fake Agent was canceled.")
        let agent = try harness.agent()
        try await waitUntil("the agent's input closes") { (try? agent.agentText("s-new", "late")) == nil }
    }

    @Test func cancellingASignInAsksAgain() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required"), .result(["sessionId": "s-new"])]
        script.authenticate = .silent
        let harness = ChatHarness(script: script)
        await harness.session.start()
        let asking = try #require(harness.session.phase.failure)

        let signIn = Task { await harness.session.authenticate(methodId: "browser") }
        try await waitUntil("signing in") { harness.session.phase == .starting(.signingIn) }
        harness.session.cancelStart()
        #expect(harness.session.phase == .failed(asking))

        // The agent is still there, and signing in again works.
        let agent = try harness.agent()
        agent.editScript { $0.authenticate = .result([:]) }
        await harness.session.authenticate(methodId: "browser")
        #expect(harness.session.phase == .ready)
        #expect(harness.launchCount == 1)
        await harness.session.shutDown()
        // The abandoned attempt fails with the connection and changes nothing.
        await signIn.value
        #expect(harness.session.phase.ending != nil)
    }

    // MARK: Stopping a turn

    @Test func aTurnThatIgnoresStopEndsTheChatOnTheSecondPress() async throws {
        let patient = ChatHarness(timing: ChatSession.Timing(cancelGrace: .seconds(600)))
        try await patient.start()
        try await patient.send("Loop forever")
        await patient.session.cancel()
        #expect(patient.session.isCancelling)
        #expect(!patient.session.isCancelIgnored)
        // A second press during the grace does nothing.
        await patient.session.cancel()
        #expect(patient.session.phase == .ready)
        await patient.session.shutDown()

        let harness = ChatHarness(timing: Self.quickGrace)
        try await harness.start()
        try await harness.send("Loop forever")
        await harness.session.cancel()
        try await waitUntil("Stop works again") { harness.session.isCancelIgnored }
        harness.clearEvents()
        await harness.session.cancel()
        let ending = try #require(harness.session.phase.ending)
        #expect(ending.message == "Fake Agent was stopped.")
        #expect(ending.isClean)
        #expect(!harness.session.isTurnRunning)
        #expect(!harness.session.isCancelling)
        #expect(!harness.session.isCancelIgnored)
        #expect(harness.session.transcript.lastStopReason == .cancelled)
        #expect(harness.events == [.agent(.processExited(code: 0))])
        #expect(harness.terminations.withLock { $0 } == 1)
        #expect(harness.session.client == nil)
    }

    @Test func aTurnThatEndsDuringTheGraceLeavesStopAlone() async throws {
        let harness = ChatHarness(timing: Self.quickGrace)
        try await harness.start()
        let promptID = try await harness.send("Work")
        await harness.session.cancel()
        try harness.agent().finishPrompt(promptID, stopReason: "cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        // The grace runs out after the turn ended; nothing is armed for the next turn.
        try await harness.send("Next")
        try await Task.sleep(for: .milliseconds(200))
        #expect(!harness.session.isCancelIgnored)
        await harness.session.shutDown()
    }

    @Test func aPromptFailedAsCancelledAfterStopIsAStopNotAnError() async throws {
        let harness = ChatHarness(timing: Self.quickGrace)
        try await harness.start()
        let promptID = try await harness.send("Work")
        await harness.session.cancel()
        harness.clearEvents()
        try harness.agent().failPrompt(promptID, code: JSONRPCError.requestCancelled, message: "Request cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.turnError == nil)
        #expect(harness.session.transcript.lastStopReason == .cancelled)
        #expect(!harness.session.isCancelling)
        #expect(harness.events.contains(.agent(.turnInterrupted)))
        await harness.session.shutDown()
    }

    @Test func aPromptFailedAsCancelledWithoutStopIsStillAnError() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let promptID = try await harness.send("Work")
        try harness.agent().failPrompt(promptID, code: JSONRPCError.requestCancelled, message: "Request cancelled")
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.turnError == "The response couldn't be completed: Request cancelled")
        await harness.session.shutDown()
    }

    // MARK: Shutting down

    @Test func shuttingDownMidTurnCancelsTheTurnFirst() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let agent = try harness.agent()
        try await harness.send("Edit everything")
        await harness.session.shutDown()
        // Sent before shutDown returns, but the fake agent reads it on its own task.
        try await waitUntil("the agent receives the cancel") {
            !agent.notifications(ACPMethod.sessionCancel).isEmpty
        }
        #expect(agent.notifications(ACPMethod.sessionCancel) == [["sessionId": "s-new"]])
        #expect(harness.session.client == nil)
        #expect(harness.session.connection == nil)
    }

    @Test func aBoundedShutdownStopsAnAgentThatDoesNotExit() async throws {
        let harness = ChatHarness(exits: false)
        try await harness.start()
        try await harness.send("Work")
        await harness.session.shutDown(exitWithin: .milliseconds(50))
        #expect(harness.terminations.withLock { $0 } == 1)
    }

    @Test func aBoundedShutdownLeavesAnAgentThatExitsAlone() async throws {
        let harness = ChatHarness()
        try await harness.start()
        await harness.session.shutDown(exitWithin: .milliseconds(50))
        #expect(harness.terminations.withLock { $0 } == 0)
    }

    @Test func quittingWhileAShutdownWaitsStillStopsTheAgent() async throws {
        let harness = ChatHarness(exits: false)
        harness.session.agentProcesses = AgentProcessRegistry()
        try await harness.start()
        await harness.session.shutDown()
        #expect(harness.terminations.withLock { $0 } == 0)
        harness.session.terminateNow()
        #expect(harness.terminations.withLock { $0 } == 1)
    }

    @Test func quittingReachesAgentsLeftExitingByTryAgain() async throws {
        var script = ScriptedAgent.Script()
        script.newSession = [.silent]
        let harness = ChatHarness(script: script, timing: Self.quickDeadlines)
        harness.session.agentProcesses = AgentProcessRegistry()
        await harness.session.start()
        #expect(harness.session.phase.failure != nil)
        await harness.session.retry()
        #expect(harness.launchCount == 2)
        harness.session.terminateNow()
        // Both the agent the failed start let go of and the current one.
        #expect(harness.terminations.withLock { $0 } == 2)
    }

    @Test func quittingReachesAgentsOfChatsAlreadyLetGo() async throws {
        let registry = AgentProcessRegistry()
        let closed = ChatHarness(exits: false)
        let open = ChatHarness(exits: false)
        closed.session.agentProcesses = registry
        open.session.agentProcesses = registry
        try await closed.start()
        try await open.start()
        await closed.session.shutDown()
        registry.terminateAll()
        #expect(closed.terminations.withLock { $0 } == 1)
        #expect(open.terminations.withLock { $0 } == 1)
        await open.session.shutDown()
    }

    @Test func theRegistryLetsGoOfAgentsThatExited() {
        let registry = AgentProcessRegistry()
        let signalled = Locked<[String]>([])
        let exited = Locked(false)
        func connection(_ name: String, exited: @escaping @Sendable () -> Bool) -> ChatAgentConnection {
            ChatAgentConnection(
                transport: InMemoryTransport.pair().0,
                terminateNow: { signalled.withLock { $0.append(name) } },
                hasExited: exited
            )
        }
        let owner = UUID()
        registry.register(connection("first", exited: { exited.withLock { $0 } }), owner: owner)
        registry.register(connection("other", exited: { false }), owner: UUID())
        #expect(registry.count == 2)
        registry.terminate(owner: owner)
        #expect(signalled.withLock { $0 } == ["first"])
        exited.withLock { $0 = true }
        #expect(registry.count == 1)
        registry.terminateAll()
        #expect(signalled.withLock { $0 } == ["first", "other"])
    }

    /// Quitting lets go of an agent that goes on without the app, unless the chat was ending it.
    @Test func quittingEndsOnlyWhatHasToEnd() {
        let registry = AgentProcessRegistry()
        let log = Locked<[String]>([])
        func connection(_ name: String, goesOn: Bool) -> ChatAgentConnection {
            var connection = ChatAgentConnection(transport: InMemoryTransport.pair().0, terminateNow: { log.withLock { $0.append("end \(name)") } })
            if goesOn { connection.letGo = { log.withLock { $0.append("let go \(name)") } } }
            return connection
        }
        let owner = UUID()
        let ending = connection("ending", goesOn: true)
        for connection in [connection("local", goesOn: false), connection("remote", goesOn: true), ending] { registry.register(connection, owner: owner) }
        registry.markEnding(ending)
        registry.terminate(owner: owner)
        #expect(log.withLock { $0 } == ["end local", "let go remote", "end ending"])
    }

    /// A connection can take as long as a machine is offline, and come when nobody wants it any more.
    @Test(arguments: [false, true]) func anAgentThatComesTooLateIsNotLeftBehind(isQuitting: Bool) async {
        let gate = Gate()
        let log = Locked<[String]>([])
        let session = ChatSession(configuration: .init(
            agentName: "Late", workingDirectory: "/repo", clientInfo: Implementation(name: "tests", version: "1"),
            resolveLaunch: { _ in ChatLaunch(executable: URL(filePath: "/usr/bin/true")) },
            connect: { _, _ in
                await gate.pass()
                return ChatAgentConnection(
                    transport: InMemoryTransport.pair().0, terminateNow: { log.withLock { $0.append("end") } }, letGo: { log.withLock { $0.append("let go") } }
                )
            }
        ))
        let starting = Task { await session.start() }
        await gate.reached()
        if isQuitting { session.terminateNow() } else { await session.shutDown() }
        gate.open()
        await starting.value
        #expect(log.withLock { $0 } == [isQuitting ? "let go" : "end"])
    }

    // MARK: Answers that arrive too late

    @Test func aSettingAnsweredAfterTheChatMovedOnIsIgnored() async throws {
        var script = ScriptedAgent.Script()
        script.setConfigOption = .silent
        let harness = ChatHarness(script: script)
        try await harness.start()
        let change = Task { await harness.session.setControl("model", to: "fast") }
        let agent = try harness.agent()
        try await waitUntil("the change is asked for") { !agent.requests(ACPMethod.sessionSetConfigOption).isEmpty }
        // The request fails as the connection closes, after the chat already ended: no notice
        // about a setting of a session that is gone.
        await harness.session.shutDown()
        await change.value
        #expect(harness.session.notice == nil)
    }

    // MARK: Attachments

    @Test func anImageThatCannotBeReadGoesAsALink() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("locked.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: image.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: image.path) }

        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(image: true))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let agent = try harness.agent()
        harness.session.addAttachments([image])
        #expect(harness.session.send())
        // The bubble is there before the prompt is even built.
        #expect(harness.session.transcript.items.count == 1)
        try await waitUntil("the prompt arrives") { !agent.requests(ACPMethod.sessionPrompt).isEmpty }
        let prompt = try #require(agent.requests(ACPMethod.sessionPrompt).first?.params["prompt"]?.arrayValue)
        #expect(prompt.map { $0["type"] } == ["resource_link"])
        await harness.session.shutDown()
    }
}
