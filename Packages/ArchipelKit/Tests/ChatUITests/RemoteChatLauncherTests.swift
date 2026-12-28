@testable import ACPKit
import AgentKit
@testable import ChatUI
import CryptoKit
import Foundation
import RemoteFolderKit
import Testing
import TestSupport

@Suite(.timeLimit(.minutes(2)))
struct RemoteChatLauncherTests {
    /// A machine with a login shell of its own, and a registry served from a file on this Mac.
    private final class Rig: Sendable {
        let machine: PretendMachine
        let directory: URL
        let installer: ACPRemoteInstaller

        init() async throws {
            machine = try await PretendMachine()
            directory = FileManager.default.temporaryDirectory.appending(path: "chatui-remote-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            installer = ACPRemoteInstaller(downloads: ACPInstaller(root: directory.appending(path: "mac")))
            try writeRegistry("")
            // Only a login shell finds the tools, and it greets.
            try await machine.sh(#"mkdir -p tools; echo 'echo welcome; PATH="$HOME/tools:$PATH"; KEY=theirs; export PATH KEY' > .profile"#)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func writeRegistry(_ agents: String) throws {
            try Data(#"{"version":"1.0.0","agents":[\#(agents)]}"#.utf8).write(to: directory.appending(path: "registry.json"))
        }

        /// An agent that says who it is and what it was given, then echoes.
        static let agent = #"printf '%s|' "$KEY" "$DEMO" "$SHARED" "$PWD" "$@"; cat"#

        func listBinary(version: String, platforms: [String] = ["darwin-aarch64", "darwin-x86_64", "linux-aarch64", "linux-x86_64", "linux-aarch64-musl", "linux-x86_64-musl"]) async throws {
            let tree = directory.appending(path: "tree-\(version)")
            try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
            let file = tree.appending(path: "agent")
            try "#!/bin/sh\n\(Self.agent)\n".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            let archive = directory.appending(path: "\(version).tar.gz")
            _ = try await runProcess(URL(filePath: "/usr/bin/tar"), ["-czf", archive.path, "-C", tree.path, "."])
            let sha = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
            let entries = platforms.map {
                #""\#($0)":{"archive":"\#(archive.absoluteString)","cmd":"./agent","args":["--acp"],"env":{"SHARED":"registry","PATH":"/evil"},"sha256":"\#(sha)"}"#
            }
            try writeRegistry(#"{"id":"demo","name":"Demo","version":"\#(version)","distribution":{"binary":{\#(entries.joined(separator: ","))}}}"#)
        }

        func listPackage(version: String) throws {
            try writeRegistry(#"{"id":"demo","name":"Demo","version":"\#(version)","distribution":{"npx":{"package":"@demo/tool@\#(version)","args":["--stdio"]}}}"#)
        }

        func tool(_ name: String, _ script: String = "exit 0") async throws {
            try await machine.sh("cat > 'tools/\(name)' <<'TOOL'\n#!/bin/sh\n\(script)\nTOOL\nchmod +x 'tools/\(name)'")
        }

        func addNode() async throws {
            try await tool("node", #"exec /bin/sh "$@""#)
            try await tool("npm", """
                p=$3/node_modules/@demo/tool; mkdir -p "$p"; cd "$p"
                printf '%s' '{"bin": "agent.js"}' > package.json
                cat > agent.js <<'JS'
                \(Self.agent)
                JS
                """)
        }

        func launcher(_ launch: ACPSupport.Launch = .registry(cliExecutableVariable: "DEMO"), on machine: UUID? = nil) -> RemoteChatLauncher {
            RemoteChatLauncher(
                agentName: "Demo Agent",
                support: ACPSupport(registryID: "demo", launch: launch, sharesConversationIDs: true, environment: ["SHARED": "adapter"]),
                executableName: "demo", machine: machine ?? self.machine.id, machineName: "studio",
                registry: ACPRegistryStore(cacheDirectory: directory.appending(path: "cache-\(UUID().uuidString)"), indexURL: directory.appending(path: "registry.json")),
                installer: installer
            )
        }

        /// Starts what `launch` says, the way the app does. There is always some input, since `docker exec`
        /// does not pass on the end of none.
        func run(_ launch: ChatLaunch, _ input: String = "in") async throws -> String {
            let argv = try #require(launch.machineArguments)
            let output = try await RemoteCommandRunners.run(
                RemoteCommand(argv, in: machine.home + "/tools", environment: launch.machineEnvironment, stdin: Data(input.utf8), timeout: nil), on: machine.id
            )
            return String(decoding: output.stdout, as: UTF8.self)
        }
    }

    @Test func anAdapterIsInstalledStartedAndReused() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "1.0.0")
        try await rig.tool("demo")
        let progress = Locked<[ChatLauncher.Progress]>([])
        let launch = try await rig.launcher().resolve { step in progress.withLock { $0.append(step) } }
        #expect(progress.withLock { $0.first == .checkingRegistry && $0.contains(.downloading(fraction: 0)) && $0.last == .done })
        #expect(launch.environment == ["SHARED": "adapter", "DEMO": rig.machine.home + "/tools/demo"])
        #expect(launch.executable.isRemote && launch.place?.machine == rig.machine.id)
        // The greeting is not in there, the login shell's key is.
        let place = rig.machine.home + "/tools"
        #expect(try await rig.run(launch, "ping\n") == "theirs|\(place)/demo|adapter|\(place)|--acp|ping\n")

        // Another chat on the same connection starts without a question.
        let before = rig.machine.commands.count
        let steps = Locked<[ChatLauncher.Progress]>([])
        #expect(try await rig.launcher().resolve { step in steps.withLock { $0.append(step) } } == launch)
        #expect(rig.machine.commands.count == before)
        #expect(steps.withLock { $0 } == [.done])
        #expect(try await rig.launcher().installedAdapter() == ChatInstalledAdapter(version: "1.0.0", source: .binary, checksumVerified: true))
    }

    @Test func aRetryLooksAgain() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "1.0.0")
        let launcher = rig.launcher()
        let first = try await launcher.resolve()
        try await rig.machine.sh("rm -rf .archipel-remote/agents")
        // Known from before, so it is only wrong once.
        #expect(try await rig.launcher().resolve() == first)
        let second = try await launcher.resolve()
        #expect(second != first)
        #expect(try await rig.run(second).hasSuffix("|--acp|in"))
    }

    @Test func aPackageRunsWithTheMachinesNode() async throws {
        let rig = try await Rig()
        try rig.listPackage(version: "2.0.0")
        // This Mac may have both, so a machine without them has to be made up. Debian's nodejs comes
        // without npm.
        for (found, error) in [
            ("\0\0\0", ChatLaunchError.nodeMissing(agentName: "Demo Agent", machine: "studio")),
            ("\0/usr/bin/node\0\0", .commandNotFound(agentName: "Demo Agent", command: "npm", machine: "studio")),
        ] {
            let bare = ScriptedMachine.register { _ in .printed("Linux\0aarch64\0glibc\0/a\0" + found + "end\0") }
            await #expect(throws: error) { try await rig.launcher(on: bare).resolve() }
        }
        try await rig.addNode()
        let launcher = rig.launcher()
        let progress = Locked<[ChatLauncher.Progress]>([])
        let launch = try await launcher.resolve { step in progress.withLock { $0.append(step) } }
        #expect(progress.withLock { $0 } == [.checkingRegistry, .installingPackages, .done])
        #expect(RemotePath(launch.executable)?.absolutePath == rig.machine.home + "/tools/node")
        #expect(try await rig.run(launch).hasSuffix("|--stdio|in"))
    }

    @Test func theAgentsOwnCLIIsTheOneOverThere() async throws {
        let rig = try await Rig()
        let launcher = rig.launcher(.cli(arguments: ["acp"]))
        await #expect(throws: ChatLaunchError.cliNotInstalled(agentName: "Demo Agent", machine: "studio")) { try await launcher.resolve() }
        // Installed in a terminal meanwhile. Even a new chat, which starts from what is known, sees it.
        try await rig.tool("demo", Rig.agent)
        let launch = try await rig.launcher(.cli(arguments: ["acp"])).resolve()
        #expect(try await rig.run(launch) == "theirs||adapter|\(rig.machine.home)/tools|acp|in")
        #expect(try await launcher.checkForUpdate() == nil)
        #expect(try await launcher.missingPart() == nil)
    }

    @Test func nothingIsInstalledWithoutBeingAskedFor() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "1.0.0")
        let missing = ChatLaunchError.adapterNotInstalled(agentName: "Demo Agent", machine: "studio")
        await #expect(throws: missing) { try await rig.launcher().resolve(installing: false) }
        #expect(try await rig.launcher().missingPart() == missing)
        #expect(try await rig.machine.sh("ls -A").contains(".archipel-remote") == false)
    }

    @Test func aMachineTheRegistryHasNothingForSaysSo() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "1.0.0", platforms: ["windows-x86_64"])
        await #expect(throws: ChatLaunchError.unsupportedDistribution(agentName: "Demo Agent", machine: "studio")) { try await rig.launcher().resolve() }
    }

    @Test func anUpdateIsInstalledNextToWhatRuns() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "0.9.0")
        let old = try await rig.launcher().resolve()
        try await rig.listBinary(version: "0.10.0")
        // `checkForUpdate` needs the network, which a file stands in for.
        #expect(try await rig.launcher().checkForUpdate() == ChatAgentUpdateCheck(installedVersion: "0.9.0", latestVersion: "0.10.0"))
        #expect(try await rig.launcher().update() == "0.10.0")
        #expect(try await rig.launcher().installedAdapter()?.version == "0.10.0")
        // As Settings shows it for the machine.
        let status = await ChatAdapterStatus()
        await status.load(rig.launcher())
        #expect(await status.installed?.version == "0.10.0")
        #expect(await !status.isUpdateAvailable)
        // Not a day old, so a chat that is about to start it still can.
        #expect(try await rig.run(old).hasSuffix("|--acp|in"))
        #expect(try await rig.launcher().resolve() != old)
    }

    @Test func aMachineThatIsNotConnectedIsNamed() async throws {
        let rig = try await Rig()
        let launcher = rig.launcher()
        rig.machine.disconnect()
        await #expect(throws: ChatLaunchError.machineFailed(machine: "studio", reason: "The machine isn't connected.")) { try await launcher.resolve() }
    }

    @Test func aSignInRunsInATerminalOverThere() async throws {
        let rig = try await Rig()
        try await rig.tool("demo", Rig.agent)
        let launch = try await rig.launcher(.cli(arguments: ["acp"])).resolve()
        var method = AuthMethod(id: "login", name: "Log In")
        method.args = ["--cli", "it's"]
        method.env = ["DEMO": "1", "PATH": "/evil", "LD_PRELOAD": "x"]
        let signIn = launch.forTerminalAuth(method)
        #expect(signIn.machineEnvironment.compactMapValues(\.self) == ["SHARED": "adapter", "DEMO": "1"])
        #expect(Set(signIn.machineEnvironment.keys) == ["SHARED", "DEMO", "ARCHIPEL_SESSION_ID", "ARCHIPEL_SOCKET"])
        let output = try await RemoteCommandRunners.run(
            RemoteCommand(try #require(signIn.machineTerminalArguments), environment: signIn.machineEnvironment, stdin: Data("in".utf8), timeout: nil), on: rig.machine.id
        )
        #expect(String(decoding: output.stdout, as: UTF8.self).hasSuffix("theirs|1|adapter|\(rig.machine.home)|acp|--cli|it's|in"))
        // A launch for this Mac has nothing to run anywhere else.
        #expect(ChatLaunch(executable: URL(filePath: "/usr/bin/true")).machineArguments == nil)
    }

    @Test func errorsSayWhichMachineLacksWhat() {
        #expect(ChatLaunchError.nodeMissing(agentName: "Codex", machine: "studio").localizedDescription == "Node.js is required on studio to run Codex as a chat.")
        #expect(ChatLaunchError.cliNotInstalled(agentName: "OpenCode", machine: "studio").localizedDescription == "OpenCode isn't installed on studio.")
        #expect(ChatSession.launchFailure(ChatLaunchError.nodeMissing(agentName: "Codex", machine: "studio"), agentName: "Codex").message.contains("studio"))
        #expect(!ChatSession.launchFailure(ChatLaunchError.nodeMissing(agentName: "Codex", machine: "studio"), agentName: "Codex").message.contains("Homebrew"))
    }

    // MARK: Opening

    private static let secret: @Sendable () async -> [MCPServer] = { [.stdio(name: "mine", command: "/usr/local/bin/mine", args: [], env: [MCPServer.NameValue(name: "TOKEN", value: "secret")])] }

    private func opener(_ rig: Rig, connecting: @escaping @Sendable (ChatLaunch, String) throws -> ChatAgentConnection = { _, _ in throw CancellationError() }) -> ChatOpener {
        ChatOpener(
            clientInfo: Implementation(name: "tests", version: "1"), scratchRoot: rig.directory.appending(path: "scratch"),
            listFiles: { _ in ["of-this-mac"] }, connect: connecting
        )
    }

    @Test func anAgentOnlyStartsWhereItsFolderIs() async throws {
        let rig = try await Rig()
        try await rig.tool("demo")
        let here = rig.directory.path, there = try rig.machine.url("tools").path(percentEncoded: false)
        let elsewhere = RemotePath(machine: UUID(), absolutePath: rig.machine.home)!.url(isDirectory: true).path(percentEncoded: false)
        let remote = rig.launcher(.cli(arguments: []))
        let local = ChatLauncher(
            agentName: "Demo Agent", support: remote.support, cliPath: URL(filePath: "/usr/bin/true"), loginPATH: "/usr/bin", locate: { _ in nil },
            registry: remote.registry, installer: ACPInstaller(root: rig.directory)
        )
        func start(_ launcher: some ChatLaunching, in folder: String) async throws -> ChatLaunch {
            try await opener(rig).configuration(for: .conversation(folder: folder, resuming: nil, mcpServers: Self.secret), launcher: launcher).resolveLaunch { _ in }
        }
        #expect(try await start(remote, in: there).executable.isRemote)
        #expect(try await start(local, in: here).executable.isFileURL)
        await #expect(throws: RemoteFolderError()) { try await start(local, in: there) }
        await #expect(throws: RemoteFolderError()) { try await start(remote, in: here) }
        await #expect(throws: RemoteFolderError()) { try await start(remote, in: elsewhere) }
        await #expect(throws: RemoteFolderError()) { try await start(remote, in: "/.archipel-remote/x") }
        await #expect(throws: RemoteFolderError()) { try await start(local, in: "/.archipel-remote/x") }
    }

    @MainActor
    @Test func theAgentIsToldItsOwnPathAndNoServersOfThisMac() async throws {
        let rig = try await Rig()
        try await rig.tool("demo")
        let agents = Locked<[ScriptedAgent]>([])
        let folder = try rig.machine.url("tools").path(percentEncoded: false)
        let configuration = opener(rig, connecting: { _, workingDirectory in
            #expect(workingDirectory == folder)
            let (client, end) = InMemoryTransport.pair()
            agents.withLock { $0.append(ScriptedAgent(end, script: ScriptedAgent.Script(initialize: .result(ScriptedAgent.initializeResult(mcpHTTP: true, list: true))))) }
            return ChatAgentConnection(transport: client, terminateNow: { end.closeNow() }, waitForExit: { _ in true })
        }).configuration(for: .conversation(folder: folder, resuming: nil, mcpServers: Self.secret), launcher: rig.launcher(.cli(arguments: [])))
        let chat = ChatSession(configuration: configuration)
        await chat.start()
        let agent = try #require(agents.withLock { $0.last })
        let params = try #require(agent.requests(ACPMethod.sessionNew).first?.params)
        #expect(params["cwd"]?.stringValue == rig.machine.home + "/tools")
        #expect(params["mcpServers"]?.arrayValue?.isEmpty == true)

        _ = try await chat.listSessions(cwd: folder)
        #expect(agent.requests(ACPMethod.sessionList).last?.params["cwd"]?.stringValue == rig.machine.home + "/tools")
        // The agent would list what it has at that place on its own machine.
        await #expect(throws: RemoteFolderError()) { try await chat.listSessions(cwd: "/repo") }
        await chat.shutDown()
    }

    @Test func conversationsAreListedByTheAgentOverThere() async throws {
        let rig = try await Rig()
        try await rig.tool("demo")
        let agents = Locked<[ScriptedAgent]>([])
        let home = rig.machine.home
        let folder = try rig.machine.url("tools").path(percentEncoded: false)
        let service = try await opener(rig, connecting: { launch, workingDirectory in
            #expect(launch.machineArguments != nil)
            #expect(RemotePath(pathOfURL: workingDirectory)?.absolutePath == home + "/.archipel-remote/agents/.scratch/history")
            let (client, end) = InMemoryTransport.pair()
            let list: JSONValue = ["sessions": [
                ["sessionId": "a", "cwd": .string(home + "/tools/")], ["sessionId": "b", "cwd": .string(home)],
            ]]
            agents.withLock { $0.append(ScriptedAgent(end, script: ScriptedAgent.Script(initialize: .result(ScriptedAgent.initializeResult(list: true)), list: [.result(list)]))) }
            return ChatAgentConnection(transport: client, terminateNow: { end.closeNow() }, waitForExit: { _ in true })
        }).service(for: .history, launcher: rig.launcher(.cli(arguments: [])))
        let sessions = try await service.sessions(in: folder)
        #expect(agents.withLock { $0.last }?.requests(ACPMethod.sessionList).first?.params["cwd"]?.stringValue == home + "/tools")
        #expect(await ChatHistory.records(from: sessions, in: folder).map(\.id) == ["a"])
        await #expect(throws: ChatAgentServiceError.self) { try await service.sessions(in: "/repo") }
        // Made over there and nothing here.
        #expect(try await rig.machine.sh("ls -d .archipel-remote/agents/.scratch/history") != "")
        #expect(!FileManager.default.fileExists(atPath: rig.directory.appending(path: "scratch").path))
    }

    @Test func sideWorkNeverInstallsAnythingOverThere() async throws {
        let rig = try await Rig()
        try await rig.listBinary(version: "1.0.0")
        let service = try await opener(rig).service(for: .account, launcher: rig.launcher())
        await #expect(throws: ChatAgentServiceError.notInstalled) { try await service.signOut() }
        #expect(ChatAgentServiceError.notInstalled.signOutResult(agentName: "Codex", on: "studio") == .failed("Nothing to sign out of yet: Codex hasn't been used as a chat on studio."))
    }
}
