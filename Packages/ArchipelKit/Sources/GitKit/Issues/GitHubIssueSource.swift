import Foundation
import RemoteFolderKit

/// Issues through `gh`, for github.com and any GitHub Enterprise host gh is signed in to. gh picks
/// the repository from the folder's remotes the same way it does for pull requests.
public struct GitHubIssueSource: IssueSource {
    private let searchPATH: @Sendable () async -> String
    private let executable: URL?
    private let fallbackDirectories: [String]

    /// gh is looked up on every request rather than here, so installing it while the app runs is
    /// enough, and a missing gh is reported as `toolMissing` by the request that needed it.
    public init(searchPATH: @escaping @Sendable () async -> String) {
        self.init(searchPATH: searchPATH, fallbackDirectories: GitHubClient.fallbackDirectories)
    }

    /// Runs `executable` instead of looking for gh.
    public init(executable: URL, searchPATH: String) {
        self.searchPATH = { searchPATH }
        self.executable = executable
        self.fallbackDirectories = []
    }

    /// Lets tests leave out the Homebrew folders, where a real gh is likely installed.
    init(searchPATH: @escaping @Sendable () async -> String, fallbackDirectories: [String]) {
        self.searchPATH = searchPATH
        self.executable = nil
        self.fallbackDirectories = fallbackDirectories
    }

    public var platformName: String { "GitHub" }

    public func issues(in folder: URL) async throws -> [Issue] {
        let result = try await run(
            // The search qualifier sorts by last update; plain `issue list` sorts by creation.
            ["issue", "list", "--state", "open", "--limit", "100", "--search", "sort:updated-desc", "--json", "number,title,url,updatedAt"],
            in: folder
        )
        guard result.status == 0 else { throw GitHubIssueParser.error(from: result, issueLabel: nil) }
        return try GitHubIssueParser.issues(Data(result.stdout.utf8))
    }

    public func issue(_ id: Issue.ID, in folder: URL) async throws -> Issue {
        // Anything but a plain number would reach gh as an option or a branch-like argument.
        guard let number = GitHubIssueParser.number(id) else {
            throw IssueSourceError.failed(String(localized: "\(id) isn't a GitHub issue number."))
        }
        let result = try await run(["issue", "view", String(number), "--json", "number,title,url,updatedAt,body"], in: folder)
        guard result.status == 0 else { throw GitHubIssueParser.error(from: result, issueLabel: "#\(number)") }
        return try GitHubIssueParser.issue(Data(result.stdout.utf8))
    }

    public func issueID(fromTyped text: String, origin: String?) -> Issue.ID? {
        GitHubIssueParser.issueID(fromTyped: text, origin: origin)
    }

    public func readMoreCommand(for id: Issue.ID) -> String? {
        GitHubIssueParser.number(id).map { "gh issue view \($0)" }
    }

    private func run(_ arguments: [String], in folder: URL) async throws -> GitProcess.Output {
        let searchPATH = await searchPATH()
        guard let executable = executable ?? GitHubClient.executable(searchPATH: searchPATH, fallbackDirectories: fallbackDirectories) else {
            throw IssueSourceError.toolMissing(help: String(localized: "Install the GitHub command line tool to see issues here, for example with “brew install gh”."))
        }
        do {
            let client = GitHubClient(executable: executable, searchPATH: searchPATH)
            if folder.isRemote {
                guard let relay = GitClient.relay else { throw RemoteFolderError() }
                return try await client.run(arguments + ["--repo", relay.gitHubRepository(for: folder)], in: GitHubClient.anywhere, lane: .network)
            }
            return try await client.run(arguments, in: folder, lane: .network)
        } catch let error as CancellationError {
            throw error
        } catch GitRelayError.addressNotApproved(let approval) {
            throw IssueSourceError.addressNotApproved(approval)
        } catch {
            throw IssueSourceError.failed(error.localizedDescription)
        }
    }
}

/// The parts of the adapter that need no gh, so tests can feed them recorded output.
enum GitHubIssueParser {
    private struct Payload: Decodable {
        var number: Int
        var title: String
        var url: URL
        var updatedAt: Date?
        var body: String?
    }

    /// Decodes `gh issue list --json number,title,url,updatedAt`, most recently updated first.
    static func issues(_ json: Data) throws -> [Issue] {
        let payloads = try decode([Payload].self, from: json)
        return payloads
            // A search can match pull requests too, should gh ever stop excluding them.
            .filter { !isPullRequest($0.url) }
            .map(issue(from:))
            .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    /// Decodes `gh issue view N --json number,title,url,updatedAt,body`.
    static func issue(_ json: Data) throws -> Issue {
        let payload = try decode(Payload.self, from: json)
        // gh answers for a pull request with the same number as if it were an issue.
        guard !isPullRequest(payload.url) else {
            throw IssueSourceError.failed(String(localized: "#\(payload.number) is a pull request, not an issue."))
        }
        return issue(from: payload)
    }

    private static func issue(from payload: Payload) -> Issue {
        Issue(
            id: String(payload.number), label: "#\(payload.number)", title: payload.title, url: payload.url,
            updatedAt: payload.updatedAt, body: payload.body
        )
    }

    private static func decode<T: Decodable>(_ type: T.Type, from json: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: json)
        } catch {
            throw IssueSourceError.failed(String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
    }

    private static func isPullRequest(_ url: URL) -> Bool {
        url.pathComponents.dropFirst(3).first == "pull"
    }

    /// The issue number in an id, which must be all digits.
    static func number(_ id: Issue.ID) -> Int? {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(id), number > 0 else { return nil }
        return number
    }

    /// Translates a failed gh run. gh has no exit codes for these cases apart from 4 for missing
    /// authentication, so its messages, checked against gh 2.107, are the signal.
    static func error(from output: GitProcess.Output, issueLabel: String?) -> IssueSourceError {
        let message = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        func says(_ text: String) -> Bool { message.localizedCaseInsensitiveContains(text) }

        // Before the sign-in check: this message also suggests `gh auth login`.
        if says("none of the git remotes configured for this repository point to a known GitHub host") {
            return .unsupportedRepository(help: String(localized: "This repository isn't on GitHub. For GitHub Enterprise, sign in to its host with “gh auth login” in Terminal."))
        }
        if says("no git remotes found") {
            return .unsupportedRepository(help: String(localized: "This repository has no remote, so it has no GitHub issues."))
        }
        if says("not a git repository") {
            return .unsupportedRepository(help: String(localized: "This folder isn't a git repository."))
        }
        if says("repository has disabled issues") {
            return .unsupportedRepository(help: String(localized: "Issues are turned off for this repository on GitHub."))
        }
        // Exit code 4 and "To get started with GitHub CLI" mean no account at all; a 401 means
        // the stored token was revoked or expired.
        if output.status == 4 || says("To get started with GitHub CLI") || (says("HTTP 401") && says("gh auth login")) {
            return .signedOut(help: String(localized: "Sign in to GitHub to see issues by running “gh auth login” in Terminal."))
        }
        if says("Could not resolve to an issue or pull request") {
            if let issueLabel {
                return .failed(String(localized: "Issue \(issueLabel) doesn't exist in this repository."))
            }
            return .failed(String(localized: "The issue doesn't exist in this repository."))
        }
        if message.isEmpty {
            return .failed(String(localized: "gh failed with exit code \(output.status)."))
        }
        return .failed(message)
    }

    // MARK: Typed references

    /// `#42`, or a link to an issue of the origin's own repository. A bare number gives nil,
    /// since it can just as well start a branch name.
    static func issueID(fromTyped text: String, origin: String?) -> Issue.ID? {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if typed.hasPrefix("#") {
            return number(String(typed.dropFirst())).map(String.init)
        }
        guard let origin, let repository = RemoteRepository(remoteURL: origin), let link = IssueLink(typed) else { return nil }
        guard link.host == repository.host,
              link.owner.lowercased() == repository.owner.lowercased(),
              link.repository.lowercased() == repository.repository.lowercased()
        else { return nil }
        return String(link.number)
    }

    /// `https://host/owner/repo/issues/42`, with or without a trailing slash, query or fragment.
    private struct IssueLink {
        var host: String
        var owner: String
        var repository: String
        var number: Int

        init?(_ text: String) {
            guard let components = URLComponents(string: text),
                  let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
                  let host = components.host, !host.isEmpty
            else { return nil }
            let parts = components.path.split(separator: "/").map(String.init)
            guard parts.count == 4, parts[2] == "issues", let number = GitHubIssueParser.number(parts[3]) else { return nil }
            self.host = RemoteRepository.normalized(host: host)
            self.owner = parts[0]
            self.repository = parts[1]
            self.number = number
        }
    }

    /// The host and repository of a remote URL on any host. `GitHubRemote` only accepts
    /// github.com, which would leave GitHub Enterprise links unrecognised.
    struct RemoteRepository: Equatable {
        var host: String
        var owner: String
        var repository: String

        /// `https://host/o/r.git`, `ssh://git@host:22/o/r` and the scp form `git@host:o/r.git`.
        init?(remoteURL: String) {
            let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let host: String
            let path: String
            if trimmed.contains("://") {
                guard let components = URLComponents(string: trimmed), let found = components.host else { return nil }
                host = found
                path = components.path
            } else {
                guard let colon = trimmed.firstIndex(of: ":") else { return nil }
                let authority = trimmed[..<colon]
                host = String(authority.split(separator: "@").last ?? authority)
                path = String(trimmed[trimmed.index(after: colon)...])
            }
            let parts = path.split(separator: "/").map(String.init)
            guard !host.isEmpty, parts.count == 2 else { return nil }
            let name = parts[1].hasSuffix(".git") ? String(parts[1].dropLast(4)) : parts[1]
            guard !parts[0].isEmpty, !name.isEmpty else { return nil }
            self.host = Self.normalized(host: host)
            self.owner = parts[0]
            self.repository = name
        }

        /// The web host for a remote host: GitHub serves ssh on port 443 as ssh.github.com, and
        /// links are sometimes copied with www.
        static func normalized(host: String) -> String {
            var host = host.lowercased()
            if host.hasPrefix("www.") { host.removeFirst(4) }
            if host == "ssh.github.com" { host = "github.com" }
            return host
        }
    }
}
