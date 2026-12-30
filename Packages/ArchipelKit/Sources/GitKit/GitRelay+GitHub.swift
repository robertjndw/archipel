import Foundation
import RemoteFolderKit

extension GitRelay {
    /// Pull requests of repositories on machines, for `GitStateEnvironment`'s `codeHost`. Nil when `gh`
    /// is not installed on this Mac.
    public func codeHost(searchPATH: String) -> (any CodeHost)? {
        GitHubClient(searchPATH: searchPATH).map { RelayedGitHub(gitHub: $0, relay: self) }
    }

    /// What to pass to `gh --repo` for a folder on a machine (`host/owner/name`), for whatever else runs
    /// `gh`. Only ever an approved address, otherwise throws like `fetch`.
    public func gitHubRepository(for folder: URL) async throws -> String {
        try await gitHubRepositories(in: folder)[0].argument
    }

    /// A repository on GitHub, as `gh --repo` takes it.
    struct GitHubLocation: Equatable {
        var host: String
        var owner: String
        var name: String

        var argument: String { "\(host)/\(owner)/\(name)" }

        /// Nil for a host that is known to be something else, and for a name from `~/.ssh/config`,
        /// of which only ssh knows where it leads. `gh` would send its token to either.
        init?(_ address: GitRelayAddress) {
            guard address.path.count == 2, address.host.contains(".") else { return nil }
            switch Forge(host: address.host) {
            case .gitHub, .other: break
            case .gitLab, .bitbucket, .codeberg: return nil
            }
            // Where GitHub takes ssh on the port for https.
            host = address.host == "ssh.github.com" ? "github.com" : address.host
            owner = address.path[0]
            name = address.path[1]
        }
    }

    struct GitHubBranch {
        /// The branch's name on GitHub.
        var name: GitRelayName
        /// Who owns the repository it is pushed to.
        var owner: String
        var commit: String?
        var isDefault: Bool
        /// Where a pull request can be, the most likely one first.
        var repositories: [GitHubLocation]
    }

    /// Everything `gh` would find out in the folder by itself, using approved addresses only. Nil
    /// for a detached HEAD.
    func gitHubBranch(in folder: URL) async throws -> GitHubBranch? {
        guard let place = RemotePath(folder) else { throw RemoteFolderError() }
        let survey = try await GitRelaySurvey.take(in: place, withStatus: true, withBranches: false)
        guard let branch = survey.branch else { return nil }
        let repositories = try gitHubRepositories(of: survey, on: place.machine)
        // A branch that tracks main is pushed under its own name, and so are its pull requests.
        let plan = try? survey.pushPlan(for: branch)
        let target = plan.flatMap { try? approvedAddress(of: $0.remote, forPush: true, for: survey, on: place.machine) }.flatMap(GitHubLocation.init)
        let name = plan?.destination ?? branch
        let defaultBranch = plan.flatMap { survey.defaultBranches[$0.remote]?.text }
        return GitHubBranch(
            name: name, owner: (target ?? repositories[0]).owner, commit: survey.head,
            isDefault: defaultBranch.map { $0 == name.text } ?? ["main", "master"].contains(name.text), repositories: repositories
        )
    }

    /// In the order in which `gh` looks for the repository that pull requests go to. Never empty.
    func gitHubRepositories(in folder: URL) async throws -> [GitHubLocation] {
        guard let place = RemotePath(folder) else { throw RemoteFolderError() }
        return try gitHubRepositories(of: await GitRelaySurvey.take(in: place, withStatus: false, withBranches: false), on: place.machine)
    }

    private func gitHubRepositories(of survey: GitRelaySurvey, on machine: UUID) throws -> [GitHubLocation] {
        let order = ["upstream", "github", "origin"]
        let remotes = survey.remotes.enumerated().sorted { first, second in
            (order.firstIndex(of: first.element.text) ?? order.count, first.offset) < (order.firstIndex(of: second.element.text) ?? order.count, second.offset)
        }.map(\.element)
        var result: [GitHubLocation] = []
        var refusal: (any Error)?
        for remote in remotes {
            do {
                let repository = GitHubLocation(try approvedAddress(of: remote, forPush: false, for: survey, on: machine))
                if let repository, !result.contains(repository) { result.append(repository) }
            } catch {
                refusal = refusal ?? error
            }
        }
        guard !result.isEmpty else { throw refusal ?? GitRelayError.notOnGitHub }
        return result
    }
}

/// `gh` on this Mac for a repository that is not. It is told the repository and the branch, and runs
/// in the home folder, so it never looks for a repository around it.
struct RelayedGitHub: CodeHost {
    let gitHub: GitHubClient
    let relay: GitRelay

    var kind: CodeHostKind { .gitHub }

    func changeRequest(in folder: URL) async throws -> GitPullRequest? {
        guard let branch = try await relay.gitHubBranch(in: folder) else { return nil }
        // A fork and the repository it comes from.
        for repository in branch.repositories.prefix(2) {
            let found = try await gitHub.pullRequests(ofBranch: branch.name.text, in: repository.argument)
                // Its comments are asked for, and resolved, at the host in its link, which is this
                // server's word. A repository that was renamed has another name there, never another host.
                .filter { $0.request.url.scheme == "https" && $0.request.url.host()?.lowercased() == repository.host && $0.request.url.port == nil }
            if let chosen = Self.request(for: branch, among: found) { return await gitHub.tellingRunsApart(chosen, in: GitHubClient.anywhere) }
        }
        return nil
    }

    /// Picks what `gh pr view` would. Forks have branches of the same name, and those are other
    /// people's. On the default branch only an open one counts.
    static func request(for branch: GitRelay.GitHubBranch, among found: [GitHubParser.Listed]) -> GitHubParser.Listed? {
        let own = found.filter { listed in
            listed.request.headBranch?.utf8.elementsEqual(branch.name.text.utf8) == true
                && listed.headOwner?.caseInsensitiveCompare(branch.owner) == .orderedSame
        }
        if let open = own.filter({ $0.request.state == .open }).max(by: { $0.request.number < $1.request.number }) { return open }
        guard !branch.isDefault else { return nil }
        return own.first { $0.request.headCommit != nil && $0.request.headCommit == branch.commit } ?? own.max { $0.request.number < $1.request.number }
    }

    func failedLog(of check: CICheck, in folder: URL) async throws -> String? {
        guard check.logReference != nil else { return nil }
        let repositories = try await relay.gitHubRepositories(in: folder)
        // Any app can post a check with a link of its choice, so the link only picks among these.
        let named = check.detailsURL.flatMap { url in
            repositories.first { url.host()?.lowercased() == $0.host && url.pathComponents.dropFirst().prefix(2).map { $0.lowercased() } == [$0.owner.lowercased(), $0.name.lowercased()] }
        }
        return try await gitHub.failedLog(of: check, inRepository: (named ?? repositories[0]).argument)
    }

    /// Agents work on the machine, where `gh` has no login.
    func fullLogCommand(for check: CICheck) -> String? { nil }

    func unresolvedReviewThreads(of request: GitPullRequest, in folder: URL) async throws -> [ReviewThread] {
        try await gitHub.unresolvedReviewThreads(of: request, in: GitHubClient.anywhere)
    }

    func resolveReviewThread(_ thread: ReviewThread, of request: GitPullRequest, in folder: URL) async throws {
        try await gitHub.resolveReviewThread(thread, of: request, in: GitHubClient.anywhere)
    }
}
