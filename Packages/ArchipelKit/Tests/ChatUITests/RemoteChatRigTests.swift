import ACPKit
import AgentKit
@testable import ChatUI
import Foundation
import RemoteFolderKit
@testable import RemoteKit
import Testing
import TestSupport

/// The adapters from the real registry on a machine of RemoteHelper/harness/rig.sh, up to the agent's
/// first answer. Nobody signs in and nothing is asked of a model.
///
/// By hand only, since it downloads some 100 MB: `ARCHIPEL_SSH_RIG` is the rig's folder and
/// `ARCHIPEL_CHAT_AGENTS` what the machine is ready for, such as `claude,codex,opencode`. Codex needs
/// Node.js there, OpenCode its CLI. `ARCHIPEL_CHAT_MACHINE` is one with another name than `linux` in the
/// rig's `state` folder, such as one that was set up by hand to have another C library.
private enum Rig {
    static let environment = ProcessInfo.processInfo.environment
    static let folder = environment["ARCHIPEL_SSH_RIG"]
    static let machine = environment["ARCHIPEL_CHAT_MACHINE"] ?? "linux"
    static let agents = (environment["ARCHIPEL_CHAT_AGENTS"] ?? "").split(separator: ",").map(String.init)
}

@MainActor private final class Remote {
    let id = UUID()
    let directory: URL
    private(set) var machine: RemoteMachine!

    init() throws {
        // Short, for the socket that ssh's questions go through.
        directory = URL(filePath: "/private/tmp/archipel-chat-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let config = try #require(Rig.folder) + "/state/\(Rig.machine).ssh"
        let package = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let askpass = Bundle(for: Remote.self).bundleURL.deletingLastPathComponent().appending(path: "archipel-askpass")
        var connector = Connector(
            destination: SSHDestination(Rig.machine)!, setup: HelperSetup(helpers: package.appending(path: "../../RemoteHelper/zig-out/release")), askpass: askpass
        )
        connector.ssh.extraArguments = ["-F", config]
        let made = connector
        machine = RemoteMachine(
            Machine(id: id, name: "rig", destination: SSHDestination(Rig.machine)!), timing: .init(delays: [.milliseconds(50)]), helperFolder: nil,
            onQuestion: { _ in nil }, connect: { try await made.connect(asking: $0, onInstall: $1) }
        )
    }

    func connect() async throws {
        machine.connect(asking: false)
        try await waitUntil("connected", timeout: .seconds(60)) { if case .connected = machine.phase { true } else { false } }
        RemoteCommandRunners.register(machine.commandRunner, for: id)
    }

    func close() {
        RemoteCommandRunners.register(nil, for: id)
        machine.disconnect()
        try? FileManager.default.removeItem(at: directory)
    }

    func sh(_ script: String) async throws -> String {
        let output = try await RemoteCommandRunners.run(RemoteCommand(["/bin/sh", "-c", script], timeout: .seconds(60)), on: id)
        return String(decoding: output.stdout, as: UTF8.self)
    }

    /// `mac` stands for a Mac with its own downloads.
    func installer(_ mac: String = "mac") -> ACPRemoteInstaller {
        ACPRemoteInstaller(downloads: ACPInstaller(root: directory.appending(path: mac)))
    }

    func launcher(_ adapter: any AgentAdapter, _ installer: ACPRemoteInstaller) throws -> RemoteChatLauncher {
        RemoteChatLauncher(
            agentName: adapter.displayName, support: try #require(adapter.acp), executableName: adapter.executableName, machine: id, machineName: "rig",
            registry: ACPRegistryStore(cacheDirectory: directory.appending(path: "registry")), installer: installer
        )
    }

    /// Starts `launch` the way the app does and returns what the agent says about itself.
    func greet(_ launch: ChatLaunch) async throws -> InitializeResponse {
        let session = UUID().uuidString.lowercased()
        try await machine.createSession(RemoteSessionRequest(id: session, kind: .stdio, argv: launch.machineArguments, folder: nil, environment: launch.machineEnvironment))
        let agent = try await machine.attachAgent(session)
        let client = ACPClient(transport: agent)
        do {
            let response = try await client.initialize(clientInfo: Implementation(name: "archipel-rig", version: "1"))
            if let folder = launch.place?.installFolder {
                #expect(try await sh("for p in '\(folder)'/.running/*; do kill -0 ${p##*/} && echo alive; done 2>/dev/null") == "alive\n")
            }
            await client.shutdown()
            try await machine.endSession(session)
            return response
        } catch {
            print("stderr:", (try? await agent.stdio.stderrTail()) ?? "")
            throw error
        }
    }
}

@MainActor
@Suite(.serialized, .enabled(if: Rig.folder != nil), .timeLimit(.minutes(15)))
struct RemoteChatRigTests {
    @Test(arguments: Rig.agents) func anAgentAnswersFromAnotherMachine(_ name: String) async throws {
        let adapter: any AgentAdapter = switch name {
        case "claude": ClaudeAdapter()
        case "codex": CodexAdapter()
        default: OpenCodeAdapter()
        }
        let remote = try Remote()
        try await remote.connect()
        defer { remote.close() }
        let installer = remote.installer()
        let clock = ContinuousClock()
        let progress = Locked<[ChatLauncher.Progress]>([])
        var launch: ChatLaunch?
        let first = try await clock.measure { launch = try await remote.launcher(adapter, installer).resolve { step in progress.withLock { $0.append(step) } } }
        var known: ChatLaunch?, found: ChatLaunch?
        let second = try await clock.measure { known = try await remote.launcher(adapter, installer).resolve() }
        let third = try await clock.measure { found = try await remote.launcher(adapter, remote.installer("other")).resolve() }
        #expect(known == launch && found == launch)
        var response: InitializeResponse?
        let start = try await clock.measure { response = try await remote.greet(try #require(launch)) }
        print("\(name): install \(first), known \(second), found \(third), start to answer \(start), steps \(progress.withLock { $0.count })")
        print("\(name): \(response?.agentInfo.map { "\($0.name) \($0.version)" } ?? "?"), sign-in \(response?.authMethods.map { "\($0.id) \($0.type)" } ?? [])")
        #expect(second < .milliseconds(5))
        // A sign-in in a terminal is a command over there.
        if let method = response?.authMethods.first(where: { $0.type == .terminal }) {
            #expect(launch?.forTerminalAuth(method).machineTerminalArguments != nil)
        }
    }

    @Test(.enabled(if: Rig.agents.contains("claude"))) func anInstallSurvivesALostConnectionAndTwoMacsAtOnce() async throws {
        let remote = try Remote()
        try await remote.connect()
        defer { remote.close() }
        _ = try await remote.sh("rm -rf ~/.archipel-remote/agents")
        let installer = remote.installer()
        let isSending = Locked(false)
        let broken = Task { try await remote.launcher(ClaudeAdapter(), installer).resolve { step in
            if case .downloading(let fraction) = step, fraction > 0.55 { isSending.withLock { $0 = true } }
        } }
        try await waitUntil("sending", timeout: .seconds(600)) { isSending.withLock { $0 } }
        #expect(try await remote.sh("ls -A ~/.archipel-remote/agents/claude-acp").contains(".staging-"))
        remote.machine.disconnect()
        let failure = await broken.result
        #expect(throws: ChatLaunchError.self) { try failure.get() }
        print("broken off:", failure)
        try await remote.connect()
        let end = ContinuousClock.now + .seconds(10)
        while try await !remote.sh("ls -A ~/.archipel-remote/agents/claude-acp").isEmpty, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try await remote.sh("ls -A ~/.archipel-remote/agents/claude-acp") == "")

        let first = try remote.launcher(ClaudeAdapter(), installer), second = try remote.launcher(ClaudeAdapter(), remote.installer("other"))
        async let one = first.resolve()
        async let two = second.resolve()
        let (a, b) = try await (one, two)
        #expect(a != b)
        #expect(try await remote.greet(a).agentInfo != nil)
        #expect(try await remote.greet(b).agentInfo != nil)
        // From now on both Macs use the same one.
        let again = try await remote.launcher(ClaudeAdapter(), remote.installer("third")).resolve()
        #expect(try await remote.launcher(ClaudeAdapter(), remote.installer("fourth")).resolve() == again)
    }
}
