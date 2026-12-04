import Foundation

/// What the app offers every adapter when it asks them to put their integration in place, once per
/// launch and before any session starts.
public struct PreparationContext: Sendable {
    /// The app's support directory. Its path survives app updates and moves, unlike the bundle's,
    /// so an agent that loads files of ours from a path it is given should find them here.
    public var supportDirectory: URL
    /// A file the app bundles, by name and extension, or nil when the bundle lacks it.
    public var bundledResource: @Sendable (_ name: String, _ extension: String) -> URL?

    public init(supportDirectory: URL, bundledResource: @escaping @Sendable (_ name: String, _ extension: String) -> URL?) {
        self.supportDirectory = supportDirectory
        self.bundledResource = bundledResource
    }
}

/// Where opt-in hook entries stand in a settings file the user owns.
public enum UserHooksStatus: Equatable, Sendable {
    case notInstalled, installed, outdated
}

/// Hook entries an agent can take into the user's own config, so one the user starts by hand in a
/// shell tab reports to the app like one the app started. The entries run the helper through its
/// stable link (`link`) and report to the app's socket (`socket`). Every operation reads or writes
/// files, so keep them off the main actor.
public struct UserSettingsHooks: Sendable {
    /// The variables `settingsFile` reads. The app asks the login shell for them, since they are
    /// usually exported from an rc file that an app started from the Dock never sees.
    public var settingsFileVariables: [String]
    /// The file the entries go into, given those variables and the user's home directory.
    public var settingsFile: @Sendable (_ environment: [String: String], _ home: URL) -> URL
    public var status: @Sendable (_ file: URL, _ link: URL, _ socket: URL) throws -> UserHooksStatus
    public var install: @Sendable (_ file: URL, _ link: URL, _ socket: URL) throws -> Void
    /// Removes only the app's own entries and leaves a missing file missing.
    public var uninstall: @Sendable (_ file: URL, _ link: URL) throws -> Void

    public init(
        settingsFileVariables: [String],
        settingsFile: @escaping @Sendable (_ environment: [String: String], _ home: URL) -> URL,
        status: @escaping @Sendable (_ file: URL, _ link: URL, _ socket: URL) throws -> UserHooksStatus,
        install: @escaping @Sendable (_ file: URL, _ link: URL, _ socket: URL) throws -> Void,
        uninstall: @escaping @Sendable (_ file: URL, _ link: URL) throws -> Void
    ) {
        self.settingsFileVariables = settingsFileVariables
        self.settingsFile = settingsFile
        self.status = status
        self.install = install
        self.uninstall = uninstall
    }
}

/// A group of agent specific settings, shown below the agent's presets. AgentKit has no UI, so it
/// describes the rows and the app draws them; every text the user reads comes from here.
public struct AgentSettingsSection: Sendable {
    public var rows: [AgentSettingsRow]
    /// Shown under the section; nil for none.
    public var footer: String?

    public init(rows: [AgentSettingsRow], footer: String? = nil) {
        self.rows = rows
        self.footer = footer
    }
}

/// One kind of agent specific setting. `accessibilityIdentifier` is what UI tests look the row up
/// by, so keep it stable.
public enum AgentSettingsRow: Sendable {
    /// Whether the agent runs the app's hooks, for an agent that only does once the user trusted
    /// them (see `AgentAdapter.hookTrustToken(link:)`). `inactiveExplanation` says what to do about
    /// it and is shown only while they are not active.
    case hookTrustStatus(inactiveExplanation: String, accessibilityIdentifier: String)
    /// A folder the integration lives in, with a button that reveals it in the Finder.
    /// `location` is given the app's support directory.
    case folder(label: String, location: @Sendable (_ supportDirectory: URL) -> URL, accessibilityIdentifier: String)
    /// The switch for the adapter's `userSettingsHooks`, with the file they live in while it is on.
    /// `accessibilityLabel` names the switch for VoiceOver, which a grouped form leaves without one.
    case userSettingsHooks(title: String, accessibilityLabel: String, accessibilityIdentifier: String)
}
