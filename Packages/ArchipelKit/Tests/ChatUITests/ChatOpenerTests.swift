@testable import ACPKit
import AgentKit
@testable import ChatUI
import Foundation
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ChatOpenerTests {
    /// A scratch root, a registry that lists nothing and an install root with nothing in it.
    private final class Sandbox {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chatui-opener-\(UUID().uuidString)")
        let launched = Locked<[ScriptedAgent]>([])
        let connections = Locked(0)

        var scratchRoot: URL { directory.appendingPathComponent("scratch") }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func opener(script: ScriptedAgent.Script = ScriptedAgent.Script()) -> ChatOpener {
            let launched = launched
            let connections = connections
            return ChatOpener(
                clientInfo: Implementation(name: "archipel-tests", version: "1.0"),
                scratchRoot: scratchRoot,
                listFiles: { _ in ["from-the-opener"] },
                connect: { _, _ in
                    connections.withLock { $0 += 1 }
                    let (client, agentEnd) = InMemoryTransport.pair()
                    launched.withLock { $0.append(ScriptedAgent(agentEnd, script: script)) }
                    return ChatAgentConnection(transport: client, terminateNow: { agentEnd.closeNow() }, waitForExit: { _ in true })
                }
            )
        }

        func launcher(_ support: ACPSupport) -> ChatLauncher {
            ChatLauncher(
                agentName: "Demo Agent",
                support: support,
                cliPath: URL(fileURLWithPath: "/usr/bin/true"),
                loginPATH: "/usr/bin:/bin",
                locate: { _ in nil },
                registry: ACPRegistryStore(cacheDirectory: directory.appendingPathComponent("cache"), indexURL: directory.appendingPathComponent("registry.json")),
                installer: ACPInstaller(root: directory.appendingPathComponent("agents"))
            )
        }
    }

    private static let noServers: @Sendable () async -> [MCPServer] = { [] }

    private static func cli(rendersTerminalOutput: Bool = false, exposesSubagents: Bool = false, sharesConversationIDs: Bool = true) -> ACPSupport {
        ACPSupport(
            registryID: "demo", launch: .cli(arguments: ["acp"]), sharesConversationIDs: sharesConversationIDs,
            rendersTerminalOutput: rendersTerminalOutput, exposesSubagents: exposesSubagents
        )
    }

    private static let registry = ACPSupport(registryID: "demo", launch: .registry(cliExecutableVariable: nil), sharesConversationIDs: true)

    // MARK: What each purpose advertises

    @Test func onlyConversationsWithAgentsKnownToExposeSubagentsAreToldTheChatTakesThem() {
        let box = Sandbox()
        let opener = box.opener()
        func conversation(_ support: ACPSupport) -> ClientFeatures {
            opener.configuration(for: .conversation(folder: "/repo", resuming: nil, mcpServers: Self.noServers), launcher: box.launcher(support)).features
        }
        #expect(conversation(ClaudeAdapter().acp!) == ClientFeatures.chat.union(.subagents))
        #expect(conversation(CodexAdapter().acp!) == ClientFeatures.chat.union(.subagents))
        #expect(conversation(OpenCodeAdapter().acp!) == .chat)
        let run = opener.configuration(for: .run(folder: "/repo", resuming: nil, mcpServers: Self.noServers), launcher: box.launcher(ClaudeAdapter().acp!))
        #expect(run.features == .chat)
    }

    @Test func aConversationAdvertisesWhatItsAgentSupportsOnTheWire() async throws {
        let box = Sandbox()
        let configuration = box.opener().configuration(
            for: .conversation(folder: "/repo", resuming: "s-old", mcpServers: Self.noServers),
            launcher: box.launcher(Self.cli(rendersTerminalOutput: true, exposesSubagents: true))
        )
        #expect(configuration.workingDirectory == "/repo")
        #expect(configuration.existingAgentSessionID == "s-old")
        #expect(configuration.agentName == "Demo Agent")
        #expect(try await configuration.listFiles(URL(fileURLWithPath: "/repo")) == ["from-the-opener"])

        let chat = ChatSession(configuration: configuration)
        await chat.start()
        let agent = try #require(box.launched.withLock { $0.last })
        let params = try #require(agent.requests(ACPMethod.initialize).first?.params)
        #expect(params["clientCapabilities"]?["subagents"] == [:])
        #expect(params["clientCapabilities"]?["_meta"]?["terminal_output"] == true)
        #expect(params["clientInfo"]?["name"] == "archipel-tests")
        await chat.shutDown()
    }

    @Test func theModelProbeAsksForNothingAndRunsInAFolderOfItsOwn() async throws {
        let box = Sandbox()
        let configuration = try #require(await box.opener().modelProbe(launcher: box.launcher(Self.cli(rendersTerminalOutput: true, exposesSubagents: true))))
        #expect(configuration.features.isEmpty)
        #expect(configuration.rendersTerminalOutput)
        #expect(configuration.existingAgentSessionID == nil)
        let folder = box.scratchRoot.appendingPathComponent("model-catalog")
        #expect(URL(fileURLWithPath: configuration.workingDirectory).standardizedFileURL == folder.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func theModelProbeLeavesAnAdapterThatIsNotInstalledAlone() async {
        let box = Sandbox()
        #expect(await box.opener().modelProbe(launcher: box.launcher(Self.registry)) == nil)
        #expect(!FileManager.default.fileExists(atPath: box.scratchRoot.path))
    }

    @Test func aSuggestionAsksForNothingAndRunsInAFolderOfItsOwn() async throws {
        let box = Sandbox()
        let configuration = try #require(await box.opener().suggestion(launcher: box.launcher(Self.cli(exposesSubagents: true))))
        #expect(configuration.features.isEmpty)
        #expect(configuration.existingAgentSessionID == nil)
        let folder = box.scratchRoot.appendingPathComponent("suggestions")
        #expect(URL(fileURLWithPath: configuration.workingDirectory).standardizedFileURL == folder.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func aSuggestionNeedsNothingInstalledFirst() async {
        let box = Sandbox()
        #expect(await box.opener().suggestion(launcher: box.launcher(Self.registry)) == nil)
        #expect(await ChatOpener.missingPart(of: box.launcher(Self.registry)) == .adapterNotInstalled(agentName: "Demo Agent"))
        var withoutCLI = box.launcher(Self.cli())
        withoutCLI.cliPath = nil
        #expect(await box.opener().suggestion(launcher: withoutCLI) == nil)
        #expect(await ChatOpener.missingPart(of: withoutCLI) == .cliNotInstalled(agentName: "Demo Agent"))
        #expect(await ChatOpener.missingPart(of: box.launcher(Self.cli())) == nil)
        #expect(!FileManager.default.fileExists(atPath: box.scratchRoot.path))
        #expect(box.connections.withLock { $0 } == 0)
    }

    // MARK: Side work

    @Test func sideWorkRunsInFoldersOfItsOwn() throws {
        let box = Sandbox()
        let opener = box.opener()
        for (errand, name) in [(ChatOpener.Errand.history, "agent-history"), (.account, "agent-account")] {
            let service = try opener.service(for: errand, launcher: box.launcher(Self.cli()))
            let folder = box.scratchRoot.appendingPathComponent(name)
            #expect(URL(fileURLWithPath: service.configuration.workingDirectory).standardizedFileURL == folder.standardizedFileURL)
            #expect(FileManager.default.fileExists(atPath: folder.path))
        }
    }

    @Test func sideWorkNeverInstallsAnAdapter() async throws {
        let box = Sandbox()
        let service = try box.opener().service(for: .history, launcher: box.launcher(Self.registry))
        await #expect(throws: ChatAgentServiceError.notInstalled) {
            try await service.sessions(in: "/repo")
        }
        #expect(box.connections.withLock { $0 } == 0)
    }

    @Test func sideWorkThatCannotMakeItsFolderThrows() throws {
        let box = Sandbox()
        try FileManager.default.createDirectory(at: box.directory, withIntermediateDirectories: true)
        // A file where the scratch root should be.
        try Data().write(to: box.scratchRoot)
        #expect(throws: (any Error).self) {
            try box.opener().service(for: .account, launcher: box.launcher(Self.cli()))
        }
    }

    // MARK: Support facts

    @Test func aChosenCLIMattersOnlyWhenTheChatRunsIt() {
        #expect(ChatOpener.runsUsersCLI(Self.cli()))
        #expect(ChatOpener.runsUsersCLI(ACPSupport(registryID: "a", launch: .registry(cliExecutableVariable: "CLI"), sharesConversationIDs: true)))
        #expect(!ChatOpener.runsUsersCLI(Self.registry))
    }

    @Test func separateConversationsCanOnlySwitchBeforeThereIsOne() {
        #expect(ChatOpener.canCarryConversation(of: Self.cli(), hasConversation: true))
        #expect(ChatOpener.canCarryConversation(of: Self.cli(sharesConversationIDs: false), hasConversation: false))
        #expect(!ChatOpener.canCarryConversation(of: Self.cli(sharesConversationIDs: false), hasConversation: true))
    }
}
