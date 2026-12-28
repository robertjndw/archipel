import Foundation

/// The host and repository path a remote URL points at, whatever runs on that host. `forge` says
/// which platform that is, as far as the host name gives it away.
public struct GitRemote: Equatable, Sendable {
    /// Lowercased, without user or port.
    public var host: String
    /// Kept only from http and https URLs. In an SSH URL the port belongs to SSH and says nothing
    /// about where the web pages are.
    public var webPort: Int?
    public var isPlainHTTP: Bool
    /// The repository's path, without a trailing `.git`. GitLab nests groups, so this can be longer
    /// than owner and repository.
    public var path: [String]

    /// Understands the URL forms git takes for a network remote: `https://host/a/b.git`,
    /// `ssh://user@host:port/a/b`, `git://host/a/b` and the scp-like `user@host:a/b.git`. Local
    /// paths and `file://` URLs give nil.
    public init?(remoteURL: String) {
        let text = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let authority: Substring
        let pathPart: Substring
        var scheme: String?
        if let separator = text.range(of: "://") {
            scheme = text[..<separator.lowerBound].lowercased()
            guard let scheme, Self.networkSchemes.contains(scheme) else { return nil }
            let rest = text[separator.upperBound...]
            let slash = rest.firstIndex(of: "/") ?? rest.endIndex
            authority = rest[..<slash]
            pathPart = rest[slash...]
        } else {
            // Git reads `a/b:c` as a local path: scp-like only when no slash comes before the colon.
            guard let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") else { return nil }
            authority = text[..<colon]
            pathPart = text[text.index(after: colon)...]
        }

        var hostAndPort = authority
        if let at = hostAndPort.lastIndex(of: "@") { hostAndPort = hostAndPort[hostAndPort.index(after: at)...] }
        var port: Int?
        if scheme != nil, let colon = hostAndPort.lastIndex(of: ":") {
            port = Int(hostAndPort[hostAndPort.index(after: colon)...])
            hostAndPort = hostAndPort[..<colon]
        }
        host = hostAndPort.lowercased()
        isPlainHTTP = scheme == "http"
        webPort = scheme == "http" || scheme == "https" ? port : nil

        var segments = pathPart.split(separator: "/").map(String.init)
        if let last = segments.last, last.hasSuffix(".git") { segments[segments.count - 1] = String(last.dropLast(4)) }
        path = segments.filter { !$0.isEmpty }
        guard !host.isEmpty, !path.isEmpty else { return nil }
    }

    private static let networkSchemes: Set<String> = ["https", "http", "ssh", "git", "git+ssh", "ssh+git"]

    public var forge: Forge { Forge(host: host) }

    /// The repository's page, which every forge serves at its path on the host. Nil for a host
    /// without a dot, which is most likely an alias from `~/.ssh/config` and not a real name, and
    /// for a path too short to name a repository on any forge.
    public var webURL: URL? {
        guard host.contains("."), path.count >= 2 else { return nil }
        var components = URLComponents()
        components.scheme = isPlainHTTP ? "http" : "https"
        components.host = host
        components.port = webPort
        components.path = "/" + path.joined(separator: "/")
        return components.url
    }

    /// The page for opening a pull request from `branch`, the one GitHub itself names after a push. It
    /// picks the base, which for a fork is the repository it came from. Nil without a `webURL`.
    func newPullRequestURL(from branch: String) -> URL? {
        var remote = self
        // Where GitHub takes ssh on the port for https, and the usual name in `~/.ssh/config` for a second
        // account, such as `github.com-work`.
        if remote.host == "ssh.github.com" || remote.host.hasPrefix("github.com-") { remote.host = "github.com" }
        guard let page = remote.webURL, var components = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }
        components.path += "/pull/new/" + branch
        return components.url
    }
}

/// The platform hosting a remote. The place to teach the app another one: what differs between
/// them (names, and later URLs of pull requests and the like) belongs here.
public enum Forge: Equatable, Sendable {
    case gitHub
    case gitLab
    case bitbucket
    case codeberg
    /// A host none of the above is known to run on.
    case other

    /// Public instances by name, self-hosted ones by the convention of naming the host after them
    /// (`gitlab.company.com`, `github.company.com` for GitHub Enterprise).
    public init(host: String) {
        let host = host.lowercased()
        switch host {
        case "github.com": self = .gitHub
        case "gitlab.com": self = .gitLab
        case "bitbucket.org": self = .bitbucket
        case "codeberg.org": self = .codeberg
        case _ where host.hasPrefix("github."): self = .gitHub
        case _ where host.hasPrefix("gitlab."): self = .gitLab
        default: self = .other
        }
    }

    /// The product name, which is never translated. Nil for an unknown host.
    public var name: String? {
        switch self {
        case .gitHub: "GitHub"
        case .gitLab: "GitLab"
        case .bitbucket: "Bitbucket"
        case .codeberg: "Codeberg"
        case .other: nil
        }
    }
}
