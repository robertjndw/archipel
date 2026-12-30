import ACPKit
import AgentKit
import Foundation
import RemoteFolderKit
import Synchronization

/// Where a `ChatLaunch` for another machine runs, and what starting it there needs.
public struct ChatLaunchPlace: Sendable, Equatable {
    public var machine: UUID
    /// The adapter's install over there, nil when the agent's own CLI is what runs.
    var installFolder: String?
    /// See `ACPRemoteInstaller.Survey.isInteractive`.
    var isInteractive = true

    public init(machine: UUID) { self.machine = machine }

    init(machine: UUID, installFolder: String?, isInteractive: Bool) {
        (self.machine, self.installFolder, self.isInteractive) = (machine, installFolder, isInteractive)
    }
}

extension ChatLaunch {
    /// What to start on the machine for the chat, to be talked to over stdin and stdout, in the
    /// working folder and with `machineEnvironment`. It runs inside the user's login shell, so the
    /// agent finds their tools, keys and proxy there. Ends with status 127 when the program is gone.
    /// Nil for a launch on this Mac.
    public var machineArguments: [String]? {
        placed.map { RemoteLoginShell.pipedArgv($0, isInteractive: $1) }
    }

    /// The same for a terminal, as a sign-in from `forTerminalAuth(_:)` needs one.
    public var machineTerminalArguments: [String]? {
        placed.map { RemoteLoginShell.argv($0, isInteractive: $1) }
    }

    /// For the agent's own CLI in a terminal instead. Codex's adapter brings one along, which serves
    /// when the machine has none.
    public func machineTerminalArguments(runningCLI name: String, _ arguments: [String]) -> [String]? {
        guard let place else { return nil }
        let script = #"[ -z "$1" ] || PATH="$PATH:$1/node_modules/.bin"; export PATH; shift; exec "$@""#
        return RemoteLoginShell.argv(["/bin/sh", "-c", script, "archipel", place.installFolder ?? "", name] + arguments, isInteractive: place.isInteractive)
    }

    /// The variables for either; nil removes one. A machine used from one of Archipel's own tabs may
    /// have that tab's, and a chat reports through the protocol and not through hooks.
    public var machineEnvironment: [String: String?] {
        var result: [String: String?] = environment.mapValues { $0 }
        for name in ["ARCHIPEL_SESSION_ID", "ARCHIPEL_SOCKET"] { result.updateValue(nil, forKey: name) }
        return result
    }

    private var placed: (argv: [String], isInteractive: Bool)? {
        guard let place, let program = RemotePath(executable), program.machine == place.machine else { return nil }
        let argv = [program.absolutePath] + arguments
        return (place.installFolder.map { ACPRemoteInstaller.argv(argv, usingInstallIn: $0) } ?? argv, place.isInteractive)
    }
}

/// `ChatLauncher` for a folder on another machine: finds the agent there, and installs its adapter
/// there when it is missing.
///
/// Takes nothing from this Mac along. The CLI chosen in Settings, the login shell's exports and the
/// app's own variables are all about this Mac, so there is no place to pass them.
///
/// Make one for each chat, as with `ChatLauncher`. The first `resolve` goes by what is known of the
/// machine since it connected, which costs nothing. Every further one is a retry, for which that was
/// apparently wrong, so it looks again.
public struct RemoteChatLauncher: ChatLaunching {
    public let agentName: String
    public let support: ACPSupport
    /// The agent's CLI, as `AgentAdapter.executableName` has it.
    public let executableName: String
    public let place: (machine: UUID, name: String)
    public let registry: ACPRegistryStore
    public let installer: ACPRemoteInstaller
    private let attempts = Attempts()

    public var machine: UUID? { place.machine }
    public var machineName: String? { place.name }

    public init(
        agentName: String, support: ACPSupport, executableName: String, machine: UUID, machineName: String, registry: ACPRegistryStore,
        installer: ACPRemoteInstaller
    ) {
        self.agentName = agentName
        self.support = support
        self.executableName = executableName
        place = (machine, machineName)
        self.registry = registry
        self.installer = installer
    }

    private final class Attempts: Sendable {
        private let count = Mutex(0)
        func isFirst() -> Bool { count.withLock { $0 += 1; return $0 == 1 } }
    }

    // MARK: Resolving

    /// Throws `ChatLaunchError`, or `CancellationError`.
    public func resolve(
        installing: Bool = true, progress: @escaping @Sendable (ChatLauncher.Progress) -> Void = { _ in }
    ) async throws -> ChatLaunch {
        let isFirst = attempts.isFirst()
        return try await readably {
            var survey = try await survey(isFresh: !isFirst)
            // Installed since the last look, perhaps from a terminal next to this chat.
            if isFirst, missingPart(in: survey) != nil { survey = try await self.survey(isFresh: true) }
            switch support.launch {
            case let .cli(arguments):
                guard let path = survey.programs[executableName] else { throw ChatLaunchError.cliNotInstalled(agentName: agentName, machine: place.name) }
                return try launch(path, arguments, [:], in: nil, survey)
            case let .registry(cliExecutableVariable):
                let installed: ACPRemoteInstaller.Installed
                if let newest = newest(in: survey) {
                    installed = newest
                } else {
                    guard installing else { throw ChatLaunchError.adapterNotInstalled(agentName: agentName, machine: place.name) }
                    progress(.checkingRegistry)
                    installed = try await install(try entry(in: await registry.index().index), survey, progress: progress)
                }
                progress(.done)
                // Nothing waits for it.
                Task { [installer, support, place] in await installer.clean(support.registryID, keeping: installed, on: place.machine) }
                var environment = installed.environment
                if let cliExecutableVariable, let cli = survey.programs[executableName] { environment[cliExecutableVariable] = cli }
                guard installed.source == .npmPackage else {
                    return try launch(installed.programPath, installed.arguments, environment, in: installed.folder, survey)
                }
                guard let node = survey.programs["node"] else { throw ChatLaunchError.nodeMissing(agentName: agentName, machine: place.name) }
                return try launch(node, [installed.programPath] + installed.arguments, environment, in: installed.folder, survey)
            }
        }
    }

    /// What keeps the agent from starting without an install first, nil when nothing does.
    public func missingPart() async throws -> ChatLaunchError? {
        try await readably { missingPart(in: try await survey(isFresh: false)) }
    }

    /// The newest adapter installed there, nil when none is or the agent runs through its CLI.
    public func installedAdapter() async throws -> ChatInstalledAdapter? {
        guard case .registry = support.launch else { return nil }
        return try await readably {
            newest(in: try await survey(isFresh: false)).map {
                ChatInstalledAdapter(version: $0.version, source: $0.source, checksumVerified: $0.checksumVerified)
            }
        }
    }

    /// As `ChatLauncher.checkForUpdate()`.
    public func checkForUpdate() async throws -> ChatAgentUpdateCheck? {
        guard case .registry = support.launch else { return nil }
        return try await readably {
            let entry = try entry(in: try await currentIndex())
            return ChatAgentUpdateCheck(installedVersion: newest(in: try await survey(isFresh: true))?.version, latestVersion: entry.version)
        }
    }

    /// As `ChatLauncher.update(progress:)`. Chats that are running keep the version they have, which is
    /// removed once none uses it.
    @discardableResult
    public func update(progress: @escaping @Sendable (ChatLauncher.Progress) -> Void = { _ in }) async throws -> String? {
        guard case .registry = support.launch else { return nil }
        return try await readably {
            progress(.checkingRegistry)
            let entry = try entry(in: try await currentIndex())
            let survey = try await survey(isFresh: true)
            var installed = newest(in: survey)
            if installed.map({ ChatLauncher.compareVersions(entry.version, $0.version) == .orderedDescending }) ?? true {
                installed = try await install(entry, survey, progress: progress)
            }
            if let installed { await installer.clean(support.registryID, keeping: installed, on: place.machine) }
            progress(.done)
            return installed?.version
        }
    }

    /// A folder over there for an agent that works for the app, as the app knows it.
    func scratchFolder(_ name: String) async throws -> String {
        try await readably { try await installer.scratchFolder(name, on: place.machine).url(isDirectory: true).path(percentEncoded: false) }
    }

    // MARK: Parts

    private func survey(isFresh: Bool) async throws -> ACPRemoteInstaller.Survey {
        try await installer.survey(of: support.registryID, programs: [executableName, "node", "npm"], on: place.machine, isFresh: isFresh)
    }

    private func missingPart(in survey: ACPRemoteInstaller.Survey) -> ChatLaunchError? {
        switch support.launch {
        case .cli: survey.programs[executableName] == nil ? .cliNotInstalled(agentName: agentName, machine: place.name) : nil
        case .registry: newest(in: survey) == nil ? .adapterNotInstalled(agentName: agentName, machine: place.name) : nil
        }
    }

    private func newest(in survey: ACPRemoteInstaller.Survey) -> ACPRemoteInstaller.Installed? {
        // Of two installs of one version, the same for everyone, so that the other can be cleaned up.
        survey.installed.sorted { $0.folder < $1.folder }.max { ChatLauncher.compareVersions($0.version, $1.version) == .orderedAscending }
    }

    private func install(
        _ entry: ACPRegistryAgent, _ survey: ACPRemoteInstaller.Survey, progress: @escaping @Sendable (ChatLauncher.Progress) -> Void
    ) async throws -> ACPRemoteInstaller.Installed {
        let distribution = try distribution(of: entry, for: survey.platform)
        switch distribution {
        case .binary: progress(.downloading(fraction: 0))
        case .npx:
            guard survey.programs["node"] != nil else { throw ChatLaunchError.nodeMissing(agentName: agentName, machine: place.name) }
            // Debian has npm in a package of its own, so Node.js can be there without it.
            guard survey.programs["npm"] != nil else { throw ChatLaunchError.commandNotFound(agentName: agentName, command: "npm", machine: place.name) }
            progress(.installingPackages)
        case .uvx: throw ChatLaunchError.unsupportedDistribution(agentName: agentName, machine: place.name)
        }
        return try await installer.install(
            agentID: support.registryID, version: entry.version, distribution: distribution, on: place.machine, survey: survey,
            allowsFileArchives: registry.isLocal, progress: { progress(.downloading(fraction: $0)) }
        )
    }

    /// The adapter's own variables over the registry's. `PATH` is the machine's business.
    private func launch(
        _ program: String, _ arguments: [String], _ registryEnvironment: [String: String], in folder: String?, _ survey: ACPRemoteInstaller.Survey
    ) throws -> ChatLaunch {
        guard let executable = RemotePath(machine: place.machine, absolutePath: program) else { throw RemoteCommandError.unexpectedAnswer }
        var environment = registryEnvironment.merging(support.environment) { _, adapter in adapter }
        environment["PATH"] = nil
        return ChatLaunch(
            executable: executable.url(isDirectory: false), arguments: arguments, environment: environment,
            place: ChatLaunchPlace(machine: place.machine, installFolder: folder, isInteractive: survey.isInteractive)
        )
    }

    /// Every failure as the sentence a chat shows. What is not about the install is about the machine.
    private func readably<Value>(_ work: () async throws -> Value) async throws -> Value {
        do {
            return try await work()
        } catch let error as ChatLaunchError {
            throw error
        } catch let error as CancellationError {
            throw error
        } catch let error as ACPInstallError {
            throw ChatLaunchError.installFailed(agentName: agentName, reason: error.localizedDescription, machine: place.name, details: error.details)
        } catch {
            try Task.checkCancellation()
            throw ChatLaunchError.machineFailed(machine: place.name, reason: error.localizedDescription)
        }
    }
}
