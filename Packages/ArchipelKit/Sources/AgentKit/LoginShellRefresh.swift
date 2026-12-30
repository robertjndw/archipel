import Foundation

/// When it is worth asking the login shell again for what it exports. Installers put their folder on
/// the PATH in a shell profile, which an app that asked once at launch would not hear of until it is
/// started again. Asking runs all of the user's startup files, so not on every return to the app.
public struct LoginShellRefresh: Sendable {
    /// What of the agents was found with the PATH known so far.
    public enum Found: Sendable {
        case nothing, some, everything
    }

    private var askedAt: ContinuousClock.Instant
    private var profiles: [String: Date]

    /// While no agent is found the user is probably setting one up, and going back and forth.
    static let soon = Duration.seconds(10)
    /// For what is set in a file the startup files only read, whose own date says nothing.
    static let later = Duration.seconds(600)

    public init(profiles: [String: Date], at now: ContinuousClock.Instant = .now) {
        askedAt = now
        self.profiles = profiles
    }

    public func isDue(found: Found, profiles: [String: Date], at now: ContinuousClock.Instant = .now) -> Bool {
        if hasChanged(profiles) { return true }
        let age = askedAt.duration(to: now)
        return switch found {
        case .nothing: age >= Self.soon
        case .some: age >= Self.later
        case .everything: false
        }
    }

    public func hasChanged(_ profiles: [String: Date]) -> Bool {
        profiles != self.profiles
    }

    public mutating func asked(profiles: [String: Date], at now: ContinuousClock.Instant = .now) {
        askedAt = now
        self.profiles = profiles
    }

    /// The startup files of zsh, bash and fish that exist, with when they last changed. A linked one,
    /// as dotfile managers set them up, counts by the file it leads to.
    public static func profiles(home: URL, environment: [String: String] = [:]) -> [String: Date] {
        let config = environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            ?? home.appending(path: ".config", directoryHint: .isDirectory)
        let zsh = environment["ZDOTDIR"].flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) } ?? home
        let files = [".zshenv", ".zprofile", ".zshrc", ".zlogin"].map { zsh.appending(path: $0) }
            + [home.appending(path: ".zshenv")]
            + [".profile", ".bash_profile", ".bash_login", ".bashrc"].map { home.appending(path: $0) }
            // A folder's date changes when a file is added to it.
            + ["fish/config.fish", "fish/conf.d", "fish/fish_variables"].map { config.appending(path: $0) }
            + [URL(filePath: "/etc/paths"), URL(filePath: "/etc/paths.d")]
        var dates: [String: Date] = [:]
        for file in files {
            let path = file.resolvingSymlinksInPath().path
            if let date = try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date { dates[path] = date }
        }
        return dates
    }
}
