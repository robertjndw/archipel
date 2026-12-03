import ACPKit
import ArchipelCore
@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ChatMCPServerTests {
    nonisolated private static let stdio = MCPServer.stdio(name: "Files", command: "/bin/files", args: ["--ro"], env: [.init(name: "K", value: "v")])
    nonisolated private static let http = MCPServer.http(name: "Docs", url: "https://docs.test/mcp", headers: [])
    nonisolated private static let sse = MCPServer.sse(name: "Linear", url: "https://linear.test/sse", headers: [])

    private static func wire(_ servers: [MCPServer]) throws -> JSONValue {
        try JSONValue(encoding: servers)
    }

    @Test func newSessionCarriesTheServers() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(mcpHTTP: true))
        let harness = ChatHarness(script: script, mcpServers: { [Self.stdio, Self.http] })
        try await harness.start()
        let new = try #require(harness.agent().requests(ACPMethod.sessionNew).first)
        #expect(new.params["mcpServers"] == (try Self.wire([Self.stdio, Self.http])))
        #expect(harness.session.skippedMCPServers.isEmpty)
        #expect(harness.session.notice == nil)
        await harness.session.shutDown()
    }

    @Test func loadAndResumeCarryTheServers() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        let loading = ChatHarness(script: script, existingSessionID: "s-old", mcpServers: { [Self.stdio] })
        try await loading.start()
        let load = try loading.agent().requests(ACPMethod.sessionLoad).first
        #expect(load?.params["mcpServers"] == (try Self.wire([Self.stdio])))
        await loading.session.shutDown()

        script.initialize = .result(ScriptedAgent.initializeResult(resume: true))
        let resuming = ChatHarness(script: script, existingSessionID: "s-old", mcpServers: { [Self.stdio] })
        try await resuming.start()
        let resume = try resuming.agent().requests(ACPMethod.sessionResume).first
        #expect(resume?.params["mcpServers"] == (try Self.wire([Self.stdio])))
        await resuming.session.shutDown()
    }

    @Test func fallbackToANewSessionKeepsTheServers() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        script.load = .error(JSONRPCError.resourceNotFound, "Session not found")
        let harness = ChatHarness(script: script, existingSessionID: "s-gone", mcpServers: { [Self.stdio] })
        try await harness.start()
        let agent = try harness.agent()
        let expected = try Self.wire([Self.stdio])
        #expect(agent.requests(ACPMethod.sessionLoad).first?.params["mcpServers"] == expected)
        #expect(agent.requests(ACPMethod.sessionNew).first?.params["mcpServers"] == expected)
        await harness.session.shutDown()
    }

    @Test func serversTheAgentCannotReachAreLeftOutAndNamed() async throws {
        let harness = ChatHarness(mcpServers: { [Self.stdio, Self.http, Self.sse] })
        try await harness.start()
        let new = try #require(harness.agent().requests(ACPMethod.sessionNew).first)
        #expect(new.params["mcpServers"] == (try Self.wire([Self.stdio])))
        #expect(harness.session.skippedMCPServers == ["Docs", "Linear"])
        #expect(harness.session.notice == "Docs and Linear were not connected: Fake Agent does not support their server type.")
        await harness.session.shutDown()
    }

    @Test func oneSkippedServerNamesItsTransport() async throws {
        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(mcpHTTP: true))
        let harness = ChatHarness(script: script, mcpServers: { [Self.http, Self.sse] })
        try await harness.start()
        #expect(harness.session.skippedMCPServers == ["Linear"])
        #expect(harness.session.notice == "Linear was not connected: Fake Agent does not support SSE servers.")
        await harness.session.shutDown()
    }

    @Test func theServerListIsAskedAgainOnRetry() async throws {
        let calls = Locked(0)
        var script = ScriptedAgent.Script()
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required"), .result(["sessionId": "s-new"])]
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: [["id": "k", "name": "Key", "type": "agent"]]))
        let harness = ChatHarness(script: script, mcpServers: {
            let call = calls.withLock { $0 += 1; return $0 }
            return [.stdio(name: "Files", command: "/bin/files", args: [], env: [.init(name: "N", value: "\(call)")])]
        })
        await harness.session.start()
        #expect(harness.session.phase.failure != nil)
        #expect(calls.withLock { $0 } == 1)

        await harness.session.authenticate(methodId: "k")
        #expect(harness.session.phase == .ready)
        #expect(calls.withLock { $0 } == 2)
        let requests = try harness.agent().requests(ACPMethod.sessionNew)
        #expect(requests.count == 2)
        #expect(requests[0].params["mcpServers"]?.arrayValue?.first?["env"] == [["name": "N", "value": "1"]])
        #expect(requests[1].params["mcpServers"]?.arrayValue?.first?["env"] == [["name": "N", "value": "2"]])
        await harness.session.shutDown()
    }

    @Test func skippedNamesResetOnEachAttempt() async throws {
        let servers = Locked<[MCPServer]>([Self.sse])
        var script = ScriptedAgent.Script()
        script.newSession = [.error(JSONRPCError.authenticationRequired, "Authentication required"), .result(["sessionId": "s-new"])]
        script.initialize = .result(ScriptedAgent.initializeResult(authMethods: [["id": "k", "name": "Key", "type": "agent"]]))
        let harness = ChatHarness(script: script, mcpServers: { servers.withLock { $0 } })
        await harness.session.start()
        #expect(harness.session.skippedMCPServers == ["Linear"])
        servers.withLock { $0 = [] }
        await harness.session.authenticate(methodId: "k")
        #expect(harness.session.skippedMCPServers.isEmpty)
        await harness.session.shutDown()
    }

    // MARK: Config to wire

    private static func config(
        _ transport: MCPServerConfig.Transport,
        name: String = " Linear ",
        command: String = " /bin/tool ",
        arguments: String = "-y 'two words'",
        url: String = " https://x.test/mcp ",
        variables: [MCPServerConfig.Variable] = [],
        isEnabled: Bool = true
    ) -> MCPServerConfig {
        MCPServerConfig(name: name, isEnabled: isEnabled, transport: transport, command: command, arguments: arguments, url: url, variables: variables)
    }

    @Test func stdioConfigBecomesAServerWithTrimmedFields() {
        let variable = MCPServerConfig.Variable(name: "TOKEN")
        let empty = MCPServerConfig.Variable(name: "EMPTY")
        let server = MCPServer(Self.config(.stdio, variables: [variable, empty]), values: [variable.id: " abc "])
        #expect(server == .stdio(
            name: "Linear", command: "/bin/tool", args: ["-y", "two words"],
            env: [.init(name: "TOKEN", value: " abc "), .init(name: "EMPTY", value: "")]
        ))
    }

    @Test func remoteConfigOmitsEmptyHeaders() {
        let filled = MCPServerConfig.Variable(name: "Authorization")
        let empty = MCPServerConfig.Variable(name: "X-Team")
        let values = [filled.id: "Bearer x"]
        #expect(MCPServer(Self.config(.http, variables: [filled, empty]), values: values)
            == .http(name: "Linear", url: "https://x.test/mcp", headers: [.init(name: "Authorization", value: "Bearer x")]))
        #expect(MCPServer(Self.config(.sse, variables: [empty]), values: [:]) == .sse(name: "Linear", url: "https://x.test/mcp", headers: []))
    }

    @Test func unusableConfigsGiveNoServer() {
        #expect(MCPServer(Self.config(.stdio, isEnabled: false), values: [:]) == nil)
        #expect(MCPServer(Self.config(.stdio, name: "  "), values: [:]) == nil)
        #expect(MCPServer(Self.config(.stdio, command: " "), values: [:]) == nil)
        #expect(MCPServer(Self.config(.stdio, arguments: "'open"), values: [:]) == nil)
        #expect(MCPServer(Self.config(.http, url: "not a url"), values: [:]) == nil)
        #expect(MCPServer(Self.config(.http, variables: [MCPServerConfig.Variable(name: "")]), values: [:]) == nil)
    }
}
