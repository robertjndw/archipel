import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

/// Scripted agents behind a service, one per call, with what happened to their processes.
private final class ServiceHarness: Sendable {
    let launched = Locked<[ScriptedAgent]>([])
    let terminations = Locked(0)
    let exitWaits = Locked(0)
    let service: ChatAgentService

    init(
        script: ScriptedAgent.Script,
        exits: Bool = true,
        timing: ChatSession.Timing = ChatSession.Timing(request: .seconds(40), loadSession: .seconds(40)),
        resolveLaunch: (@Sendable (@escaping @Sendable (ChatLauncher.Progress) -> Void) async throws -> ChatLaunch)? = nil
    ) {
        let launched = launched
        let terminations = terminations
        let exitWaits = exitWaits
        service = ChatAgentService(configuration: ChatSession.Configuration(
            agentName: "Fake Agent",
            workingDirectory: "/repo",
            clientInfo: Implementation(name: "archipel-tests", version: "1.0"),
            resolveLaunch: resolveLaunch ?? { _ in ChatLaunch(executable: URL(fileURLWithPath: "/usr/bin/true")) },
            connect: { _, _ in
                let (client, agentEnd) = InMemoryTransport.pair()
                launched.withLock { $0.append(ScriptedAgent(agentEnd, script: script)) }
                return ChatAgentConnection(
                    transport: client,
                    terminateNow: {
                        terminations.withLock { $0 += 1 }
                        agentEnd.closeNow()
                    },
                    waitForExit: { _ in
                        exitWaits.withLock { $0 += 1 }
                        return exits
                    }
                )
            },
            timing: timing
        ))
    }

    func agent(sourceLocation: SourceLocation = #_sourceLocation) throws -> ScriptedAgent {
        try #require(launched.withLock { $0.last }, sourceLocation: sourceLocation)
    }

    var launchCount: Int { launched.withLock { $0.count } }
}

extension ScriptedAgent {
    /// Whether the client closed the connection: what the agent writes then goes nowhere.
    var isDisconnected: Bool {
        (try? agentText("probe", "probe")) == nil
    }
}

/// What a service call came to. The calls only throw `ChatAgentServiceError`; closures do not
/// infer typed throws, so anything else would be a test bug and is recorded as one.
private func outcome<Value: Sendable>(
    _ call: @escaping @Sendable () async throws -> Value
) async -> Result<Value, ChatAgentServiceError> {
    do {
        return .success(try await call())
    } catch let error as ChatAgentServiceError {
        return .failure(error)
    } catch {
        Issue.record("unexpected error \(error)")
        return .failure(.failed("\(error)"))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(3)))
struct ChatAgentServiceTests {
    private static let authMethods: [JSONValue] = [
        ["id": "chat-gpt", "name": "ChatGPT"],
        ["id": "login", "name": "Log in", "type": "terminal", "args": ["--login"]],
    ]

    private static func page(_ ids: [String], next: String? = nil) -> ScriptedAgent.Reply {
        let sessions = JSONValue.array(ids.map { ["sessionId": .string($0), "cwd": "/repo"] })
        guard let next else { return .result(["sessions": sessions]) }
        return .result(["sessions": sessions, "nextCursor": .string(next)])
    }

    private static func script(list: Bool = false, delete: Bool = false, logout: Bool = false) -> ScriptedAgent.Script {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: authMethods, list: list, delete: delete, logout: logout))
        return script
    }

    @Test func listsEveryPageWithoutOpeningASessionAndStopsTheAgent() async throws {
        var script = Self.script(list: true)
        script.list = [Self.page(["a", "b"], next: "c2"), Self.page(["b", "c"], next: "c3"), Self.page(["d"])]
        let harness = ServiceHarness(script: script)

        let sessions = try await harness.service.sessions(in: "/repo")

        #expect(sessions.map(\.id) == ["a", "b", "c", "d"])
        let agent = try harness.agent()
        #expect(agent.requests(ACPMethod.sessionList).map(\.params) == [
            ["cwd": "/repo"], ["cwd": "/repo", "cursor": "c2"], ["cwd": "/repo", "cursor": "c3"],
        ])
        #expect(agent.requests(ACPMethod.sessionNew).isEmpty)
        #expect(agent.requests(ACPMethod.sessionLoad).isEmpty)
        // Nothing beyond the basics is advertised to a connection nobody looks at.
        let capabilities = agent.requests(ACPMethod.initialize).first?.params["clientCapabilities"]
        #expect(capabilities?["elicitation"] == nil)
        #expect(capabilities?["_meta"] == nil)
        #expect(harness.exitWaits.withLock { $0 } == 1)
        try await waitUntil("the agent is disconnected") { agent.isDisconnected }
        #expect(harness.launchCount == 1)
    }

    @Test func pagingStopsAtTheLimitOrARepeatedCursor() async throws {
        var endless = Self.script(list: true)
        endless.list = [Self.page(["a"], next: "c1"), Self.page(["b"], next: "c2"), Self.page(["c"], next: "c3")]
        let limited = ServiceHarness(script: endless)
        #expect(try await limited.service.sessions(in: nil, pageLimit: 2).map(\.id) == ["a", "b"])
        #expect(try limited.agent().requests(ACPMethod.sessionList).map(\.params) == [[:], ["cursor": "c1"]])
        #expect(try await limited.service.listing(in: nil, pageLimit: 2).isCut)

        var stuck = Self.script(list: true)
        stuck.list = [Self.page(["a"], next: "same")]
        let repeating = ServiceHarness(script: stuck)
        #expect(try await repeating.service.sessions(in: nil).map(\.id) == ["a"])
        #expect(try repeating.agent().requests(ACPMethod.sessionList).count == 2)
        #expect(try await !repeating.service.listing(in: nil, pageLimit: 5).isCut)
    }

    @Test func anAgentWithoutTheMethodIsUnsupported() async throws {
        let harness = ServiceHarness(script: Self.script())

        #expect(await outcome { try await harness.service.sessions(in: "/repo") } == .failure(.unsupported))
        #expect(await outcome { try await harness.service.delete("s1"); return true } == .failure(.unsupported))
        #expect(await outcome { try await harness.service.signOut(); return true } == .failure(.unsupported))

        #expect(harness.launchCount == 3)
        for agent in harness.launched.withLock({ $0 }) {
            #expect(agent.requests(ACPMethod.sessionList).isEmpty)
            #expect(agent.requests(ACPMethod.sessionDelete).isEmpty)
            #expect(agent.requests(ACPMethod.logout).isEmpty)
            try await waitUntil("the agent is disconnected") { agent.isDisconnected }
        }
    }

    @Test func deletingAndSigningOutSendTheirRequests() async throws {
        let harness = ServiceHarness(script: Self.script(delete: true, logout: true))
        try await harness.service.delete("old")
        #expect(try harness.agent().requests(ACPMethod.sessionDelete).map(\.params) == [["sessionId": "old"]])
        try await harness.service.signOut()
        #expect(try harness.agent().requests(ACPMethod.logout).count == 1)
        #expect(harness.launched.withLock { $0 }.allSatisfy { $0.requests(ACPMethod.sessionNew).isEmpty })
    }

    @Test func aSignInRequestCarriesTheAgentsMethods() async throws {
        var script = Self.script(list: true)
        script.list = [.error(JSONRPCError.authenticationRequired, "Authentication required")]
        let harness = ServiceHarness(script: script)

        let result = await outcome { try await harness.service.sessions(in: "/repo") }

        let expected = ChatFailure.signInRequired(agentName: "Fake Agent", methods: [
            AuthMethod(id: "chat-gpt", name: "ChatGPT"),
            AuthMethod(id: "login", name: "Log in", type: .terminal, args: ["--login"]),
        ])
        #expect(result == .failure(.signInRequired(expected)))
        let agent = try harness.agent()
        try await waitUntil("the agent is disconnected") { agent.isDisconnected }
    }

    @Test func otherRefusalsAreFailuresForTheUser() async throws {
        var script = Self.script(delete: true)
        script.delete = .error(JSONRPCError.internalError, "Disk full")
        let harness = ServiceHarness(script: script)
        #expect(await outcome { try await harness.service.delete("old"); return true } == .failure(.failed("Disk full")))
    }

    @Test func aSilentAgentTimesOutAndIsStopped() async throws {
        var script = Self.script(list: true)
        script.initialize = .silent
        let harness = ServiceHarness(script: script, exits: false, timing: ChatSession.Timing(request: .milliseconds(100)))

        let result = await outcome { try await harness.service.sessions(in: "/repo") }

        guard case let .failure(.couldNotStart(failure)) = result else {
            Issue.record("expected a start failure, got \(result)")
            return
        }
        #expect(failure.message == "Fake Agent didn't respond.")
        #expect(harness.terminations.withLock { $0 } == 1)
    }

    @Test func aListTheAgentNeverAnswersTimesOutAndIsStopped() async throws {
        var script = Self.script(list: true)
        script.list = [.silent]
        // The limit also applies to the start. A busy Mac can reach it before the list is asked for, so it
        // gets more time then.
        for limit in [0.1, 3, 25] {
            let harness = ServiceHarness(script: script, exits: false, timing: ChatSession.Timing(request: .seconds(limit)))
            let result = await outcome { try await harness.service.sessions(in: "/repo") }
            guard try !harness.agent().requests(ACPMethod.sessionList).isEmpty else { continue }
            #expect(result == .failure(.failed("Fake Agent didn't respond.")))
            #expect(harness.terminations.withLock { $0 } == 1)
            return
        }
        Issue.record("the list was never asked for")
    }

    @Test func cancellingTheCallerCancelsTheRequestAndStopsTheAgent() async throws {
        var script = Self.script(list: true)
        script.list = [.silent]
        // Far longer than the test may run: only the cancel can end the wait.
        let harness = ServiceHarness(script: script, timing: ChatSession.Timing(request: .seconds(120)))

        let call = Task { await outcome { try await harness.service.sessions(in: "/repo") } }
        try await waitUntil("the list is asked for") {
            harness.launched.withLock { $0.last }?.requests(ACPMethod.sessionList).count == 1
        }
        call.cancel()

        #expect(await call.value == .failure(.cancelled))
        let agent = try harness.agent()
        #expect(harness.exitWaits.withLock { $0 } == 1)
        try await waitUntil("the agent is disconnected") { agent.isDisconnected }
    }

    @Test func aCancelledCallerStartsNothing() async throws {
        let harness = ServiceHarness(script: Self.script(list: true))
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await outcome { try await harness.service.sessions(in: "/repo") }
        }
        #expect(await call.value == .failure(.cancelled))
        #expect(harness.launchCount == 0)
    }

    @Test func refusesToInstallWhenTheConfigurationSaysSo() async throws {
        let harness = ServiceHarness(script: Self.script(list: true), resolveLaunch: { _ in
            throw ChatLaunchError.adapterNotInstalled(agentName: "Fake Agent")
        })
        #expect(await outcome { try await harness.service.sessions(in: "/repo") } == .failure(.notInstalled))
        #expect(harness.launchCount == 0)
    }

    @Test func aLaunchThatFailsIsAStartFailure() async throws {
        let harness = ServiceHarness(script: Self.script(list: true), resolveLaunch: { _ in
            throw ChatLaunchError.nodeMissing(agentName: "Fake Agent")
        })
        guard case let .failure(.couldNotStart(failure)) = await outcome({ try await harness.service.sessions(in: nil) }) else {
            Issue.record("expected a start failure")
            return
        }
        #expect(failure.reason == .nodeMissing)
    }
}
