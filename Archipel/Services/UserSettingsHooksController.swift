import AgentKit
import Foundation
import Observation

/// Installs and maintains Archipel's opt-in hook entries in the user's own config of one agent
/// (`AgentAdapter.userSettingsHooks`), so that agent typed by hand into a shell tab reports to the
/// app.
///
/// The entries point at the `HelperLink` in the support directory rather than into the app bundle,
/// so moving or updating the app does not leave a stale path in a file the user owns. The link is
/// repointed at launch while the setting is on, and stays when it is off since agents that trust
/// hooks by command line point at it too.
@Observable
final class UserSettingsHooksController {
    enum State: Equatable {
        case unknown, notInstalled, installed, outdated
        /// Running from a read-only randomized path (a downloaded app opened without being moved),
        /// which would be gone after a relaunch.
        case translocated
        case failed(String)
    }

    private(set) var state: State = .unknown
    /// Where the entries live. Nil until the login shell has been asked for the variables that
    /// locate it.
    private(set) var settingsFile: URL?
    let agentID: String

    @ObservationIgnored private let hooks: UserSettingsHooks
    @ObservationIgnored private let helperLink: HelperLink
    @ObservationIgnored private var link: URL { helperLink.url }
    @ObservationIgnored private let socketURL: URL
    @ObservationIgnored private let settings: AppSettings
    /// Chains operations so a toggle during the launch refresh can't interleave with it and leave
    /// the file half-written.
    @ObservationIgnored private var lastOperation: Task<Void, Never>?

    init(agentID: String, hooks: UserSettingsHooks, helperLink: HelperLink, socketURL: URL, settings: AppSettings) {
        self.agentID = agentID
        self.hooks = hooks
        self.helperLink = helperLink
        self.socketURL = socketURL
        self.settings = settings
        settingsFile = settings.userHooksFilePath(for: agentID).map { URL(fileURLWithPath: $0) }
    }

    /// The switch in Settings, as the user last left it.
    var isEnabled: Bool {
        get { settings.userHooksEnabled(for: agentID) }
        set { settings.setUserHooksEnabled(newValue, for: agentID) }
    }

    private var rememberedFilePath: String? {
        get { settings.userHooksFilePath(for: agentID) }
        set { settings.setUserHooksFilePath(newValue, for: agentID) }
    }

    /// Fire and forget. Does nothing while the switch is off, so launches skip the login shell
    /// lookup unless the feature is in use.
    func refreshAtLaunch() {
        enqueue { [self] in
            guard isEnabled else { return }
            if isTranslocated {
                set(.translocated)
                return
            }
            let (file, isRemembered) = await targetFile()
            let (hooks, link, helperLink, socket) = (hooks, link, helperLink, socketURL)
            let result = await Task.detached { () -> Result<UserHooksStatus, Error> in
                Result {
                    try helperLink.refresh()
                    return try hooks.status(file, link, socket)
                }
            }.value
            switch result {
            case .failure(let error):
                set(.failed(error.localizedDescription))
            case .success(.notInstalled):
                // Only trust this for the file we wrote to. A guessed path (the login shell timed
                // out) may be the wrong file, and turning the switch off then would leave live
                // entries behind with nothing to remove them.
                if isRemembered {
                    isEnabled = false
                    rememberedFilePath = nil
                }
                set(.notInstalled)
            case .success(.installed):
                set(.installed)
            case .success(.outdated):
                await apply(install: true, file: file)
            }
        }
    }

    func setEnabled(_ on: Bool) async {
        await run { [self] in
            if on, isTranslocated {
                isEnabled = false
                set(.translocated)
                return
            }
            let (file, _) = on ? (await resolveSettingsFile(), false) : await targetFile()
            // Turning on after the config directory moved would otherwise strand the old file's entries.
            let previous = rememberedFilePath.map { URL(fileURLWithPath: $0) }
            let succeeded = await apply(install: on, file: file, alsoRemoveFrom: on && previous != file ? previous : nil)
            // A failed install leaves nothing behind, so the switch stays off. A failed removal may
            // leave entries in place, but the user asked for off.
            isEnabled = on && succeeded
        }
    }

    /// Re-reads the file, for when the settings pane appears or the user edited it by hand.
    func reload() async {
        await run { [self] in await refreshState() }
    }

    // MARK: Operations

    private func enqueue(_ body: @escaping () async -> Void) {
        let previous = lastOperation
        lastOperation = Task {
            await previous?.value
            await body()
        }
    }

    private func run(_ body: @escaping () async -> Void) async {
        enqueue(body)
        await lastOperation?.value
    }

    private var isTranslocated: Bool {
        helperLink.bundledHelper.path.contains("/AppTranslocation/")
    }

    private func refreshState() async {
        let (file, _) = await targetFile()
        let (hooks, link, socket) = (hooks, link, socketURL)
        let result = await Task.detached {
            Result { try hooks.status(file, link, socket) }
        }.value
        switch result {
        case .success(.notInstalled): set(isTranslocated && isEnabled ? .translocated : .notInstalled)
        case .success(.installed): set(.installed)
        case .success(.outdated): set(.outdated)
        case .failure(let error): set(.failed(error.localizedDescription))
        }
    }

    /// Returns whether the file ended up as asked.
    @discardableResult
    private func apply(install: Bool, file: URL, alsoRemoveFrom old: URL? = nil) async -> Bool {
        let (hooks, link, helperLink, socket) = (hooks, link, helperLink, socketURL)
        let result = await Task.detached { () -> Result<UserHooksStatus, Error> in
            Result {
                if let old { try? hooks.uninstall(old, link) }
                if install {
                    try helperLink.refresh()
                    try hooks.install(file, link, socket)
                } else {
                    try hooks.uninstall(file, link)
                }
                return try hooks.status(file, link, socket)
            }
        }.value
        switch result {
        case .success(let status):
            rememberedFilePath = install ? file.path : nil
            if settingsFile != file { settingsFile = file }
            set(status == .installed ? .installed : status == .outdated ? .outdated : .notInstalled)
            return true
        case .failure(let error):
            set(.failed(error.localizedDescription))
            return false
        }
    }

    private func set(_ new: State) {
        if state != new { state = new }
    }

    /// Prefers the remembered file, since that is where our entries are. Asks the login shell only
    /// when there is none.
    private func targetFile() async -> (file: URL, isRemembered: Bool) {
        if let path = rememberedFilePath {
            return (URL(fileURLWithPath: path), true)
        }
        return (await resolveSettingsFile(), false)
    }

    /// The variables that locate the file (an agent's config directory, say) are usually exported
    /// from an rc file, which an app started from the Dock never sees. A value is cached for the
    /// app's lifetime. Nil is not, since an unset variable looks the same as a shell that timed out.
    @ObservationIgnored private var loginVariables: [String: String] = [:]

    private func resolveSettingsFile() async -> URL {
        for name in hooks.settingsFileVariables where loginVariables[name] == nil {
            // Detached because the lookup blocks on a subprocess and would otherwise run on the
            // main actor, which this class inherits.
            let fromShell = await Task.detached { await LoginEnvironment.resolveVariable(name) }.value
            loginVariables[name] = fromShell
        }
        var environment: [String: String] = [:]
        for name in hooks.settingsFileVariables {
            environment[name] = loginVariables[name] ?? ProcessInfo.processInfo.environment[name]
        }
        let file = hooks.settingsFile(environment, FileManager.default.homeDirectoryForCurrentUser)
        if settingsFile != file { settingsFile = file }
        return file
    }
}
