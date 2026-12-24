import ACPKit
import AgentKit
import Foundation

/// A resolved agent process to start for a chat.
public struct ChatLaunch: Sendable, Equatable {
    public var executable: URL
    public var arguments: [String]
    /// Variables to set on top of the inherited environment. Always holds `PATH` on this Mac.
    public var environment: [String: String]
    /// Sent as `_meta` with every request that sets up the chat's session. Nil unless the launch
    /// was bounded by an agent that asks for one (`ACPSupport.boundedSessionMeta`).
    public var sessionMeta: JSONValue?
    /// True once `wrapped(profile:)` put the launch in the app's sandbox.
    public var isBounded: Bool
    /// Set when the process is to run on another machine. `executable` is then a remote URL, the
    /// arguments are in that machine's words, and `environment` holds only what the agent's adapter
    /// asks for: no `PATH` and nothing of this Mac's. See `machineArguments`.
    public var place: ChatLaunchPlace?

    public init(
        executable: URL, arguments: [String] = [], environment: [String: String] = [:], sessionMeta: JSONValue? = nil, isBounded: Bool = false,
        place: ChatLaunchPlace? = nil
    ) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.sessionMeta = sessionMeta
        self.isBounded = isBounded
        self.place = place
    }

    /// The command for a terminal-type sign-in method: this launch with the method's `args`
    /// appended and its `env` set on top, as the protocol prescribes. The agent names no command
    /// of its own, so it cannot have the app run some other program.
    ///
    /// Variables that change how programs, libraries or certificates are found are left out:
    /// the spec asks clients not to apply those without the user's approval, and the agents
    /// that offer terminal sign-in need none of them.
    public func forTerminalAuth(_ method: AuthMethod) -> ChatLaunch {
        var launch = self
        launch.arguments += method.args
        for (name, value) in method.env where !Self.isRestrictedAuthVariable(name) {
            launch.environment[name] = value
        }
        return launch
    }

    /// This launch with what `support` asks for when the chat's worktree is the only place it may
    /// write: its bounded arguments appended, its bounded variables set over everything else and
    /// its session `_meta` attached.
    public func bounded(by support: ACPSupport) -> ChatLaunch {
        var launch = self
        launch.arguments += support.boundedArguments
        launch.environment.merge(support.boundedEnvironment) { _, bounded in bounded }
        // The adapters' own constants, which their tests parse, so nil here means none was set.
        launch.sessionMeta = support.boundedSessionMeta.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        return launch
    }

    /// This launch run by sandbox-exec under `profile`, variables untouched (see
    /// `BoundedLaunch.wrap`). Arguments appended later, as `forTerminalAuth(_:)` does, still come
    /// after the agent's own.
    public func wrapped(profile: URL) throws(BoundedLaunchError) -> ChatLaunch {
        guard executable.isFileURL else { throw .relativeExecutable(executable.absoluteString) }
        let command = try BoundedLaunch.wrap(
            LaunchCommand(executable: executable.path(percentEncoded: false), arguments: arguments, environment: environment),
            profile: profile
        )
        return ChatLaunch(executable: URL(filePath: command.executable), arguments: command.arguments, environment: command.environment, sessionMeta: sessionMeta, isBounded: true)
    }

    /// Whether a sign-in method may not set `name`.
    public static func isRestrictedAuthVariable(_ name: String) -> Bool {
        let upper = name.uppercased()
        if restrictedAuthVariables.contains(upper) { return true }
        return restrictedAuthPrefixes.contains { upper.hasPrefix($0) }
    }

    private static let restrictedAuthVariables: Set<String> = [
        "PATH", "NODE_OPTIONS", "NODE_PATH", "NODE_EXTRA_CA_CERTS", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP",
        "BASH_ENV", "ENV", "ZDOTDIR", "SHELL", "PERL5LIB", "PERL5OPT", "RUBYOPT", "RUBYLIB",
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY", "SSL_CERT_FILE", "SSL_CERT_DIR", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
    ]

    private static let restrictedAuthPrefixes = ["LD_", "DYLD_"]
}

/// Why an agent could not be prepared for a chat. Every case reads as a sentence for the user.
/// `machine` is the name of the machine the chat runs on, nil for this Mac.
public enum ChatLaunchError: Error, Equatable, Sendable, LocalizedError {
    /// The agent runs through its own CLI, and the app did not find it.
    case cliNotInstalled(agentName: String, machine: String? = nil)
    /// The registry has no entry for the agent.
    case notInRegistry(agentName: String)
    /// The registry offers nothing that runs there (only uvx, or another platform).
    case unsupportedDistribution(agentName: String, machine: String? = nil)
    /// The agent is an npm package and `node` or `npm` is not on the login PATH.
    case nodeMissing(agentName: String, machine: String? = nil)
    /// A command the launch names could not be found on the login PATH.
    case commandNotFound(agentName: String, command: String, machine: String? = nil)
    /// Downloading or installing failed; `reason` is already readable.
    case installFailed(agentName: String, reason: String, machine: String? = nil)
    /// Checking for an update needs the registry itself, and it could not be reached.
    case registryUnreachable
    /// The caller asked not to install anything, and no version of the adapter is installed.
    case adapterNotInstalled(agentName: String, machine: String? = nil)
    /// Another machine could not be asked, or not to the end. Worth another try once it is connected.
    case machineFailed(machine: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case let .cliNotInstalled(agentName, machine?):
            String(localized: "\(agentName) isn't installed on \(machine).")
        case let .cliNotInstalled(agentName, nil):
            String(localized: "\(agentName) isn't installed.")
        case let .notInRegistry(agentName):
            String(localized: "\(agentName) isn't available as a chat right now.")
        case let .unsupportedDistribution(agentName, machine?):
            String(localized: "\(agentName) can't run as a chat on \(machine).")
        case let .unsupportedDistribution(agentName, nil):
            String(localized: "\(agentName) can't run as a chat on this Mac.")
        case let .nodeMissing(agentName, machine?):
            String(localized: "Node.js is required on \(machine) to run \(agentName) as a chat.")
        case let .nodeMissing(agentName, nil):
            String(localized: "Node.js is required to run \(agentName) as a chat.")
        case let .commandNotFound(agentName, command, machine?):
            String(localized: "\(agentName) needs \"\(command)\" to run as a chat, but it wasn't found on \(machine).")
        case let .commandNotFound(agentName, command, nil):
            String(localized: "\(agentName) needs \"\(command)\" to run as a chat, but it wasn't found.")
        case let .installFailed(agentName, reason, machine?):
            String(localized: "Couldn't install \(agentName) on \(machine). \(reason)")
        case let .installFailed(agentName, reason, nil):
            String(localized: "Couldn't install \(agentName). \(reason)")
        case .registryUnreachable:
            String(localized: "Couldn't reach the registry.")
        case let .adapterNotInstalled(agentName, machine?):
            String(localized: "The chat adapter for \(agentName) isn't installed on \(machine) yet.")
        case let .adapterNotInstalled(agentName, nil):
            String(localized: "The chat adapter for \(agentName) isn't installed yet.")
        case let .machineFailed(machine, reason):
            String(localized: "Couldn't start the chat on \(machine). \(reason)")
        }
    }
}

/// The result of asking the registry whether a newer adapter exists.
public struct ChatAgentUpdateCheck: Sendable, Equatable {
    /// The newest installed version, nil when none is installed.
    public var installedVersion: String?
    /// The version the registry offers now.
    public var latestVersion: String

    public init(installedVersion: String?, latestVersion: String) {
        self.installedVersion = installedVersion
        self.latestVersion = latestVersion
    }

    /// True when something is installed and the registry offers a newer version.
    public var isUpdateAvailable: Bool {
        guard let installedVersion else { return false }
        return ChatLauncher.compareVersions(latestVersion, installedVersion) == .orderedDescending
    }
}

/// The adapter installed for an agent, as Settings describes it.
public struct ChatInstalledAdapter: Sendable, Equatable {
    public var version: String
    public var source: ACPInstalledAgent.Source
    /// False when the registry listed no checksum for the download. Always false for npm
    /// packages, which npm verifies itself, so look at `source` first.
    public var checksumVerified: Bool

    public init(version: String, source: ACPInstalledAgent.Source, checksumVerified: Bool) {
        self.version = version
        self.source = source
        self.checksumVerified = checksumVerified
    }

    /// A downloaded program that could not be checked against the registry.
    public var isUnverifiedDownload: Bool {
        source == .binary && !checksumVerified
    }
}

/// Turns an agent's `ACPSupport` into a process to start, installing its adapter when needed.
///
/// Every input is injected, so tests run it against a file-URL registry and fake tools. Once some
/// version is installed, `resolve` launches the newest installed one without touching the network;
/// updating is an explicit step (`checkForUpdate`, `update`) for a Settings button.
public struct ChatLauncher: ChatLaunching {
    /// What `resolve` and `update` are doing, for a progress display.
    public enum Progress: Sendable, Equatable {
        case checkingRegistry
        /// A binary download, as a fraction from 0 to 1.
        case downloading(fraction: Double)
        /// An npm install, which reports no fraction.
        case installingPackages
        case done
    }

    /// The agent's name as the user knows it, such as "Claude Code"; used in error messages.
    public var agentName: String
    public var support: ACPSupport
    /// Where the agent's own CLI is, as located by the app; nil when it is not installed.
    public var cliPath: URL?
    /// The user's login shell PATH. GUI apps start with a minimal one, and node-based adapters
    /// need the real one to find `node`.
    public var loginPATH: String
    /// What the login shell exports that a session should get, as
    /// `LoginShellEnvironment.sessionVariables(from:)` picks it. An app started from the Dock has
    /// none of it, so without this the agent would miss its config folder, API key or proxy.
    public var shellEnvironment: [String: String]
    /// What the app gives each of its sessions, such as the way back to it for the `archipel`
    /// command. Set last, over the adapter's own variables. Empty for an agent that works for the
    /// app rather than for the user, such as one that lists conversations or signs out.
    ///
    /// Never `ARCHIPEL_SESSION_ID` or `ARCHIPEL_SOCKET`; see `ACPSupport.environment`.
    public var sessionEnvironment: [String: String]
    /// Put in front of the agent's `PATH`, but not of `loginPATH`, which finds the agent and the
    /// tools that install it.
    public var sessionPATHPrefix: String?
    /// Finds a command on `loginPATH`.
    public var locate: @Sendable (String) -> URL?
    public var registry: ACPRegistryStore
    public var installer: ACPInstaller
    public var platform: ACPPlatform

    public init(
        agentName: String,
        support: ACPSupport,
        cliPath: URL?,
        loginPATH: String,
        shellEnvironment: [String: String] = [:],
        sessionEnvironment: [String: String] = [:],
        sessionPATHPrefix: String? = nil,
        locate: @escaping @Sendable (String) -> URL?,
        registry: ACPRegistryStore,
        installer: ACPInstaller,
        platform: ACPPlatform = .current
    ) {
        self.agentName = agentName
        self.support = support
        self.cliPath = cliPath
        self.loginPATH = loginPATH
        self.shellEnvironment = shellEnvironment
        self.sessionEnvironment = sessionEnvironment
        self.sessionPATHPrefix = sessionPATHPrefix
        self.locate = locate
        self.registry = registry
        self.installer = installer
        self.platform = platform
    }

    // MARK: Resolving

    /// Works out what to start, installing the adapter first if no version of it is installed.
    /// With `installing` false nothing is downloaded or installed, and an adapter that is not
    /// already there throws `.adapterNotInstalled`: for work the user did not ask a chat for.
    public func resolve(
        installing: Bool = true,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) async throws(ChatLaunchError) -> ChatLaunch {
        switch support.launch {
        case let .cli(arguments):
            guard let cliPath else { throw .cliNotInstalled(agentName: agentName) }
            return ChatLaunch(executable: cliPath, arguments: arguments, environment: environment(adding: [:]))
        case let .registry(cliExecutableVariable):
            let installed = try await installedOrInstall(installing: installing, progress: progress)
            return try launch(for: installed, cliExecutableVariable: cliExecutableVariable)
        }
    }

    /// The newest installed version of the adapter, nil when none is or the agent runs through its CLI.
    public func installedVersion() async -> String? {
        guard case .registry = support.launch else { return nil }
        return Self.newest(await installer.installedVersions(of: support.registryID))
    }

    /// The newest installed version with how it was installed, nil when none is or the agent
    /// runs through its CLI.
    public func installedAdapter() async -> ChatInstalledAdapter? {
        guard let version = await installedVersion(),
              let record = await installer.installRecord(of: support.registryID, version: version)
        else { return nil }
        return ChatInstalledAdapter(version: version, source: record.source, checksumVerified: record.checksumVerified)
    }

    /// Asks the registry, over the network, which version is current. Nil when the agent runs
    /// through its own CLI, which the user updates themselves.
    public func checkForUpdate() async throws(ChatLaunchError) -> ChatAgentUpdateCheck? {
        guard case .registry = support.launch else { return nil }
        let entry = try entry(in: try await currentIndex())
        return ChatAgentUpdateCheck(installedVersion: await installedVersion(), latestVersion: entry.version)
    }

    /// Installs the registry's current version and removes every other one. Returns the version
    /// now installed. Does nothing for agents that run through their own CLI, and installs
    /// nothing when the registry offers no newer version than the one installed.
    @discardableResult
    public func update(progress: @escaping @Sendable (Progress) -> Void = { _ in }) async throws(ChatLaunchError) -> String? {
        guard case .registry = support.launch else { return nil }
        progress(.checkingRegistry)
        let entry = try entry(in: try await currentIndex())
        if let installed = await installedVersion(), Self.compareVersions(entry.version, installed) != .orderedDescending {
            await installer.removeOtherVersions(of: support.registryID, keeping: installed)
            progress(.done)
            return installed
        }
        let installed = try await install(entry, version: entry.version, distribution: try distribution(of: entry, for: platform), progress: progress)
        await installer.removeOtherVersions(of: support.registryID, keeping: installed.version)
        progress(.done)
        return installed.version
    }

    private func installedOrInstall(installing: Bool, progress: @escaping @Sendable (Progress) -> Void) async throws(ChatLaunchError) -> ACPInstalledAgent {
        if let version = await installedVersion(),
           let entry = try? entry(in: await registry.offlineIndex().index),
           let distribution = try? distribution(of: entry, for: platform),
           let pinned = Self.pin(distribution, from: entry.version, to: version),
           // Already on disk, so the installer returns it without any download or npm run. No
           // progress is passed on: "Installing" must not flash up on every start. A failure
           // here (files deleted by hand, Node.js gone) falls through to a fresh install, which
           // reports the real problem.
           let installed = try? await install(
               entry, version: version, distribution: pinned, forLaunch: true, existingOnly: !installing, progress: { _ in }
           )
        {
            progress(.done)
            return installed
        }
        guard installing else { throw .adapterNotInstalled(agentName: agentName) }
        progress(.checkingRegistry)
        let entry = try entry(in: await registry.index().index)
        let installed = try await install(
            entry, version: entry.version, distribution: try distribution(of: entry, for: platform), forLaunch: true, progress: progress
        )
        progress(.done)
        return installed
    }

    private func install(
        _ entry: ACPRegistryAgent,
        version: String,
        distribution: ACPDistribution,
        forLaunch: Bool = false,
        existingOnly: Bool = false,
        progress: @escaping @Sendable (Progress) -> Void
    ) async throws(ChatLaunchError) -> ACPInstalledAgent {
        do {
            switch distribution {
            case .binary:
                // Said before the first byte, so the chat shows it is setting up rather than a
                // bare spinner while the connection is made.
                progress(.downloading(fraction: 0))
                return try await installer.install(
                    agentID: support.registryID, version: version, distribution: distribution,
                    allowsFileArchives: registry.isLocal, forLaunch: forLaunch, existingOnly: existingOnly,
                    progress: { fraction in progress(.downloading(fraction: fraction)) }
                )
            case .npx:
                guard let node = locate("node"), let npm = locate("npm") else {
                    throw ChatLaunchError.nodeMissing(agentName: agentName)
                }
                let tools = ACPNodeTools(npm: npm, node: node, path: loginPATH, environment: shellEnvironment)
                // Reported up front because npm says nothing until it is done.
                progress(.installingPackages)
                return try await installer.installPackage(
                    agentID: support.registryID, version: version, distribution: distribution, tools: tools,
                    forLaunch: forLaunch, existingOnly: existingOnly
                )
            case .uvx:
                throw ChatLaunchError.unsupportedDistribution(agentName: agentName)
            }
        } catch let error as ChatLaunchError {
            throw error
        } catch {
            throw .installFailed(agentName: agentName, reason: error.localizedDescription)
        }
    }

    private func launch(for installed: ACPInstalledAgent, cliExecutableVariable: String?) throws(ChatLaunchError) -> ChatLaunch {
        let executable: URL
        switch installed.launch.command {
        case let .file(url):
            executable = url
        case let .named(name):
            guard let url = locate(name) else { throw .commandNotFound(agentName: agentName, command: name) }
            executable = url
        }
        var extra = installed.launch.environment
        if let cliExecutableVariable, let cliPath {
            extra[cliExecutableVariable] = cliPath.path
        }
        return ChatLaunch(executable: executable, arguments: installed.launch.arguments, environment: environment(adding: extra))
    }

    /// The shell's variables first, then the registry's, then the adapter's own, then the app's,
    /// then `PATH`, which nothing may override: the adapter has to find the same tools the user's
    /// shell would, plus whatever the app puts in front of them.
    private func environment(adding registryEnvironment: [String: String]) -> [String: String] {
        var environment = shellEnvironment
        environment.merge(registryEnvironment) { _, registry in registry }
        environment.merge(support.environment) { _, adapter in adapter }
        environment.merge(sessionEnvironment) { _, session in session }
        environment["PATH"] = sessionPATHPrefix.map { "\($0):\(loginPATH)" } ?? loginPATH
        return environment
    }

    // MARK: Versions

    /// The distribution as it was for `installed`, when the index describes `listed`.
    ///
    /// A binary's archive address only matters for downloading, which an existing install skips,
    /// so it passes as is; how to run either kind comes from what the install recorded, except in
    /// installs older than that record, which go by `distribution`. An npm spec names its version, and the installer only recognises an
    /// install made from the same spec, so the version in it is swapped; when the spec does not
    /// follow the registry's version there is no telling what it was, and nil sends the caller to
    /// a fresh install instead.
    static func pin(_ distribution: ACPDistribution, from listed: String, to installed: String) -> ACPDistribution? {
        guard listed != installed else { return distribution }
        switch distribution {
        case .binary:
            return distribution
        case let .npx(package, args, env):
            let suffix = "@\(listed)"
            guard package.hasSuffix(suffix), package.count > suffix.count else { return nil }
            return .npx(package: String(package.dropLast(suffix.count)) + "@\(installed)", args: args, env: env)
        case .uvx:
            return nil
        }
    }

    /// The highest version by numeric comparison; `installedVersions(of:)` sorts by name, which
    /// puts 0.9.0 after 0.110.0.
    static func newest(_ versions: [String]) -> String? {
        versions.max { compareVersions($0, $1) == .orderedAscending }
    }

    /// Compares dotted versions number by number. A pre-release suffix (`1.0.0-beta`) sorts before
    /// the release; parts that are not numbers compare as text.
    static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        func split(_ version: String) -> (core: [Substring], prerelease: Substring?) {
            let trimmed = version.hasPrefix("v") ? version.dropFirst() : Substring(version)
            let withoutBuild = trimmed.split(separator: "+", maxSplits: 1).first ?? trimmed
            let parts = withoutBuild.split(separator: "-", maxSplits: 1)
            return (parts.first?.split(separator: ".") ?? [], parts.count > 1 ? parts[1] : nil)
        }
        let left = split(lhs)
        let right = split(rhs)
        for index in 0..<max(left.core.count, right.core.count) {
            let a = index < left.core.count ? left.core[index] : "0"
            let b = index < right.core.count ? right.core[index] : "0"
            if let x = Int(a), let y = Int(b) {
                if x != y { return x < y ? .orderedAscending : .orderedDescending }
            } else if a != b {
                return a < b ? .orderedAscending : .orderedDescending
            }
        }
        switch (left.prerelease, right.prerelease) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case let (a?, b?): return a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
        }
    }
}
