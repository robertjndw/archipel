import Foundation

public struct GitPullRequest: Equatable, Sendable {
    public var number: Int
    public var url: URL
    public var title: String
    public var state: State
    public var isDraft: Bool
    /// The last commit of the head branch as GitHub has it. For a merged pull request that is the
    /// last commit that went in, which is how a local branch is recognised as merged after a squash
    /// or a rebase, when git itself cannot tell.
    public var headCommit: String?

    public enum State: String, Sendable {
        case open, merged, closed
    }

    public init(number: Int, url: URL, title: String, state: State, isDraft: Bool, headCommit: String? = nil) {
        self.number = number
        self.url = url
        self.title = title
        self.state = state
        self.isDraft = isDraft
        self.headCommit = headCommit
    }
}

public struct GitHubClient: Sendable {
    private let executable: URL
    private let searchPATH: String

    /// nil when `gh` is not installed.
    public init?(searchPATH: String) {
        guard let found = Self.executable(searchPATH: searchPATH) else { return nil }
        self.init(executable: found, searchPATH: searchPATH)
    }

    // The app is launched from Finder with launchd's bare PATH, so the caller's login-shell PATH is
    // searched first and the usual Homebrew locations act as a safety net.
    static let fallbackDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    static func executable(searchPATH: String, fallbackDirectories: [String] = fallbackDirectories) -> URL? {
        (searchPATH.split(separator: ":").map(String.init) + fallbackDirectories)
            .filter { $0.hasPrefix("/") }
            .map { URL(filePath: $0, directoryHint: .isDirectory).appending(path: "gh") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    public init(executable: URL, searchPATH: String) {
        self.executable = executable
        self.searchPATH = searchPATH
    }

    /// The pull request whose head is the current branch of `folder`; nil when there is none.
    public func pullRequest(in folder: URL) async throws -> GitPullRequest? {
        let result = try await run(["pr", "view", "--json", "number,url,title,state,isDraft,headRefOid"], in: folder)
        guard result.status == 0 else {
            // gh has no dedicated exit code for this case, so the message is the only signal.
            if result.stderr.localizedCaseInsensitiveContains("no pull requests found") { return nil }
            throw GitError(command: "gh pr view", output: result)
        }
        return try GitHubParser.pullRequest(Data(result.stdout.utf8))
    }

    /// Whether gh has an account for github.com.
    public func isSignedIn() async -> Bool {
        let result = try? await run(["auth", "status", "--hostname", "github.com"], in: Self.anywhere, lane: .network)
        return result?.status == 0
    }

    /// The protocol gh clones with, as set by `gh auth login` or `gh config set`.
    public func gitProtocol() async -> GitHubProtocol {
        let result = try? await run(["config", "get", "git_protocol", "--host", "github.com"], in: Self.anywhere)
        guard let result, result.status == 0 else { return .https }
        return GitHubProtocol(rawValue: result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .https
    }

    /// The signed-in user's repositories and those of their organizations, most recently updated
    /// first. An organization that cannot be listed is left out rather than failing the rest.
    public func repositories() async throws -> [GitHubRepository] {
        async let own = repositories(of: nil)
        let organizations = await organizations()
        let fromOrganizations = await withTaskGroup(of: [GitHubRepository].self) { group in
            for organization in organizations {
                group.addTask { (try? await repositories(of: organization)) ?? [] }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        return GitHubParser.merged(try await own + fromOrganizations)
    }

    private func repositories(of owner: String?) async throws -> [GitHubRepository] {
        let fields = "nameWithOwner,name,owner,description,isPrivate,isFork,isArchived,updatedAt,url,sshUrl"
        let result = try await run(["repo", "list"] + (owner.map { [$0] } ?? []) + ["--json", fields, "--limit", "200"], in: Self.anywhere, lane: .network)
        guard result.status == 0 else { throw GitError(command: "gh repo list", output: result) }
        return try GitHubParser.repositories(Data(result.stdout.utf8))
    }

    private func organizations() async -> [String] {
        guard let result = try? await run(["org", "list", "--limit", "100"], in: Self.anywhere, lane: .network), result.status == 0 else { return [] }
        return result.stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// For commands about the account rather than a repository, which gh runs from any folder.
    private static var anywhere: URL { FileManager.default.homeDirectoryForCurrentUser }

    func run(_ arguments: [String], in folder: URL, lane: GitProcess.Lane = .lookup) async throws -> GitProcess.Output {
        try await GitProcess.run(executable, arguments, in: folder, environment: [
            // gh shells out to git, which also needs to be findable.
            "PATH": searchPATH,
            "GH_PROMPT_DISABLED": "1",
            "NO_COLOR": "1",
            "GIT_TERMINAL_PROMPT": "0",
        ], lane: lane)
    }
}

public struct GitHubRepository: Identifiable, Equatable, Sendable {
    public var id: String { nameWithOwner }
    public var owner: String
    public var name: String
    public var nameWithOwner: String
    public var description: String?
    public var isPrivate: Bool
    public var isFork: Bool
    public var isArchived: Bool
    public var updatedAt: Date?
    public var url: URL
    public var sshURL: String

    public init(
        owner: String, name: String, nameWithOwner: String, description: String? = nil, isPrivate: Bool = false,
        isFork: Bool = false, isArchived: Bool = false, updatedAt: Date? = nil, url: URL, sshURL: String
    ) {
        self.owner = owner
        self.name = name
        self.nameWithOwner = nameWithOwner
        self.description = description
        self.isPrivate = isPrivate
        self.isFork = isFork
        self.isArchived = isArchived
        self.updatedAt = updatedAt
        self.url = url
        self.sshURL = sshURL
    }
}

enum GitHubParser {
    private struct Payload: Decodable {
        var number: Int
        var url: URL
        var title: String
        var state: String
        var isDraft: Bool
        var headRefOid: String?
    }

    /// Decodes `gh pr view --json number,url,title,state,isDraft,headRefOid`.
    static func pullRequest(_ json: Data) throws -> GitPullRequest {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: json)
        } catch {
            throw GitError(message: String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
        guard let state = GitPullRequest.State(rawValue: payload.state.lowercased()) else {
            throw GitError(message: String(localized: "Unknown pull request state \(payload.state)"))
        }
        return GitPullRequest(
            number: payload.number, url: payload.url, title: payload.title, state: state, isDraft: payload.isDraft, headCommit: payload.headRefOid
        )
    }

    private struct RepositoryPayload: Decodable {
        struct Owner: Decodable { var login: String }
        var nameWithOwner: String
        var name: String
        var owner: Owner
        var description: String?
        var isPrivate: Bool
        var isFork: Bool
        var isArchived: Bool
        var updatedAt: Date?
        var url: URL
        var sshUrl: String
    }

    /// Decodes `gh repo list --json nameWithOwner,name,owner,description,isPrivate,isFork,isArchived,updatedAt,url,sshUrl`.
    static func repositories(_ json: Data) throws -> [GitHubRepository] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payloads: [RepositoryPayload]
        do {
            payloads = try decoder.decode([RepositoryPayload].self, from: json)
        } catch {
            throw GitError(message: String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
        return payloads.map { payload in
            GitHubRepository(
                owner: payload.owner.login, name: payload.name, nameWithOwner: payload.nameWithOwner,
                // gh writes an empty string for a repository without a description.
                description: payload.description?.isEmpty == false ? payload.description : nil,
                isPrivate: payload.isPrivate, isFork: payload.isFork, isArchived: payload.isArchived,
                updatedAt: payload.updatedAt, url: payload.url, sshURL: payload.sshUrl
            )
        }
    }

    /// One entry per repository, which shows up twice when the user owns it and an organization
    /// lists it too, most recently updated first.
    static func merged(_ repositories: [GitHubRepository]) -> [GitHubRepository] {
        var seen = Set<String>()
        let unique = repositories.filter { seen.insert($0.nameWithOwner).inserted }
        return unique.sorted { lhs, rhs in
            switch (lhs.updatedAt, rhs.updatedAt) {
            case let (l?, r?): l > r
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): lhs.nameWithOwner.localizedStandardCompare(rhs.nameWithOwner) == .orderedAscending
            }
        }
    }
}
