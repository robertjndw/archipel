import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatSessionHistoryTests {
    private static let authMethods: [JSONValue] = [
        ["id": "chat-gpt", "name": "ChatGPT"],
        ["id": "login", "name": "Log in", "type": "terminal", "args": ["--login"]],
    ]

    private static func page(_ ids: [String], next: String? = nil) -> ScriptedAgent.Reply {
        let sessions = JSONValue.array(ids.map { ["sessionId": .string($0), "cwd": "/repo", "title": .string("Chat \($0)")] })
        guard let next else { return .result(["sessions": sessions]) }
        return .result(["sessions": sessions, "nextCursor": .string(next)])
    }

    /// A chat that sent one prompt, so its conversation is worth restoring.
    private func startConfirmed(_ harness: ChatHarness) async throws {
        try await harness.start()
        let agent = try harness.agent()
        let promptID = try await harness.send("Hi")
        try agent.finishPrompt(promptID)
        try await waitUntil("the turn ends") { !harness.session.isTurnRunning }
        #expect(harness.session.isAgentSessionIDConfirmed)
    }

    // MARK: What the agent offers

    @Test func offersFollowTheConnectedAgent() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(list: true, delete: true, logout: true))
        let harness = ChatHarness(script: script)
        #expect(!harness.session.canListSessions)
        #expect(!harness.session.canSignOut)
        try await harness.start()
        #expect(harness.session.canListSessions)
        #expect(harness.session.canDeleteSessions)
        #expect(harness.session.canSignOut)
        try await harness.send("Hi")
        // Signing out mid-turn would pull the ground from under the turn.
        #expect(!harness.session.canSignOut)
        await harness.session.shutDown()
        #expect(!harness.session.canListSessions)
        #expect(!harness.session.canDeleteSessions)
    }

    @Test func anAgentWithoutTheMethodsIsNotAsked() async throws {
        let harness = ChatHarness()
        try await harness.start()
        #expect(!harness.session.canListSessions)
        #expect(!harness.session.canDeleteSessions)
        #expect(!harness.session.canSignOut)
        await #expect(throws: ChatSessionRequestError.unsupported) { _ = try await harness.session.listSessions() }
        await #expect(throws: ChatSessionRequestError.unsupported) { try await harness.session.deleteSession(id: "old") }
        #expect(await harness.session.signOut() == false)
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionList).isEmpty)
        #expect(agent.requests(ACPMethod.logout).isEmpty)
        await harness.session.shutDown()
    }

    // MARK: Listing and deleting

    @Test func listingGoesPageByPage() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(list: true))
        script.list = [Self.page(["a", "b"], next: "c2"), Self.page(["c"])]
        let harness = ChatHarness(script: script)
        try await harness.start()

        let first = try await harness.session.listSessions(cwd: "/repo")
        #expect(first.sessions.map(\.id) == ["a", "b"])
        #expect(first.nextCursor == "c2")
        let second = try await harness.session.listSessions(cwd: "/repo", cursor: "c2")
        #expect(second.sessions.map(\.id) == ["c"])
        #expect(second.nextCursor == nil)

        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionList).map(\.params) == [["cwd": "/repo"], ["cwd": "/repo", "cursor": "c2"]])
        await harness.session.shutDown()
    }

    @Test func aSignInRequestFromTheListLeavesTheChatAlone() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods, list: true))
        script.list = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        let harness = ChatHarness(script: script)
        try await harness.start()
        harness.clearEvents()

        await #expect { _ = try await harness.session.listSessions() } throws: {
            ($0 as? ACPError)?.isAuthenticationRequired == true
        }
        #expect(harness.session.phase == .ready)
        #expect(harness.session.canListSessions)
        #expect(harness.session.notice == nil)
        #expect(harness.events.isEmpty)
        #expect(harness.launchCount == 1)
        await harness.session.shutDown()
    }

    @Test func aListTheAgentNeverAnswersTimesOut() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(list: true))
        script.list = [.silent]
        // The start has to answer in this time as well, which a busy Mac doesn't always manage.
        for limit in [1, 5, 25] {
            let harness = ChatHarness(script: script, timing: ChatSession.Timing(request: .seconds(limit)))
            await harness.session.start()
            guard harness.session.phase == .ready else { continue }
            await #expect(throws: ChatSessionRequestError.timedOut) { _ = try await harness.session.listSessions() }
            #expect(harness.session.phase == .ready)
            await harness.session.shutDown()
            return
        }
        Issue.record("the chat never got ready")
    }

    @Test func deletingRefusesTheOpenConversation() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(delete: true))
        let harness = ChatHarness(script: script)
        try await harness.start()

        await #expect(throws: ChatSessionRequestError.conversationIsOpen) { try await harness.session.deleteSession(id: "s-new") }
        try await harness.session.deleteSession(id: "older")

        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionDelete).map(\.params) == [["sessionId": "older"]])
        #expect(harness.session.phase == .ready)
        await harness.session.shutDown()
    }

    // MARK: Signing out

    @Test func signingOutAsksForSignInAndATerminalSignInRestoresTheConversation() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true, authMethods: Self.authMethods, logout: true))
        let harness = ChatHarness(script: script)
        try await startConfirmed(harness)
        harness.clearEvents()

        #expect(await harness.session.signOut())
        #expect(try harness.agent().requests(ACPMethod.logout).count == 1)
        let failure = try #require(harness.session.phase.failure)
        #expect(failure == ChatFailure.signInRequired(agentName: "Fake Agent", methods: [
            AuthMethod(id: "chat-gpt", name: "ChatGPT"),
            AuthMethod(id: "login", name: "Log in", type: .terminal, args: ["--login"]),
        ]))
        #expect(harness.events == [.failed(failure)])
        #expect(!harness.session.canSignOut)

        await harness.session.retry(afterSignIn: true)
        #expect(harness.session.phase == .ready)
        #expect(harness.launchCount == 2)
        #expect(try harness.agent().requests(ACPMethod.sessionLoad).first?.params["sessionId"] == "s-new")
        #expect(harness.session.agentSessionID == "s-new")
        #expect(harness.session.notice == nil)
        await harness.session.shutDown()
    }

    @Test func signingOutThenInThroughTheAgentReopensTheConversation() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true, authMethods: Self.authMethods, logout: true))
        let harness = ChatHarness(script: script)
        try await startConfirmed(harness)

        #expect(await harness.session.signOut())
        await harness.session.authenticate(methodId: "chat-gpt")
        #expect(harness.session.phase == .ready)
        let agent = try harness.agent()
        #expect(harness.launchCount == 1)
        #expect(agent.requests(ACPMethod.sessionLoad).map { $0.params["sessionId"] } == ["s-new"])
        #expect(agent.requests(ACPMethod.sessionNew).count == 1)
        await harness.session.shutDown()
    }

    @Test func aRefusedSignOutLeavesTheChatAndSaysWhy() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(logout: true))
        script.logout = .error(JSONRPCError.internalError, "Keychain locked")
        let harness = ChatHarness(script: script)
        try await harness.start()
        harness.clearEvents()

        #expect(await harness.session.signOut() == false)
        #expect(harness.session.phase == .ready)
        #expect(harness.session.notice == "Couldn't sign out of Fake Agent. Keychain locked")
        #expect(harness.events.isEmpty)
        await harness.session.shutDown()
    }

    @Test func noSignOutWhileATurnRuns() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(logout: true))
        let harness = ChatHarness(script: script)
        try await harness.start()
        try await harness.send("Hi")
        #expect(await harness.session.signOut() == false)
        #expect(try harness.agent().requests(ACPMethod.logout).isEmpty)
        #expect(harness.session.isTurnRunning)
        await harness.session.shutDown()
    }

    // MARK: Retrying after a terminal sign-in

    @Test func aSignInThatDidNotTakeAsksAgainAndSaysSo() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        let harness = ChatHarness(script: script)
        await harness.session.start()
        #expect(harness.session.phase.failure != nil)
        #expect(harness.session.notice == nil)

        await harness.session.retry(afterSignIn: true)
        #expect(harness.launchCount == 2)
        #expect(harness.session.phase.failure?.title == "Sign In to Fake Agent")
        #expect(harness.session.notice == "Signing in to Fake Agent didn't finish.")

        // A plain retry is no claim that anything was signed in to.
        await harness.session.retry()
        #expect(harness.session.phase.failure?.title == "Sign In to Fake Agent")
        #expect(harness.session.notice == nil)
        await harness.session.shutDown()
    }

    @Test func aResentPromptThatIsRefusedAgainSaysTheSignInDidNotTake() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        let harness = ChatHarness(script: script)
        try await harness.start()
        let promptID = try await harness.send("Explain this repo")
        try harness.agent().failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for") { harness.session.phase.failure != nil }

        await harness.session.retry(afterSignIn: true)
        // Ready at first: this agent only refuses the prompt.
        #expect(harness.session.notice == nil)
        let second = try harness.agent()
        try await waitUntil("the prompt is resent") { second.requests(ACPMethod.sessionPrompt).count == 1 }
        try second.failPrompt(second.requests(ACPMethod.sessionPrompt)[0].id, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for again") { harness.session.phase.failure != nil }
        #expect(harness.session.notice == "Signing in to Fake Agent didn't finish.")
        await harness.session.shutDown()
    }

    @Test func aSignInThatTookClearsTheCheck() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        let harness = ChatHarness(script: script)
        await harness.session.start()
        harness.editTemplate { $0.newSession = [.result(["sessionId": "s-2"])] }

        await harness.session.retry(afterSignIn: true)
        #expect(harness.session.phase == .ready)
        #expect(harness.session.notice == nil)
        // A refusal much later is a new sign-out, not this sign-in failing.
        let promptID = try await harness.send("Hi")
        try harness.agent().failPrompt(promptID, code: JSONRPCError.authenticationRequired, message: "Authentication required")
        try await waitUntil("sign-in is asked for") { harness.session.phase.failure != nil }
        #expect(harness.session.notice == nil)
        await harness.session.shutDown()
    }

    @Test func theTerminalSignInRunsTheChatsOwnLaunch() async throws {
        let base = ChatLaunch(
            executable: URL(fileURLWithPath: "/usr/local/bin/agent"), arguments: ["acp"],
            environment: ["PATH": "/usr/bin:/bin", "MODE": "chat"]
        )
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: Self.authMethods))
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        let harness = ChatHarness(script: script, resolveLaunch: { _ in base })
        await harness.session.start()
        guard case let .signInRequired(_, terminalMethods)? = harness.session.phase.failure?.reason,
              let method = terminalMethods.first
        else {
            Issue.record("expected a terminal method")
            return
        }

        let launch = try await harness.session.terminalSignInLaunch(for: method)
        #expect(launch == ChatLaunch(executable: base.executable, arguments: ["acp", "--login"], environment: base.environment))
        await #expect(throws: ChatSessionRequestError.notATerminalMethod) {
            _ = try await harness.session.terminalSignInLaunch(for: AuthMethod(id: "chat-gpt", name: "ChatGPT"))
        }
        await harness.session.shutDown()
    }

    // MARK: Closing the session

    @Test func shuttingDownClosesTheSessionWhenTheAgentCan() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(close: true))
        for _ in 0..<5 {
            let harness = ChatHarness(script: script)
            try await harness.start()
            let agent = try harness.agent()
            try await harness.send("Hi")

            let elapsed = await ContinuousClock().measure {
                await harness.session.shutDown(exitWithin: .seconds(5), closingSession: true)
            }
            // The close may have been given up on, as an agent on a busy Mac can be too late.
            guard elapsed < ChatSession.sessionCloseLimit else { continue }

            // Cancelled first, then closed: the agent must stop working before it lets go.
            let methods = agent.received.compactMap { message -> String? in
                switch message {
                case let .request(_, method, _), let .notification(method, _): method
                default: nil
                }
            }
            #expect(methods.suffix(2) == [ACPMethod.sessionCancel, ACPMethod.sessionClose])
            #expect(agent.requests(ACPMethod.sessionClose).map(\.params) == [["sessionId": "s-new"]])
            #expect(agent.requests(ACPMethod.sessionDelete).isEmpty)
            #expect(harness.session.phase.ending?.isClean == true)
            return
        }
        Issue.record("the agent never answered in time")
    }

    @Test func noCloseWithoutTheCapabilityOrTheAsking() async throws {
        let unable = ChatHarness()
        try await unable.start()
        await unable.session.shutDown(closingSession: true)
        #expect(try unable.agent().requests(ACPMethod.sessionClose).isEmpty)

        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(close: true))
        let restarting = ChatHarness(script: script)
        try await restarting.start()
        await restarting.session.shutDown(exitWithin: .seconds(5))
        #expect(try restarting.agent().requests(ACPMethod.sessionClose).isEmpty)

        let quitting = ChatHarness(script: script)
        try await quitting.start()
        quitting.session.terminateNow()
        #expect(try quitting.agent().requests(ACPMethod.sessionClose).isEmpty)
    }

    @Test func noCloseForASessionThatNeverOpened() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(close: true))
        script.newSession = [.silent]
        let harness = ChatHarness(script: script)
        let starting = Task { await harness.session.start() }
        try await waitUntil("the session is being opened") {
            harness.latestAgent?.requests(ACPMethod.sessionNew).count == 1
        }
        await harness.session.shutDown(closingSession: true)
        await starting.value
        #expect(try harness.agent().requests(ACPMethod.sessionClose).isEmpty)
    }

    @Test func aCloseTheAgentNeverAnswersDoesNotHoldShutdownUp() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(close: true))
        script.close = .silent
        // Waiting out the request's own cancellation grace would take two seconds.
        let isQuick = try await isEverQuicker(than: .seconds(1.5)) {
            let harness = ChatHarness(script: script, exits: false)
            try await harness.start()
            let agent = try harness.agent()

            let elapsed = await ContinuousClock().measure {
                await harness.session.shutDown(exitWithin: .milliseconds(200), closingSession: true)
            }

            #expect(harness.terminations.withLock { $0 } == 1)
            // On a busy Mac the agent may not have read it yet when the time is up.
            return agent.requests(ACPMethod.sessionClose).count == 1 ? elapsed : .seconds(60)
        }
        #expect(isQuick)
    }
}
