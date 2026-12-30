import Foundation
import SandboxKit

/// Where Claude Code keeps what it needs between sessions.
struct ClaudeHome: Sendable {
    static let configVariable = "CLAUDE_CONFIG_DIR"

    /// The real path, as the sandbox sees it.
    let home: String
    /// The config folder, and the file for account and state, which is in it only when that was moved.
    /// Both as Claude spells them: either can be a link, often into a repository with dotfiles.
    private let config: String
    private let stateFile: String
    /// The value to hand on. Claude names its Keychain item after it, so it is not set when the user
    /// has not set it, even though it would be the same folder.
    let configValue: String?

    init(home: URL, environment: [String: String]) {
        let folder = SandboxPath.resolvedPath(home)
        self.home = folder
        if let value = environment[Self.configVariable], value.hasPrefix("/") {
            configValue = value
            config = value
            stateFile = value + "/.claude.json"
        } else {
            configValue = nil
            config = folder + "/.claude"
            stateFile = folder + "/.claude.json"
        }
    }

    /// The real paths of the folders Claude writes to in every project.
    var sessionFolders: [String] { ["sessions", "session-env"].map { Self.real("\(config)/\($0)") } }

    /// The files Claude writes by themselves. For one that is a link also the place of the link, since
    /// that is where Claude puts the lock.
    var files: [String] {
        spelledFiles.flatMap { file in
            let name = file as NSString
            return [Self.real(name.deletingLastPathComponent) + "/" + name.lastPathComponent, Self.real(file)]
        }
    }

    private var spelledFiles: [String] {
        [
            stateFile,
            // Two Claudes must not renew the login at the same time: the old token works only once.
            config + "/.oauth_refresh.lock", config + "/.storage-write.lock",
            // Where the login is when the Keychain could not be used.
            config + "/.credentials.json",
        ]
    }

    /// The links between what Claude opens and the real paths of the rest.
    func links(of workingFolder: String) -> [String] {
        let folders = ["sessions", "session-env"].map { "\(config)/\($0)" } + [name(of: workingFolder).map { "\(config)/projects/\($0)" }].compactMap(\.self)
        return (folders + spelledFiles).flatMap(SandboxPath.links)
    }

    private static func real(_ path: String) -> String { SandboxPath.resolvedPath(URL(filePath: path)) }

    /// Where Claude keeps the conversations of a working folder. The same rule as in Claude, which
    /// goes by UTF-16 and shortens names from 200 characters on.
    func conversations(of workingFolder: String) -> String? {
        name(of: workingFolder).map { Self.real("\(config)/projects/\($0)") }
    }

    private func name(of workingFolder: String) -> String? {
        let name = String(decoding: workingFolder.utf16.map { unit -> UInt16 in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: unit
            default: 0x2D
            }
        }, as: UTF16.self)
        return name.count < 200 ? name : nil
    }
}

/// How Claude signs in.
enum ClaudeAccount: Sendable, Equatable {
    /// The user's own login, which Claude reads from the Keychain and renews by itself. We never see it.
    case login
    /// Never the user's: a made up key for a stand-in of the API on this Mac, for trying Claude out.
    case trial(key: String, port: UInt16)
}

/// The sandbox around a Claude whose work is all on another machine.
///
/// Claude keeps to the machine because its options and variables take away everything else. This is
/// for when that fails: a bug, a new feature, a command the user is talked into typing. It allows
/// what Claude needs to run, sign in and keep its conversation, and nothing of the user's files.
struct ClaudeEnclosure: Sendable {
    var claude: String
    var home: ClaudeHome
    var account: ClaudeAccount
    /// Has nothing but the approvals in it, and is only there because a program has to be somewhere.
    var workingFolder: String
    /// Where Claude notes what the user does not want to be asked again.
    var approvals: String
    var temporaryFolder: String
    var toolConfiguration: String
    var toolPort: UInt16
    var hook: (program: String, socket: String)?
    var proxyPorts: [ProxyPort] = []
    var certificates: String?
    /// Whether it runs in a terminal, which then has to be named to sandbox-exec.
    var hasTerminal = false

    enum ProxyPort: Hashable, Sendable {
        case here(UInt16), elsewhere(UInt16)
    }

    func allowances() throws(RemoteClaudeError) -> SandboxAllowances {
        guard let conversations = home.conversations(of: workingFolder) else { throw .filesNotWritten("The path \(workingFolder) is too long.") }
        var rules = SandboxAllowances()
        rules.executable = [.literal(claude)]
        rules.readable = [
            .literal("/"), .subpath("/System"), .subpath("/usr/lib"), .subpath("/usr/share"), .subpath("/Library/Apple"),
            .subpath("/private/var/db/timezone"), .literal("/private/etc/localtime"), .literal("/private/etc/hosts"),
            .literal("/private/etc/resolv.conf"), .literal("/private/var/run/resolv.conf"), .literal("/private/etc/passwd"),
            .literal("/private/etc/services"), .subpath("/private/etc/ssl"),
            .literal("/dev/null"), .literal("/dev/random"), .literal("/dev/urandom"),
            // What an organization demands of Claude has to stay in force, and would silently not be.
            .subpath("/Library/Application Support/ClaudeCode"), .subpath("/Library/Managed Preferences"),
            .subpath(workingFolder), .literal(toolConfiguration),
        ]
        rules.writable = [
            .subpath(temporaryFolder), .literal("/dev/null"), .literal("/dev/tty"), .literal("/dev/dtracehelper"),
            // The conversations of this project, and no others.
            .subpath(conversations),
            Self.file(approvals),
        ]
        rules.writable += home.sessionFolders.map { .subpath($0) }
        // Each file, its lock, and the copies that are renamed over it.
        rules.writable += home.files.map(Self.file)
        rules.ownTerminal = hasTerminal
        // Claude asks who the user is.
        rules.services = ["com.apple.system.opendirectoryd.libinfo", "com.apple.system.notification_center", "com.apple.logd"]
        rules.connections = [.local(port: toolPort)]

        switch account {
        case let .trial(_, port):
            rules.connections.append(.local(port: port))
        case .login:
            // DNS, and the servers for the API and the sign-in. A port is all the sandbox can tell.
            rules.connections += [.remote(port: 443), .unixSocket(.literal("/private/var/run/mDNSResponder"))]
            // Claude does not use the Keychain itself but has this tool do it. No shell can start it,
            // and Claude has no tool that could.
            rules.executable.append(.literal("/usr/bin/security"))
            let keychains = home.home + "/Library/Keychains"
            rules.readable += [
                .subpath(keychains), .subpath("/Library/Keychains"), .literal(home.home + "/Library/Preferences/com.apple.security.plist"),
                .literal("/Library/Preferences/com.apple.security.plist"), .subpath("/private/var/db/mds"),
            ]
            // A renewed login has to be written back. Otherwise it is lost and the old one is used up,
            // which signs the user out everywhere.
            rules.writable += [
                .regex("^" + SandboxPath.regexEscaped(keychains) + "/login[.]keychain-db([.]sb-.*)?$"),
                .regex("^" + SandboxPath.regexEscaped(keychains) + "/[.]fl[0-9A-F]+$"),
            ]
            rules.services += ["com.apple.SecurityServer", "com.apple.securityd.xpc", "com.apple.trustd.agent", "com.apple.trustd"]
        }
        if let hook {
            rules.executable.append(.literal(hook.program))
            rules.connections.append(.unixSocket(.literal(hook.socket)))
        }
        for port in proxyPorts {
            switch port {
            case let .here(port): rules.connections.append(.local(port: port))
            case let .elsewhere(port): rules.connections.append(.remote(port: port))
            }
        }
        if let certificates { rules.readable.append(.literal(certificates)) }

        let paths = (rules.readable + rules.writable + rules.executable).compactMap { rule -> String? in
            switch rule {
            case let .subpath(path), let .literal(path): path
            case .regex: nil
            }
        }
        let links = home.links(of: workingFolder)
        rules.visible = SandboxPath.ancestors(of: paths + home.files + links) + (links + ["/etc", "/var", "/tmp"]).map { .literal($0) }
        return rules
    }

    private static func file(_ path: String) -> SandboxPath {
        .regex("^" + SandboxPath.regexEscaped(path) + "([.].*)?$")
    }
}
