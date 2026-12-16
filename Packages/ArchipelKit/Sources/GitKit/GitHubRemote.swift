import Foundation

/// The github.com repository a remote URL points at.
public struct GitHubRemote: Equatable, Sendable {
    public var owner: String
    public var repository: String

    /// Only github.com itself: the clone sheet and the avatar ask its API, which GitHub
    /// Enterprise hosts don't share.
    public init?(_ remote: GitRemote) {
        guard remote.host == "github.com", remote.path.count >= 2 else { return nil }
        owner = remote.path[0]
        repository = remote.path[1]
    }

    public init?(remoteURL: String) {
        guard let remote = GitRemote(remoteURL: remoteURL) else { return nil }
        self.init(remote)
    }

    /// The owner's avatar, which is what github.com itself shows next to the repository.
    public func avatarURL(size: Int) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "github.com"
        components.path = "/\(owner).png"
        components.queryItems = [URLQueryItem(name: "size", value: String(size))]
        return components.url
    }
}
