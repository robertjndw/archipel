import CryptoKit
import Foundation
import Synchronization

/// What went wrong while installing an agent, phrased for the person who sees it.
public enum ACPInstallError: Error, Equatable, LocalizedError {
    case notBinaryDistribution
    case notPackageDistribution
    case invalidPackageSpec(String)
    case npmFailed(stderr: String)
    case noRunnableBin(package: String, reason: String)
    case toolMissing(String)
    case invalidIdentifier(String)
    case invalidCommand(String)
    case noNetwork
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case unsupportedArchive(String)
    case unpackFailed(tool: String, stderr: String)
    case unsafeArchive
    case executableMissing(String)
    case executableOutsideInstall(String)
    case installFailed(String)
    /// npm ran longer than its time limit and was stopped.
    case npmTimedOut(minutes: Int)
    /// The registry points a download at a file on this Mac, which only a local test registry may.
    case localArchiveRejected
    /// The disk of this Mac.
    case diskFull
    /// The disk of the machine it was to be installed on, or the user's share of it.
    case machineFull
    case machineFolderNotWritable(String)
    /// What arrived on the machine is shorter than what was sent.
    case transferIncomplete
    /// The file is there and may not be run, as on a disk mounted that way.
    case machineForbidsPrograms

    public var errorDescription: String? {
        switch self {
        case .notBinaryDistribution:
            String(localized: "This agent isn't distributed as a downloadable program.")
        case .notPackageDistribution:
            String(localized: "This agent isn't distributed as an npm package.")
        case .invalidPackageSpec(let spec):
            String(localized: "The registry's package \"\(spec)\" isn't a plain npm package with an exact version, so it was rejected.")
        case .npmFailed(let stderr):
            String(localized: "npm couldn't install the agent: \(NpmOutput.reason(in: stderr) ?? String(localized: "no details"))")
        case .noRunnableBin(let package, let reason):
            String(localized: "The package \"\(package)\" has no program Archipel can run: \(reason)")
        case .toolMissing(let path):
            String(localized: "\"\(path)\" isn't an executable program.")
        case .invalidIdentifier(let value):
            String(localized: "\"\(value)\" isn't a valid agent id or version.")
        case .invalidCommand(let cmd):
            String(localized: "The registry's launch command \"\(cmd)\" points outside the install folder, so it was rejected.")
        case .noNetwork:
            String(localized: "Couldn't reach the download server. Check your internet connection and try again.")
        case .downloadFailed(let reason):
            String(localized: "The download failed: \(reason)")
        case .checksumMismatch(let expected, let actual):
            String(localized: "The download doesn't match the registry checksum (expected \(expected), got \(actual)), so it was discarded.")
        case .unsupportedArchive(let name):
            String(localized: "The archive \"\(name)\" is in a format Archipel can't unpack.")
        case .unpackFailed(let tool, let stderr):
            String(localized: "Unpacking failed (\(tool)): \(stderr.isEmpty ? String(localized: "no details") : stderr)")
        case .unsafeArchive:
            String(localized: "The archive contains files outside its own folder, so it was rejected.")
        case .executableMissing(let cmd):
            String(localized: "The download doesn't contain the expected program \"\(cmd)\".")
        case .executableOutsideInstall(let cmd):
            String(localized: "The program \"\(cmd)\" resolves to a location outside the install folder, so it was rejected.")
        case .installFailed(let reason):
            String(localized: "The install couldn't be completed: \(reason)")
        case .npmTimedOut(let minutes):
            String(localized: "npm didn't finish within \(minutes) minutes, so it was stopped. Check your internet connection and try again.")
        case .localArchiveRejected:
            String(localized: "The registry lists a download on this Mac instead of on the web, so it was rejected.")
        case .diskFull:
            String(localized: "There is no space left on this Mac.")
        case .machineFull:
            String(localized: "There is no space left on the machine.")
        case .machineFolderNotWritable(let detail):
            String(localized: "Archipel can't write to its folder in your home folder on the machine. \(detail)")
        case .transferIncomplete:
            String(localized: "The program didn't arrive on the machine in full. Try again.")
        case .machineForbidsPrograms:
            String(localized: "The machine doesn't allow programs to run from your home folder.")
        }
    }

    /// All a tool said, when that is more than fits in a sentence.
    public var details: String? {
        guard case .npmFailed(let stderr) = self, stderr.contains(where: \.isNewline) else { return nil }
        return stderr
    }
}

/// A finished install, ready to launch.
public struct ACPInstalledAgent: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case binary
        /// Installed with npm. Such installs report no fractional progress, only completion.
        case npmPackage
    }

    public var launch: ACPLaunchSpec
    public var installDirectory: URL
    public var version: String
    public var source: Source
    /// False when the registry offered no checksum, so the download is unverified. Always false
    /// for npm packages: npm checks the integrity of what it fetches, but not against a registry hash.
    public var checksumVerified: Bool
}

/// The Node tooling an npm package install needs, located by the caller on the user's login PATH.
public struct ACPNodeTools: Sendable, Equatable {
    public var npm: URL
    public var node: URL
    /// Given to npm as `PATH`; npm's own launcher looks `node` up there.
    public var path: String
    /// Set on top of the app's environment, so npm sees the proxy, registry and `.npmrc` settings
    /// the user's shell profile exports.
    public var environment: [String: String]

    public init(npm: URL, node: URL, path: String, environment: [String: String] = [:]) {
        self.npm = npm
        self.node = node
        self.path = path
        self.environment = environment
    }
}

/// Installs agent binaries and npm packages into `<root>/<agentID>/<version>/`.
public actor ACPInstaller {
    public typealias ProgressHandler = @Sendable (Double) async -> Void

    private struct Marker: Codable {
        var checksumVerified: Bool
        /// The npm package spec of a package install; nil for binaries, so a version directory
        /// left by one kind is never mistaken for the other.
        var package: String?
        /// How the registry said to run what was installed: `cmd` for a binary, `args` and `env`
        /// for both kinds. A later registry entry may describe a newer version differently, and
        /// those flags must not be handed to this one. Nil in installs made before this was kept,
        /// which go by the entry they are launched with.
        var cmd: String?
        var args: [String]?
        var env: [String: String]?
    }

    /// What `installRecord` reports about a finished install.
    public struct Record: Sendable, Equatable {
        public var source: ACPInstalledAgent.Source
        public var checksumVerified: Bool
    }

    static let markerName = ".archipel-install-complete"

    private let root: URL
    private let session: URLSession
    private let onDownload: @Sendable (URL) async -> Void
    private let npmTimeout: Duration
    private let installs = SharedWork<ACPInstalledAgent>()
    /// Versions handed out for a launch in this run, by agent. A chat may be starting or running
    /// one of them, so `removeOtherVersions` leaves them for the next launch.
    private var launchedVersions: [String: Set<String>] = [:]

    /// `npmTimeout` is generous because a slow connection can take minutes for a large package.
    /// `onDownload` runs right before each download starts; tests use it to count downloads and to
    /// hold them open long enough for concurrent installs to overlap.
    public init(root: URL, npmTimeout: Duration = .seconds(600), onDownload: @escaping @Sendable (URL) async -> Void = { _ in }) {
        self.root = root
        self.onDownload = onDownload
        self.npmTimeout = npmTimeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30 * 60
        session = URLSession(configuration: configuration)
    }

    // MARK: Installed state

    /// Versions with a completed install, sorted by name.
    public func installedVersions(of agentID: String) -> [String] {
        guard ACPInstallRules.isSafeComponent(agentID) else { return [] }
        let directory = root.appendingPathComponent(agentID)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { !$0.hasPrefix(".") }
            .filter { readMarker(in: directory.appendingPathComponent($0)) != nil }
            .sorted()
    }

    /// Deletes every version of `agentID` except `version`, including half-finished leftovers.
    /// Versions installed or returned with `forLaunch` in this run stay, since a chat may be using
    /// one; `removeOldVersions` gets them when the app starts next.
    public func removeOtherVersions(of agentID: String, keeping version: String) {
        guard ACPInstallRules.isSafeComponent(agentID) else { return }
        let directory = root.appendingPathComponent(agentID)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let launched = launchedVersions[agentID] ?? []
        for name in names where name != version && !name.hasPrefix(".") && !launched.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    /// Leaves each agent only the newest version, as `newest` picks it, and drops what a crash left of
    /// an install. Only for launch, before a chat runs any of them.
    public func removeOldVersions(newest: @Sendable ([String]) -> String?) {
        for agentID in (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [] where ACPInstallRules.isSafeComponent(agentID) {
            let directory = root.appendingPathComponent(agentID)
            sweepStaleStaging(in: directory)
            // An older one may be all that works.
            guard let version = newest(installedVersions(of: agentID)), isComplete(directory.appendingPathComponent(version)) else { continue }
            removeOtherVersions(of: agentID, keeping: version)
        }
    }

    /// The install of `version` that is on disk, nil when there is none that can run. It goes by its
    /// own record, because the registry may offer the agent in another form by now. `listed` only
    /// fills in what older installs didn't record. An npm package needs `node`. `forLaunch` as for
    /// `install`.
    public func existing(
        agentID: String, version: String, listed: ACPDistribution? = nil, node: URL? = nil, forLaunch: Bool = false
    ) -> ACPInstalledAgent? {
        guard ACPInstallRules.isSafeComponent(agentID), ACPInstallRules.isSafeComponent(version) else { return nil }
        let directory = root.appendingPathComponent(agentID).appendingPathComponent(version, isDirectory: true)
        guard let marker = readMarker(in: directory) else { return nil }
        let found: ACPInstalledAgent?
        if let package = marker.package {
            guard let node, let name = ACPInstallRules.packageName(ofSpec: package) else { return nil }
            var (args, env): ([String], [String: String]) = ([], [:])
            if case .npx(_, let listedArgs, let listedEnv)? = listed { (args, env) = (listedArgs, listedEnv) }
            found = installedPackage(at: directory, version: version, package: package, name: name, args: args, env: env, node: node)
        } else if case .binary(_, let cmd, let args, let env, _)? = listed {
            found = installed(at: directory, version: version, cmd: cmd, args: args, env: env)
        } else if let cmd = marker.cmd {
            found = installed(at: directory, version: version, cmd: cmd, args: [], env: [:])
        } else {
            found = nil
        }
        if found != nil, forLaunch { noteLaunch(of: agentID, version: version) }
        return found
    }

    /// How a completed install of `version` came about, nil when there is none.
    public func installRecord(of agentID: String, version: String) -> Record? {
        guard ACPInstallRules.isSafeComponent(agentID), ACPInstallRules.isSafeComponent(version),
              let marker = readMarker(in: root.appendingPathComponent(agentID).appendingPathComponent(version))
        else { return nil }
        return Record(source: marker.package == nil ? .binary : .npmPackage, checksumVerified: marker.checksumVerified)
    }

    private func noteLaunch(of agentID: String, version: String) {
        launchedVersions[agentID, default: []].insert(version)
    }

    // MARK: Install

    /// Installs a `.binary` distribution, or returns the existing install without any network.
    /// Concurrent calls for the same agent and version share one download and all see its progress.
    ///
    /// `allowsFileArchives` lets the archive be a `file://` URL. Only for an index that was itself
    /// read from a file, as test registries are; a real registry pointing at a file on this Mac is
    /// refused. `forLaunch` keeps this version through `removeOtherVersions` for the rest of the
    /// run, because a chat is about to start it.
    public func install(
        agentID: String,
        version: String,
        distribution: ACPDistribution,
        allowsFileArchives: Bool = false,
        forLaunch: Bool = false,
        progress: ProgressHandler? = nil
    ) async throws -> ACPInstalledAgent {
        guard case .binary(let archive, let cmd, let args, let env, let sha256) = distribution else {
            throw ACPInstallError.notBinaryDistribution
        }
        guard ACPInstallRules.isSafeComponent(agentID) else { throw ACPInstallError.invalidIdentifier(agentID) }
        guard ACPInstallRules.isSafeComponent(version) else { throw ACPInstallError.invalidIdentifier(version) }
        try ACPInstallRules.validate(cmd: cmd)

        let directory = root.appendingPathComponent(agentID).appendingPathComponent(version)
        if let existing = installed(at: directory, version: version, cmd: cmd, args: args, env: env) {
            if forLaunch { noteLaunch(of: agentID, version: version) }
            return existing
        }
        try checkSource(archive, allowsFiles: allowsFileArchives)

        let installed = try await installs.value(for: "\(agentID)/\(version)", progress: progress) { report in
            // The one that was running when this caller looked may be done by now.
            if let existing = await self.installed(at: directory, version: version, cmd: cmd, args: args, env: env) { return existing }
            return try await self.doInstall(
                agentID: agentID, version: version, archive: archive, cmd: cmd, args: args,
                env: env, sha256: sha256, progress: report
            )
        }
        if forLaunch { noteLaunch(of: agentID, version: version) }
        return installed
    }

    /// The program is run as the user, so it must not come over a connection anyone on the network
    /// could rewrite. A checksum does not cover this: the registry may not offer one.
    private func checkSource(_ archive: URL, allowsFiles: Bool) throws {
        if archive.isFileURL {
            guard allowsFiles else { throw ACPInstallError.localArchiveRejected }
        } else if archive.scheme != "https" {
            throw ACPInstallError.downloadFailed(String(localized: "the registry lists an insecure download address"))
        }
    }

    /// How many callers wait on the install of this version, for tests.
    func waiterCount(agentID: String, version: String) async -> Int {
        await installs.waiterCount(for: "\(agentID)/\(version)")
    }

    private func doInstall(
        agentID: String, version: String, archive: URL, cmd: String, args: [String],
        env: [String: String], sha256: String?, progress: @escaping ProgressHandler
    ) async throws -> ACPInstalledAgent {
        let finalDirectory = root.appendingPathComponent(agentID).appendingPathComponent(version)
        let staging = try makeStaging(agentID: agentID)
        defer { try? FileManager.default.removeItem(at: staging) }
        let (content, verified) = try await fetch(archive, cmd: cmd, sha256: sha256, into: staging, progress: progress)
        await clearQuarantine(content)

        try commit(content, to: finalDirectory, marker: Marker(checksumVerified: verified, package: nil, cmd: cmd, args: args, env: env))

        guard let result = installed(at: finalDirectory, version: version, cmd: cmd, args: args, env: env) else {
            throw ACPInstallError.executableMissing(cmd)
        }
        await progress(1)
        return result
    }

    private func makeStaging(agentID: String) throws -> URL {
        let agentDirectory = root.appendingPathComponent(agentID)
        sweepStaleStaging(in: agentDirectory)
        // Dot-prefixed so listings and cleanup never mistake it for a version.
        let staging = agentDirectory.appendingPathComponent(".staging-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            throw ACPInstallError.installFailed(error.localizedDescription)
        }
        return staging
    }

    /// Downloads, checks and unpacks `archive` inside `staging`.
    private func fetch(
        _ archive: URL, cmd: String, sha256: String?, into staging: URL, progress: @escaping ProgressHandler
    ) async throws -> (content: URL, isVerified: Bool) {
        let fileManager = FileManager.default
        let downloaded = staging.appendingPathComponent("download")
        await onDownload(archive)
        try await download(archive, to: downloaded, progress: progress)

        var verified = false
        if let expected = sha256?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !expected.isEmpty {
            let actual = try Self.sha256Hex(of: downloaded)
            guard actual == expected else {
                throw ACPInstallError.checksumMismatch(expected: expected, actual: actual)
            }
            verified = true
        }

        // The archive is unpacked one level below `unpack` so that an entry climbing out of
        // `content` lands in `unpack`, where the check below can see it.
        let unpack = staging.appendingPathComponent("unpack")
        let content = unpack.appendingPathComponent("content")
        try fileManager.createDirectory(at: content, withIntermediateDirectories: true)
        try await unpackArchive(downloaded, named: archive.lastPathComponent, cmd: cmd, into: content)

        let siblings = (try? fileManager.contentsOfDirectory(atPath: unpack.path)) ?? []
        guard siblings == ["content"] else { throw ACPInstallError.unsafeArchive }
        let stagedExecutable = try resolveExecutable(in: content, cmd: cmd)
        try makeExecutable(stagedExecutable)
        return (content, verified)
    }

    // MARK: For another machine

    /// A program that was downloaded and checked here, packed again to be sent somewhere else.
    final class Parcel: Sendable {
        let archive: Data
        let isVerified: Bool
        private let staging: URL

        fileprivate init(archive: Data, isVerified: Bool, staging: URL) {
            self.archive = archive
            self.isVerified = isVerified
            self.staging = staging
        }

        deinit { try? FileManager.default.removeItem(at: staging) }
    }

    /// Downloads a `.binary` distribution for some other machine. Everything `install` checks about an
    /// archive is checked here, and what goes on is always a `.tar.gz`, which any system can unpack
    /// without a program it may lack. Those for Linux are that already, and at 200 MB packing one again
    /// takes longer than the download.
    func pack(
        agentID: String, distribution: ACPDistribution, allowsFileArchives: Bool, progress: @escaping ProgressHandler
    ) async throws -> Parcel {
        guard case .binary(let archive, let cmd, _, _, let sha256) = distribution else { throw ACPInstallError.notBinaryDistribution }
        guard ACPInstallRules.isSafeComponent(agentID) else { throw ACPInstallError.invalidIdentifier(agentID) }
        try ACPInstallRules.validate(cmd: cmd)
        try checkSource(archive, allowsFiles: allowsFileArchives)
        let staging = try makeStaging(agentID: agentID)
        do {
            let (content, verified) = try await fetch(archive, cmd: cmd, sha256: sha256, into: staging, progress: progress)
            var packed = staging.appendingPathComponent("download")
            if ![".tar.gz", ".tgz"].contains(where: archive.lastPathComponent.lowercased().hasSuffix) {
                packed = staging.appendingPathComponent("packed.tar.gz")
                // Without the first options it would tell the machine the user's name on this Mac, and
                // leave a `._` file for every attribute.
                try await Self.run("/usr/bin/tar", [
                    "--no-mac-metadata", "--no-xattrs", "--no-acls", "--no-fflags", "--uid", "0", "--gid", "0", "--uname", "", "--gname", "",
                    "--options", "gzip:compression-level=1", "-czf", packed.path, "-C", content.path, ".",
                ])
            }
            try? FileManager.default.removeItem(at: staging.appendingPathComponent("unpack"))
            return Parcel(archive: try Data(contentsOf: packed, options: .alwaysMapped), isVerified: verified, staging: staging)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    // MARK: Package install

    /// Installs an `.npx` distribution into a private npm prefix, or returns the existing install
    /// without starting any process. The agent then runs as `node <bin>`, which starts in a fraction
    /// of the time a cold `npx -y` needs to download and unpack the package.
    ///
    /// npm gives no usable fractional progress, so `progress` is called exactly once, with 1, when
    /// the install has finished. Concurrent calls for the same agent and version share one install.
    public func installPackage(
        agentID: String,
        version: String,
        distribution: ACPDistribution,
        tools: ACPNodeTools,
        forLaunch: Bool = false,
        progress: ProgressHandler? = nil
    ) async throws -> ACPInstalledAgent {
        guard case .npx(let package, let args, let env) = distribution else {
            throw ACPInstallError.notPackageDistribution
        }
        guard ACPInstallRules.isSafeComponent(agentID) else { throw ACPInstallError.invalidIdentifier(agentID) }
        guard ACPInstallRules.isSafeComponent(version) else { throw ACPInstallError.invalidIdentifier(version) }
        guard let name = ACPInstallRules.packageName(ofSpec: package) else { throw ACPInstallError.invalidPackageSpec(package) }

        // Explicit directory flag: URLs compare unequal otherwise, depending on whether the path existed yet.
        let directory = root.appendingPathComponent(agentID).appendingPathComponent(version, isDirectory: true)
        if let existing = installedPackage(
            at: directory, version: version, package: package, name: name, args: args, env: env, node: tools.node
        ) {
            if forLaunch { noteLaunch(of: agentID, version: version) }
            return existing
        }
        for tool in [tools.npm, tools.node] where !FileManager.default.isExecutableFile(atPath: tool.path) {
            throw ACPInstallError.toolMissing(tool.path)
        }

        let timeout = npmTimeout
        let installed = try await installs.value(for: "\(agentID)/\(version)", progress: progress) { report in
            if let existing = await self.installedPackage(
                at: directory, version: version, package: package, name: name, args: args, env: env, node: tools.node
            ) { return existing }
            return try await self.doInstallPackage(
                agentID: agentID, version: version, package: package, name: name,
                args: args, env: env, tools: tools, timeout: timeout, progress: report
            )
        }
        if forLaunch { noteLaunch(of: agentID, version: version) }
        return installed
    }

    private func doInstallPackage(
        agentID: String, version: String, package: String, name: String,
        args: [String], env: [String: String], tools: ACPNodeTools, timeout: Duration, progress: ProgressHandler
    ) async throws -> ACPInstalledAgent {
        let fileManager = FileManager.default
        let agentDirectory = root.appendingPathComponent(agentID)
        let finalDirectory = agentDirectory.appendingPathComponent(version, isDirectory: true)
        sweepStaleStaging(in: agentDirectory)

        let staging = agentDirectory.appendingPathComponent(".staging-\(UUID().uuidString)")
        let prefix = staging.appendingPathComponent("prefix")
        do {
            try fileManager.createDirectory(at: prefix, withIntermediateDirectories: true)
        } catch {
            throw ACPInstallError.installFailed(error.localizedDescription)
        }
        defer { try? fileManager.removeItem(at: staging) }

        // npm's launcher finds `node` through PATH. The rest of the environment is kept because
        // npm needs HOME for its cache and breaks without it.
        var environment = ProcessInfo.processInfo.environment
        environment.merge(tools.environment) { _, shell in shell }
        environment["PATH"] = tools.path
        let result: ProcessResult
        do {
            result = try await Self.runProcess(
                tools.npm.path,
                // By default npm waits over a minute between tries before it admits to being offline.
                ["install", "--prefix", prefix.path, "--fetch-retry-mintimeout=1000", "--fetch-retry-maxtimeout=5000", "--no-audit", "--no-fund", "--loglevel=error", package],
                environment: environment,
                timeout: timeout
            )
        } catch is ProcessTimedOut {
            throw ACPInstallError.npmTimedOut(minutes: max(1, Int(timeout.components.seconds / 60)))
        } catch {
            throw ACPInstallError.npmFailed(stderr: error.localizedDescription)
        }
        guard result.status == 0 else { throw NpmOutput.failure(result.stderr) }

        // Checked before the move so a package that cannot run never reaches the install directory.
        _ = try resolveBin(in: prefix, name: name)

        // Moving the whole prefix keeps `node_modules/.bin` valid because npm links relatively.
        try commit(prefix, to: finalDirectory, marker: Marker(checksumVerified: false, package: package, args: args, env: env))

        guard let result = installedPackage(
            at: finalDirectory, version: version, package: package, name: name, args: args, env: env, node: tools.node
        ) else {
            try? fileManager.removeItem(at: finalDirectory)
            throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "the installed files could not be read back"))
        }
        await progress(1)
        return result
    }

    private func installedPackage(
        at directory: URL, version: String, package: String, name: String,
        args: [String], env: [String: String], node: URL
    ) -> ACPInstalledAgent? {
        guard let marker = readMarker(in: directory), marker.package == package,
              let bin = try? resolveBin(in: directory, name: name)
        else { return nil }
        return ACPInstalledAgent(
            launch: ACPLaunchSpec(command: .file(node), arguments: [bin.path] + (marker.args ?? args), environment: marker.env ?? env),
            installDirectory: directory,
            version: version,
            source: .npmPackage,
            checksumVerified: false
        )
    }

    /// The JavaScript entry point of the package installed under `prefix`, symlinks resolved.
    private func resolveBin(in prefix: URL, name: String) throws -> URL {
        let packageDirectory = prefix.appendingPathComponent("node_modules").appendingPathComponent(name)
        guard let data = try? Data(contentsOf: packageDirectory.appendingPathComponent("package.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "its package.json is missing or unreadable")) }

        let relative = try ACPInstallRules.bin(in: manifest, package: name)
        let candidate = packageDirectory.appendingPathComponent(relative)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw ACPInstallError.noRunnableBin(package: name, reason: String(localized: "its bin \"\(relative)\" does not exist"))
        }
        // The bin is data from the package, so containment is judged on resolved paths.
        let resolved = candidate.resolvingSymlinksInPath()
        let base = prefix.resolvingSymlinksInPath().path
        guard resolved.path.hasPrefix(base + "/") else { throw ACPInstallError.executableOutsideInstall(relative) }
        return resolved
    }

    /// Whether the program of the install in `directory` is there, as far as its marker tells.
    private func isComplete(_ directory: URL) -> Bool {
        guard let marker = readMarker(in: directory) else { return false }
        if let package = marker.package {
            return ACPInstallRules.packageName(ofSpec: package).map { (try? resolveBin(in: directory, name: $0)) != nil } ?? false
        }
        return marker.cmd.map { (try? resolveExecutable(in: directory, cmd: $0)) != nil } ?? true
    }

    /// Marks a staged install complete and moves it into place. One that is there already stays until
    /// then, and comes back when the move fails.
    private func commit(_ content: URL, to finalDirectory: URL, marker: Marker) throws {
        let fileManager = FileManager.default
        let replaced = finalDirectory.deletingLastPathComponent().appendingPathComponent(".staging-\(UUID().uuidString)")
        do {
            // While it is still staged, so a version folder is never there without its marker.
            try JSONEncoder().encode(marker).write(to: content.appendingPathComponent(Self.markerName), options: .atomic)
            let isReplacing = fileManager.fileExists(atPath: finalDirectory.path)
            if isReplacing { try fileManager.moveItem(at: finalDirectory, to: replaced) }
            do {
                try fileManager.moveItem(at: content, to: finalDirectory)
            } catch {
                if isReplacing { try? fileManager.moveItem(at: replaced, to: finalDirectory) }
                throw error
            }
            try? fileManager.removeItem(at: replaced)
        } catch {
            throw ACPInstallError.installFailed(error.localizedDescription)
        }
    }

    // MARK: Checks

    private func readMarker(in directory: URL) -> Marker? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(Self.markerName)) else { return nil }
        return try? JSONDecoder().decode(Marker.self, from: data)
    }

    private func installed(
        at directory: URL, version: String, cmd: String, args: [String], env: [String: String]
    ) -> ACPInstalledAgent? {
        guard let marker = readMarker(in: directory), marker.package == nil,
              let executable = try? resolveExecutable(in: directory, cmd: marker.cmd ?? cmd),
              FileManager.default.isExecutableFile(atPath: executable.path)
        else { return nil }
        return ACPInstalledAgent(
            launch: ACPLaunchSpec(command: .file(executable), arguments: marker.args ?? args, environment: marker.env ?? env),
            installDirectory: directory,
            version: version,
            source: .binary,
            checksumVerified: marker.checksumVerified
        )
    }

    private func resolveExecutable(in directory: URL, cmd: String) throws -> URL {
        try ACPInstallRules.validate(cmd: cmd)
        let candidate = directory.appendingPathComponent(cmd)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            throw ACPInstallError.executableMissing(cmd)
        }
        // A symlink inside the archive can aim anywhere, so containment is judged on resolved paths.
        let resolved = candidate.resolvingSymlinksInPath()
        let base = directory.resolvingSymlinksInPath().path
        guard resolved.path.hasPrefix(base + "/") else { throw ACPInstallError.executableOutsideInstall(cmd) }
        return resolved
    }

    private func makeExecutable(_ url: URL) throws {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let current = (attributes?[.posixPermissions] as? Int) ?? 0o644
        do {
            try FileManager.default.setAttributes([.posixPermissions: current | 0o755], ofItemAtPath: url.path)
        } catch {
            throw ACPInstallError.installFailed(error.localizedDescription)
        }
    }

    /// Staging directories survive only if the app died mid-install; anything over an hour old is
    /// garbage. The age limit keeps this from deleting a sibling version's live download.
    private func sweepStaleStaging(in agentDirectory: URL) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: agentDirectory.path)) ?? []
        for name in names where name.hasPrefix(".staging-") {
            let url = agentDirectory.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if let modified, Date().timeIntervalSince(modified) > 3600 {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: Download

    private func download(_ url: URL, to destination: URL, progress: @escaping ProgressHandler) async throws {
        let (stream, continuation) = AsyncStream.makeStream(of: Double.self)
        let pump = Task {
            for await fraction in stream { await progress(fraction) }
        }
        let delegate = DownloadProgress(continuation: continuation)
        do {
            let (temporary, response) = try await session.download(from: url, delegate: delegate)
            continuation.finish()
            await pump.value
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temporary)
                throw ACPInstallError.downloadFailed(String(localized: "the server answered with status \(http.statusCode)"))
            }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch let error as ACPInstallError {
            continuation.finish()
            throw error
        } catch let error as URLError {
            continuation.finish()
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .timedOut, .dataNotAllowed, .internationalRoamingOff:
                throw ACPInstallError.noNetwork
            default:
                throw ACPInstallError.downloadFailed(error.localizedDescription)
            }
        } catch {
            continuation.finish()
            throw ACPInstallError.downloadFailed(error.localizedDescription)
        }
    }

    private static func sha256Hex(of file: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file)
        } catch {
            throw ACPInstallError.installFailed(error.localizedDescription)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Unpack

    private func unpackArchive(_ file: URL, named name: String, cmd: String, into content: URL) async throws {
        let lowered = name.lowercased()
        if lowered.hasSuffix(".zip") {
            try await Self.run("/usr/bin/ditto", ["-x", "-k", file.path, content.path])
        } else if [".tar.gz", ".tgz", ".tar.bz2", ".tbz2"].contains(where: lowered.hasSuffix) {
            try await Self.run("/usr/bin/tar", ["-xf", file.path, "-C", content.path])
        } else if lowered.hasSuffix(".tar") || lowered.hasSuffix(".tar.xz") || lowered.hasSuffix(".7z")
            || lowered.hasSuffix(".dmg") || lowered.hasSuffix(".pkg") {
            throw ACPInstallError.unsupportedArchive(name)
        } else {
            // A bare executable: it becomes whatever `cmd` says it is called.
            let target = content.appendingPathComponent(cmd)
            do {
                try FileManager.default.createDirectory(
                    at: target.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try FileManager.default.moveItem(at: file, to: target)
            } catch {
                throw ACPInstallError.installFailed(error.localizedDescription)
            }
        }
    }

    private func clearQuarantine(_ directory: URL) async {
        // Absent attribute makes xattr exit non-zero; that is the normal case.
        _ = try? await Self.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", directory.path])
    }

    private static func run(_ tool: String, _ arguments: [String]) async throws {
        let result: ProcessResult
        do {
            result = try await runProcess(tool, arguments, environment: nil)
        } catch {
            throw ACPInstallError.unpackFailed(tool: tool, stderr: error.localizedDescription)
        }
        guard result.status == 0 else { throw ACPInstallError.unpackFailed(tool: tool, stderr: result.stderr) }
    }

    private struct ProcessResult {
        var status: Int32
        var stderr: String
    }

    private struct ProcessTimedOut: Error {}

    /// Runs a tool to completion, discarding stdout. A nil `environment` inherits the app's.
    ///
    /// Cancelling the calling task terminates the tool, and so does running past `timeout`, which
    /// throws `ProcessTimedOut`.
    private static func runProcess(
        _ tool: String, _ arguments: [String], environment: [String: String]?, timeout: Duration? = nil
    ) async throws -> ProcessResult {
        let errorFile = FileManager.default.temporaryDirectory.appendingPathComponent("acp-tool-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: errorFile.path, contents: nil),
              let errorHandle = try? FileHandle(forWritingTo: errorFile)
        else { throw ACPInstallError.installFailed(String(localized: "could not capture output")) }
        defer {
            try? errorHandle.close()
            try? FileManager.default.removeItem(at: errorFile)
        }
        // stderr goes to a file rather than a pipe so a chatty tool can never block on a full buffer.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorHandle
        let control = ProcessControl(process)
        let timer = timeout.map { timeout in
            Task {
                try await Task.sleep(for: timeout)
                control.stop(timedOut: true)
            }
        }
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try control.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        } onCancel: {
            control.stop(timedOut: false)
        }
        if control.didTimeOut { throw ProcessTimedOut() }
        try Task.checkCancellation()
        let stderr = (try? String(contentsOf: errorFile, encoding: .utf8)) ?? ""
        return ProcessResult(status: process.terminationStatus, stderr: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// Starts a process and stops it from any thread, without ever terminating one that was never
/// launched, which `Process` answers with an exception.
private final class ProcessControl: Sendable {
    private struct State {
        var isLaunched = false
        var isStopped = false
        var didTimeOut = false
    }

    private let process: Process
    private let state = Mutex(State())

    init(_ process: Process) {
        self.process = process
    }

    var didTimeOut: Bool { state.withLock { $0.didTimeOut } }

    /// Throws `CancellationError` when `stop` came first.
    func run() throws {
        try state.withLock { state in
            guard !state.isStopped else { throw CancellationError() }
            try process.run()
            state.isLaunched = true
        }
    }

    func stop(timedOut: Bool) {
        state.withLock { state in
            guard !state.isStopped else { return }
            state.isStopped = true
            state.didTimeOut = timedOut
            if state.isLaunched, process.isRunning { process.terminate() }
        }
    }
}

/// Waits for `task` the way `task.value` does, except that cancelling the waiting task ends the
/// wait at once with `CancellationError`. `task` itself is not cancelled and runs on.
func waitCancellably<Value: Sendable>(for task: Task<Value, any Error>) async throws -> Value {
    let gate = WaitGate<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            guard gate.install(continuation) else {
                continuation.resume(throwing: CancellationError())
                return
            }
            Task { gate.resume(with: await task.result) }
        }
    } onCancel: {
        gate.cancel()
    }
}

/// Resumes one continuation exactly once: with the result, or with cancellation, whichever is first.
private final class WaitGate<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var isCancelled = false
    }

    private let state = Mutex(State())

    /// False when the wait was cancelled before it began.
    func install(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        state.withLock { state in
            guard !state.isCancelled else { return false }
            state.continuation = continuation
            return true
        }
    }

    func resume(with result: Result<Value, any Error>) {
        take()?.resume(with: result)
    }

    func cancel() {
        let continuation = state.withLock { state in
            state.isCancelled = true
            return state.continuation.take()
        }
        continuation?.resume(throwing: CancellationError())
    }

    private func take() -> CheckedContinuation<Value, any Error>? {
        state.withLock { $0.continuation.take() }
    }
}

/// Forwards the progress of one download as fractions. Silent when the size is unknown.
///
/// It watches the task's `Progress` rather than implementing the download delegate's byte
/// callback: a delegate handed to the async download API only gets task-level callbacks, so that
/// byte callback never runs and a 200 MB download would show no progress at all.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    private let continuation: AsyncStream<Double>.Continuation
    private let observation = Mutex<NSKeyValueObservation?>(nil)

    init(continuation: AsyncStream<Double>.Continuation) {
        self.continuation = continuation
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let continuation = continuation
        let observation = task.progress.observe(\.fractionCompleted) { progress, _ in
            // An unknown length reports a total of zero or less and a fraction that means nothing.
            guard progress.totalUnitCount > 0 else { return }
            continuation.yield(min(1, max(0, progress.fractionCompleted)))
        }
        self.observation.withLock { $0 = observation }
    }
}
