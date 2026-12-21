import ACPKit
import AgentKit
@testable import ChatUI
import Foundation
import Testing

struct BoundedChatLaunchTests {
    private let profile = URL(filePath: "/support/profiles/chat.sb")
    private let launch = ChatLaunch(
        executable: URL(filePath: "/opt/agent"),
        arguments: ["--acp"],
        environment: ["PATH": "/usr/bin:/bin", "KEEP": "me"]
    )

    @Test func wrappingRunsTheAgentThroughSandboxExec() throws {
        let wrapped = try launch.wrapped(profile: profile)
        #expect(wrapped.executable == URL(filePath: "/usr/bin/sandbox-exec"))
        #expect(wrapped.arguments == ["-f", profile.path, "--", "/opt/agent", "--acp"])
        #expect(wrapped.environment == launch.environment)
    }

    @Test func anExecutableThatIsNotAFileCannotBeWrapped() {
        let remote = ChatLaunch(executable: URL(string: "https://example.com/agent")!, arguments: [], environment: [:])
        #expect(throws: BoundedLaunchError.relativeExecutable("https://example.com/agent")) {
            try remote.wrapped(profile: profile)
        }
    }

    @Test func aSignInAfterWrappingStillAppendsAfterTheAgentsOwnArguments() throws {
        let method = AuthMethod(id: "login", name: "Log in", type: .terminal, args: ["--login"], env: ["TOKEN_HINT": "1"])
        let signIn = try launch.wrapped(profile: profile).forTerminalAuth(method)
        #expect(signIn.arguments == ["-f", profile.path, "--", "/opt/agent", "--acp", "--login"])
        #expect(signIn.environment["TOKEN_HINT"] == "1")
        #expect(signIn.environment["KEEP"] == "me")
    }

    @Test func boundingAppendsArgumentsAndTheBoundedVariablesWin() {
        let support = ACPSupport(
            registryID: "x",
            launch: .cli(arguments: ["acp"]),
            sharesConversationIDs: false,
            boundedArguments: ["--no-sandbox"],
            boundedEnvironment: ["KEEP": "bounded", "NEW": "1"]
        )
        let bounded = launch.bounded(by: support)
        #expect(bounded.arguments == ["--acp", "--no-sandbox"])
        #expect(bounded.environment == ["PATH": "/usr/bin:/bin", "KEEP": "bounded", "NEW": "1"])
        #expect(bounded.executable == launch.executable)
    }

    @Test func aSupportWithNoBoundedFieldsChangesNothing() {
        let support = ACPSupport(registryID: "x", launch: .cli(arguments: ["acp"]), sharesConversationIDs: false)
        #expect(launch.bounded(by: support) == launch)
        #expect(launch.sessionMeta == nil)
    }

    @Test func boundingAttachesTheSessionMetaAndWrappingKeepsIt() throws {
        let support = ACPSupport(
            registryID: "x",
            launch: .cli(arguments: ["acp"]),
            sharesConversationIDs: false,
            boundedSessionMeta: #"{"agent":{"options":{"flag":"{\"a\":false}"}}}"#
        )
        let bounded = launch.bounded(by: support)
        #expect(bounded.sessionMeta == ["agent": ["options": ["flag": #"{"a":false}"#]]])
        #expect(try bounded.wrapped(profile: profile).sessionMeta == bounded.sessionMeta)
    }

    @Test func claudesBoundedChatTurnsItsOwnSandboxOffPerSession() throws {
        let support = try #require(ClaudeAdapter().acp)
        let meta = try #require(launch.bounded(by: support).sessionMeta)
        #expect(meta == ["claudeCode": ["options": ["extraArgs": ["settings": #"{"sandbox":{"enabled":false}}"#]]]])
    }

    @MainActor
    @Test func everySessionSetupCarriesTheMetaOfABoundedLaunch() async throws {
        let meta: JSONValue = ["claudeCode": ["options": ["extraArgs": ["settings": "{}"]]]]
        let bounded = ChatLaunch(executable: URL(filePath: "/usr/bin/true"), sessionMeta: meta)

        let fresh = ChatHarness(resolveLaunch: { _ in bounded })
        try await fresh.start()
        #expect(try fresh.agent().requests(ACPMethod.sessionNew).first?.params["_meta"] == meta)
        await fresh.session.shutDown()

        var script = ScriptedAgent.Script()
        script.initialize = .result(ScriptedAgent.initializeResult(loadSession: true))
        let loading = ChatHarness(script: script, existingSessionID: "s-old", resolveLaunch: { _ in bounded })
        try await loading.start()
        #expect(try loading.agent().requests(ACPMethod.sessionLoad).first?.params["_meta"] == meta)
        await loading.session.shutDown()

        script.initialize = .result(ScriptedAgent.initializeResult(resume: true))
        let resuming = ChatHarness(script: script, existingSessionID: "s-old", resolveLaunch: { _ in bounded })
        try await resuming.start()
        #expect(try resuming.agent().requests(ACPMethod.sessionResume).first?.params["_meta"] == meta)
        await resuming.session.shutDown()
    }

    @MainActor
    @Test func anUnboundedLaunchSendsNoMeta() async throws {
        let harness = ChatHarness()
        try await harness.start()
        let new = try #require(harness.agent().requests(ACPMethod.sessionNew).first)
        #expect(new.params["_meta"] == nil)
        await harness.session.shutDown()
    }
}
