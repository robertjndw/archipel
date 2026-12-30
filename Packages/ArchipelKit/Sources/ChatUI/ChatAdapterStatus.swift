import ACPKit
import Foundation
import Observation

/// Looks after an agent's adapter in one place: this Mac or another machine.
public protocol ChatAdapterInstalling: ChatLaunching {
    func installedAdapter() async throws -> ChatInstalledAdapter?
    /// Asks the registry over the network. Nil when the agent runs through its own CLI.
    func checkForUpdate() async throws -> ChatAgentUpdateCheck?
    /// Installs the current version unless it is there, and returns the version there is then.
    func update(progress: @escaping @Sendable (ChatLauncher.Progress) -> Void) async throws -> String?
    /// Node.js is needed to install the adapter and known to be missing.
    func lacksNode() async -> Bool
}

extension ChatLauncher: ChatAdapterInstalling {
    /// Read from the registry copy on disk, so this can be said before anything is downloaded.
    public func lacksNode() async -> Bool {
        let entry = await registry.offlineIndex().index.agent(id: support.registryID)
        guard case .npx? = entry?.distribution(for: platform) else { return false }
        return locate("node") == nil || locate("npm") == nil
    }
}

extension RemoteChatLauncher: ChatAdapterInstalling {
    /// Asking takes a round trip, and an install says so itself.
    public func lacksNode() async -> Bool { false }
}

/// An agent's adapter in one place as Settings shows it, with the install or check under way. The app
/// keeps it, so an install goes on when the user looks at another agent or closes Settings.
@MainActor @Observable
public final class ChatAdapterStatus {
    public private(set) var isLoaded: Bool
    public private(set) var installed: ChatInstalledAdapter?
    /// The last answer from the registry, nil until something newer is known of or the user asked.
    public private(set) var latest: ChatAgentUpdateCheck?
    /// Installing would only fail.
    public private(set) var needsNode = false
    /// What is going on right now, nil when nothing is.
    public private(set) var progress: ChatLauncher.Progress?
    /// Why the last install, check or look at the adapter failed.
    public var failure: String? { workFailure ?? lookFailure }

    private var workFailure: String?
    /// Kept apart, since the next look that works settles it.
    private var lookFailure: String?

    @ObservationIgnored private var work: Task<Void, Never>?

    /// How old the registry's list may be before looking at the adapter fetches it again.
    static let listAge: TimeInterval = 24 * 3600

    public init(
        isLoaded: Bool = false, installed: ChatInstalledAdapter? = nil, latest: ChatAgentUpdateCheck? = nil, progress: ChatLauncher.Progress? = nil,
        failure: String? = nil
    ) {
        self.isLoaded = isLoaded
        self.installed = installed
        self.latest = latest
        self.progress = progress
        workFailure = failure
    }

    public var isUpdateAvailable: Bool { latest?.isUpdateAvailable == true }

    /// Whether what is going on is an install, which takes long enough to want to stop it.
    public var isInstalling: Bool { progress != nil && progress != .checkingRegistry }

    /// Reads what is installed, then sees whether the registry has something newer. Nothing is said
    /// when that can't be found out, since nobody asked.
    public func load(_ launcher: any ChatAdapterInstalling) async {
        guard progress == nil else { return }
        do {
            let found = try await launcher.installedAdapter()
            let needsNode = await launcher.lacksNode()
            guard progress == nil else { return }
            if found?.version != installed?.version { latest = nil }
            (installed, self.needsNode) = (found, needsNode)
        } catch {
            if progress == nil, !(error is CancellationError) { lookFailure = error.localizedDescription }
            return
        }
        lookFailure = nil
        isLoaded = true
        guard let version = installed?.version else { return }
        let index = await launcher.registry.index(maxAge: Self.listAge)
        guard index.source != .bundled, let entry = index.index.agent(id: launcher.support.registryID) else { return }
        let check = ChatAgentUpdateCheck(installedVersion: version, latestVersion: entry.version)
        if check.isUpdateAvailable, progress == nil, installed?.version == version { latest = check }
    }

    /// Installs what is missing or newer, or asks whether there is something newer. Nothing while
    /// one of these is under way. Looks again when it couldn't tell yet what is installed.
    public func act(with launcher: any ChatAdapterInstalling) {
        guard progress == nil else { return }
        (workFailure, lookFailure) = (nil, nil)
        guard isLoaded else {
            Task { await load(launcher) }
            return
        }
        progress = .checkingRegistry
        let installs = installed == nil || isUpdateAvailable
        // Through a stream, since the launcher reports from whatever thread it is on, and a late
        // "Downloading" must not land after the end.
        let (updates, continuation) = AsyncStream.makeStream(of: ChatLauncher.Progress.self, bufferingPolicy: .bufferingNewest(1))
        work = Task {
            let watcher = Task {
                for await step in updates { progress = step }
            }
            do {
                if installs {
                    let version = try await launcher.update { continuation.yield($0) }
                    installed = try await launcher.installedAdapter() ?? installed
                    latest = version.map { ChatAgentUpdateCheck(installedVersion: $0, latestVersion: $0) }
                } else {
                    let check = try await launcher.checkForUpdate()
                    if let check, check.installedVersion != installed?.version { installed = try await launcher.installedAdapter() }
                    latest = check
                }
            } catch {
                if !Task.isCancelled { workFailure = error.localizedDescription }
            }
            continuation.finish()
            await watcher.value
            progress = nil
            work = nil
        }
    }

    public func cancel() {
        work?.cancel()
    }
}
