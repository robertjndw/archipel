import Foundation

/// How `gh` is set up to talk to GitHub, which decides the URL a GitHub repository is cloned from.
public enum GitHubProtocol: String, Sendable {
    case https, ssh
}

/// A repository to clone, read from what someone typed or picked.
public struct CloneSource: Equatable, Sendable {
    /// What `git clone` receives.
    public var url: String
    /// The name of the folder the clone goes into unless the user picks another.
    public var folderName: String
    /// Set when the source is on github.com.
    public var gitHub: GitHubRemote?

    /// Accepts the URL forms git understands (https, http, git, ssh, file and scp-like
    /// `user@host:path`), absolute paths to an existing folder, `owner/repo` shorthand for
    /// github.com, and github.com page URLs such as `.../tree/main/x` or `.../pull/3`, which are
    /// what a browser's address bar gives. Nil for anything else.
    ///
    /// `gitHubProtocol` only applies to the shorthand: a URL that was typed out is cloned as typed.
    public init?(typed: String, gitHubProtocol: GitHubProtocol = .https) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        let source: CloneSource? = if text.hasPrefix("/") || text == "~" || text.hasPrefix("~/") {
            Self.local(path: (text as NSString).expandingTildeInPath)
        } else if text.contains("://") {
            Self.remote(urlString: text)
        } else if text.lowercased().hasPrefix("github.com/") {
            Self.remote(urlString: "https://" + text)
        } else if let shorthand = Self.shorthand(text) {
            Self.gitHub(owner: shorthand.owner, repository: shorthand.repository, protocol: gitHubProtocol)
        } else {
            Self.scpLike(text)
        }
        guard let source else { return nil }
        self = source
    }

    public init(repository: GitHubRepository, gitHubProtocol: GitHubProtocol) {
        url = switch gitHubProtocol {
        case .https: repository.url.absoluteString + ".git"
        case .ssh: repository.sshURL
        }
        folderName = repository.name
        gitHub = GitHubRemote(remoteURL: url)
    }

    private init(url: String, folderName: String, gitHub: GitHubRemote?) {
        self.url = url
        self.folderName = folderName
        self.gitHub = gitHub
    }

    private static func local(path localPath: String) -> CloneSource? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: localPath, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        // Not standardizingPath, which also turns /private/var into /var.
        var path = localPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard let folderName = folderName(fromPath: path) else { return nil }
        return CloneSource(url: path, folderName: folderName, gitHub: nil)
    }

    private static func remote(urlString: String) -> CloneSource? {
        guard !urlString.contains(where: \.isWhitespace), let components = URLComponents(string: urlString) else { return nil }
        switch components.scheme?.lowercased() {
        case "file":
            guard var source = local(path: components.path) else { return nil }
            source.url = urlString
            return source
        case "https", "http", "git", "ssh":
            guard let host = components.host?.lowercased(), !host.isEmpty else { return nil }
            if host == "github.com" || host == "www.github.com" {
                let segments = components.path.split(separator: "/")
                guard segments.count >= 2 else { return nil }
                let repository = segments[1].hasSuffix(".git") ? segments[1].dropLast(4) : segments[1]
                // Copied from the address bar, the URL can point at a file, a branch or a pull
                // request, none of which git can clone. ssh:// and git:// are remotes, never
                // pages, and stay as typed.
                if components.scheme?.lowercased().hasPrefix("http") == true {
                    return gitHub(owner: String(segments[0]), repository: String(repository), protocol: .https)
                }
            }
            guard let folderName = folderName(fromPath: components.path) else { return nil }
            return CloneSource(url: urlString, folderName: folderName, gitHub: GitHubRemote(remoteURL: urlString))
        default:
            return nil
        }
    }

    private static func scpLike(_ text: String) -> CloneSource? {
        // git takes `host:path` without a user too, but that reads like too many other things
        // (a typo, a Windows path, a URL without its scheme) to guess at.
        guard !text.contains(where: \.isWhitespace),
              let at = text.firstIndex(of: "@"),
              let colon = text[at...].firstIndex(of: ":")
        else { return nil }
        let user = text[..<at]
        let host = text[text.index(after: at)..<colon]
        let path = text[text.index(after: colon)...]
        guard !user.isEmpty, !host.isEmpty, !path.isEmpty, !user.contains("/"), !host.contains("/") else { return nil }
        guard let folderName = folderName(fromPath: String(path)) else { return nil }
        return CloneSource(url: text, folderName: folderName, gitHub: GitHubRemote(remoteURL: text))
    }

    private static func gitHub(owner: String, repository: String, protocol gitHubProtocol: GitHubProtocol) -> CloneSource? {
        guard isGitHubName(owner, allowingDots: false), isGitHubName(repository, allowingDots: true) else { return nil }
        let url = switch gitHubProtocol {
        case .https: "https://github.com/\(owner)/\(repository).git"
        case .ssh: "git@github.com:\(owner)/\(repository).git"
        }
        return CloneSource(url: url, folderName: repository, gitHub: GitHubRemote(remoteURL: url))
    }

    private static func shorthand(_ text: String) -> (owner: String, repository: String)? {
        let segments = text.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count == 2 else { return nil }
        let repository = segments[1].hasSuffix(".git") ? segments[1].dropLast(4) : segments[1]
        guard isGitHubName(String(segments[0]), allowingDots: false), isGitHubName(String(repository), allowingDots: true) else { return nil }
        return (String(segments[0]), String(repository))
    }

    /// Owners are letters, digits and hyphens; repository names may also hold dots and underscores,
    /// but GitHub refuses `.` and `..`.
    private static func isGitHubName(_ name: String, allowingDots: Bool) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        return name.unicodeScalars.allSatisfy { scalar in
            guard scalar.isASCII else { return false }
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" { return true }
            return allowingDots && (scalar == "." || scalar == "_")
        }
    }

    /// What `git clone` would call the folder: the last path component without `.git`.
    private static func folderName(fromPath path: String) -> String? {
        guard var name = path.split(separator: "/").last.map(String.init) else { return nil }
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        return name
    }
}
