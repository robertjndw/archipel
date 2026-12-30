import Foundation
import Synchronization

public struct GitHubClient: CodeHost {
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

    public var kind: CodeHostKind { .gitHub }

    /// The pull request whose head is the current branch of `folder`; nil when there is none. gh
    /// resolves the host from the remote itself, so GitHub Enterprise works without anything here.
    public func changeRequest(in folder: URL) async throws -> GitPullRequest? {
        let result = try await run(["pr", "view", "--json", GitHubParser.pullRequestFields], in: folder)
        guard result.status == 0 else {
            // gh has no dedicated exit code for this case, so the message is the only signal.
            if result.stderr.localizedCaseInsensitiveContains("no pull requests found") { return nil }
            throw CodeHostProblem(result)
        }
        return await tellingRunsApart(try GitHubParser.listed(Data(result.stdout.utf8)), in: folder)
    }

    /// The events of workflow runs by their page. A run never changes what set it off, so each is asked
    /// about once.
    private static let runEvents = Mutex<[URL: String]>([:])

    /// The pull request with every check that counts by itself.
    ///
    /// A workflow set off by both a push and the pull request has each job twice, and GitHub holds a
    /// failure of either against it. The rollup gives them the same name, like it does a job and its
    /// re-run, so only then the runs are looked at. Without an answer the later one stands for both.
    func tellingRunsApart(_ listed: GitHubParser.Listed, in folder: URL) async -> GitPullRequest {
        let runs = GitHubParser.ambiguousRuns(listed.reported)
        guard !runs.isEmpty else { return listed.request }
        var events = Self.runEvents.withLock { known in known.filter { runs.contains($0.key) } }
        if events.count < runs.count, let commit = listed.request.headCommit, let address = GitHubParser.pullRequestAddress(listed.request.url) {
            let result = try? await run([
                "api", "--hostname", address.host, "repos/\(address.owner)/\(address.name)/actions/runs?head_sha=\(commit)&per_page=100",
                "--jq", #".workflow_runs[] | "\(.html_url) \(.event)""#,
            ], in: folder)
            if let result, result.status == 0 {
                events = GitHubParser.runEvents(result.stdout)
                // Empty for a run missing from the answer, so that it isn't asked about again.
                Self.runEvents.withLock { known in for run in runs { known[run] = events[run] ?? "" } }
            }
        }
        var request = listed.request
        request.checks = GitHubParser.deduplicated(listed.reported, events: events)
        return request
    }

    /// The pull requests from a branch of this name to `repository` (`host/owner/name`), whoever's
    /// repository the branch is in. For when no folder here tells gh which one it is about.
    ///
    /// Not `gh pr view <branch>`, which takes a branch named 12 for the number of a pull request.
    func pullRequests(ofBranch branch: String, in repository: String) async throws -> [GitHubParser.Listed] {
        let result = try await run([
            "pr", "list", "--repo=\(repository)", "--head=\(branch)", "--state=all", "--limit=20",
            "--json", GitHubParser.pullRequestFields + ",headRepositoryOwner",
        ], in: Self.anywhere)
        guard result.status == 0 else { throw CodeHostProblem(result) }
        return try GitHubParser.pullRequests(Data(result.stdout.utf8))
    }

    public func failedLog(of check: CICheck, in folder: URL) async throws -> String? {
        try await failedLog(of: check, in: folder, repository: [])
    }

    func failedLog(of check: CICheck, inRepository repository: String) async throws -> String? {
        try await failedLog(of: check, in: Self.anywhere, repository: ["--repo=\(repository)"])
    }

    private func failedLog(of check: CICheck, in folder: URL, repository: [String]) async throws -> String? {
        guard let job = check.logReference else { return nil }
        let result = try await run(["run", "view", "--job", job, "--log-failed"] + repository, in: folder, lane: .network)
        guard result.status == 0 else { throw GitError(command: "gh run view --log-failed", output: result) }
        return GitHubParser.cleanedLog(result.stdout)
    }

    public func fullLogCommand(for check: CICheck) -> String? {
        // The job id is all digits (see `GitHubParser.jobID(from:)`), so it needs no shell quoting.
        check.logReference.map { "gh run view --job \($0) --log-failed" }
    }

    public func unresolvedReviewThreads(of request: GitPullRequest, in folder: URL) async throws -> [ReviewThread] {
        guard let address = GitHubParser.pullRequestAddress(request.url) else {
            throw GitError(message: String(localized: "Not a GitHub pull request address: \(request.url.absoluteString)"))
        }
        var threads: [ReviewThread] = []
        var cursor: String?
        // Far more than anyone leaves open. The limit is for an answer that never says it is the last.
        for _ in 0..<20 {
            let result = try await run([
                // `gh api` talks to github.com unless told otherwise, even inside a GitHub Enterprise clone.
                "api", "graphql", "--hostname", address.host,
                "-f", "query=\(GitHubParser.reviewThreadsQuery)",
                // -f keeps owner and name strings even when they look like numbers; -F makes the number an Int.
                "-f", "owner=\(address.owner)", "-f", "name=\(address.name)", "-F", "number=\(request.number)",
            ] + (cursor.map { ["-f", "after=\($0)"] } ?? []), in: folder, lane: .network)
            guard result.status == 0 else { throw GitError(command: "gh api graphql", output: result) }
            let page = try GitHubParser.unresolvedReviewThreads(Data(result.stdout.utf8))
            threads += page.threads
            guard let next = page.next, next != cursor else { break }
            cursor = next
        }
        return threads
    }

    public func resolveReviewThread(_ thread: ReviewThread, of request: GitPullRequest, in folder: URL) async throws {
        let arguments = try GitHubParser.resolveThreadArguments(thread, of: request)
        let result = try await run(arguments, in: folder, lane: .network)
        guard result.status == 0 else { throw GitError(command: "gh api graphql", output: result) }
        try GitHubParser.confirmResolved(Data(result.stdout.utf8))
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
    static var anywhere: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Lookups run unattended, a few at a time for all worktrees. One that never ends would keep its
    /// slot, and its worktree from ever asking again.
    static let lookupTimeout = Duration.seconds(30)

    func run(
        _ arguments: [String], in folder: URL, lane: GitProcess.Lane = .lookup, lookupTimeout: Duration = lookupTimeout
    ) async throws -> GitProcess.Output {
        do {
            return try await GitProcess.run(executable, arguments, in: folder, environment: [
                // gh shells out to git, which also needs to be findable.
                "PATH": searchPATH,
                "GH_PROMPT_DISABLED": "1",
                "NO_COLOR": "1",
                "GIT_TERMINAL_PROMPT": "0",
            ], lane: lane, timeout: lane == .lookup ? lookupTimeout : nil)
        } catch is GitProcess.TimedOut {
            throw GitError(message: String(localized: "GitHub didn't answer within \(Int(lookupTimeout.components.seconds)) seconds."))
        }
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
    static let pullRequestFields = "number,url,title,state,isDraft,headRefOid,headRefName,baseRefName,mergeable,reviewDecision,statusCheckRollup"

    private struct Payload: Decodable {
        var number: Int
        var url: URL
        var title: String
        var state: String
        var isDraft: Bool
        var headRefOid: String?
        var headRefName: String?
        var baseRefName: String?
        var mergeable: String?
        var reviewDecision: String?
        var statusCheckRollup: [RollupEntry]

        private enum CodingKeys: String, CodingKey {
            case number, url, title, state, isDraft, headRefOid, headRefName, baseRefName, mergeable, reviewDecision, statusCheckRollup
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            number = try container.decode(Int.self, forKey: .number)
            url = try container.decode(URL.self, forKey: .url)
            title = try container.decode(String.self, forKey: .title)
            state = try container.decode(String.self, forKey: .state)
            isDraft = try container.decode(Bool.self, forKey: .isDraft)
            headRefOid = try container.decodeIfPresent(String.self, forKey: .headRefOid)
            // Only shown, never acted on, so a branch name gh writes differently is not worth failing for.
            headRefName = (try? container.decodeIfPresent(String.self, forKey: .headRefName)).flatMap { $0.isEmpty ? nil : $0 }
            baseRefName = (try? container.decodeIfPresent(String.self, forKey: .baseRefName)).flatMap { $0.isEmpty ? nil : $0 }
            mergeable = (try? container.decodeIfPresent(String.self, forKey: .mergeable)) ?? nil
            reviewDecision = (try? container.decodeIfPresent(String.self, forKey: .reviewDecision)) ?? nil
            // A rollup gh changed the shape of must not take the pull request badge down with it.
            statusCheckRollup = (try? container.decodeIfPresent([RollupEntry].self, forKey: .statusCheckRollup)) ?? []
        }
    }

    /// One entry of `statusCheckRollup`. Never fails to decode: an entry it cannot read becomes a nil
    /// `check` and is dropped, rather than failing the array and with it every other check.
    private struct RollupEntry: Decodable {
        var check: CICheck?

        private enum CodingKeys: String, CodingKey {
            case typename = "__typename"
            case name, status, conclusion, detailsUrl, workflowName, context, state, targetUrl, startedAt, completedAt
        }

        init(from decoder: any Decoder) {
            guard let container = try? decoder.container(keyedBy: CodingKeys.self) else { return }
            func string(_ key: CodingKeys) -> String? {
                (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil
            }
            switch string(.typename) {
            case "CheckRun":
                guard let name = string(.name), !name.isEmpty else { return }
                let detailsURL = string(.detailsUrl).flatMap(URL.init(string:))
                let workflow = string(.workflowName).flatMap { $0.isEmpty ? nil : $0 }
                check = CICheck(
                    name: name, workflow: workflow,
                    status: GitHubParser.checkRunStatus(status: string(.status), conclusion: string(.conclusion)),
                    detailsURL: detailsURL, logReference: detailsURL.flatMap(GitHubParser.jobID(from:)),
                    startedAt: string(.startedAt).flatMap(GitHubParser.checkDate), completedAt: string(.completedAt).flatMap(GitHubParser.checkDate)
                )
            case "StatusContext":
                guard let name = string(.context), !name.isEmpty else { return }
                // A commit status comes from a service outside GitHub Actions, whose log gh cannot fetch.
                check = CICheck(
                    name: name, status: GitHubParser.statusContextStatus(string(.state)),
                    detailsURL: string(.targetUrl).flatMap(URL.init(string:))
                )
            default:
                return
            }
        }
    }

    /// Decodes `gh pr view --json` with `pullRequestFields`.
    static func pullRequest(_ json: Data) throws -> GitPullRequest { try listed(json).request }

    static func listed(_ json: Data) throws -> Listed {
        let payload: Payload
        do {
            payload = try JSONDecoder().decode(Payload.self, from: json)
        } catch {
            throw GitError(message: String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
        return try listed(payload)
    }

    /// A pull request and the owner of the repository its branch is in, who is unknown once that
    /// repository was deleted.
    struct Listed {
        var request: GitPullRequest
        var headOwner: String?
        /// The checks as GitHub listed them, before `deduplicated`.
        var reported: [CICheck]
    }

    /// Decodes `gh pr list --json` with `pullRequestFields` and `headRepositoryOwner`.
    static func pullRequests(_ json: Data) throws -> [Listed] {
        struct Entry: Decodable {
            struct Owner: Decodable { var login: String? }
            var payload: Payload
            var headRepositoryOwner: Owner?

            private enum CodingKeys: String, CodingKey { case headRepositoryOwner }

            init(from decoder: any Decoder) throws {
                payload = try Payload(from: decoder)
                headRepositoryOwner = (try? decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Owner.self, forKey: .headRepositoryOwner)) ?? nil
            }
        }
        let entries: [Entry]
        do {
            entries = try JSONDecoder().decode([Entry].self, from: json)
        } catch {
            throw GitError(message: String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
        return try entries.map { try listed($0.payload, headOwner: $0.headRepositoryOwner?.login) }
    }

    private static func listed(_ payload: Payload, headOwner: String? = nil) throws -> Listed {
        guard let state = GitPullRequest.State(rawValue: payload.state.lowercased()) else {
            throw GitError(message: String(localized: "Unknown pull request state \(payload.state)"))
        }
        let reported = payload.statusCheckRollup.compactMap(\.check)
        let request = GitPullRequest(
            number: payload.number, url: payload.url, title: payload.title, state: state, isDraft: payload.isDraft,
            headCommit: payload.headRefOid, headBranch: payload.headRefName, baseBranch: payload.baseRefName,
            host: .gitHub, checks: deduplicated(reported),
            mergeability: mergeability(payload.mergeable), reviewDecision: reviewDecision(payload.reviewDecision)
        )
        return Listed(request: request, headOwner: headOwner, reported: reported)
    }

    /// gh writes an empty string where no review is asked for.
    static func reviewDecision(_ decision: String?) -> GitPullRequest.ReviewDecision? {
        switch decision {
        case "APPROVED": .approved
        case "CHANGES_REQUESTED": .changesRequested
        case "REVIEW_REQUIRED": .reviewRequired
        default: nil
        }
    }

    /// GitHub's `MergeableState`. Anything else, including a value added later, is not known.
    static func mergeability(_ mergeable: String?) -> GitPullRequest.Mergeability {
        switch mergeable {
        case "MERGEABLE": .mergeable
        case "CONFLICTING": .conflicting
        default: .unknown
        }
    }

    /// gh writes Go's zero time (year 1) when a run hasn't started or finished yet.
    static func checkDate(_ string: String) -> Date? {
        guard let date = try? Date(string, strategy: .iso8601), date.timeIntervalSince1970 > 0 else { return nil }
        return date
    }

    private struct CheckKey: Hashable {
        var workflow: String?, name: String, event: String?

        init(_ check: CICheck, event: String? = nil) {
            workflow = check.workflow
            name = check.name
            self.event = event
        }
    }

    /// The rollup has the latest run of each check suite, but a check can still show up twice, for
    /// example when a workflow was re-run under the same name. The later entry is the newer one.
    ///
    /// Unless `events`, by the page of the run, tells that they ran for different reasons.
    static func deduplicated(_ checks: [CICheck], events: [URL: String] = [:]) -> [CICheck] {
        func event(_ check: CICheck) -> String? {
            check.detailsURL.flatMap(runPage(of:)).flatMap { events[$0] }.flatMap { $0.isEmpty ? nil : $0 }
        }
        var seen = Set<CheckKey>()
        let kept = Array(checks.reversed().filter { seen.insert(CheckKey($0, event: event($0))).inserted }.reversed())
        let names = Dictionary(grouping: kept) { CheckKey($0) }
        return kept.map { check in
            guard names[CheckKey(check)].map({ $0.count > 1 }) == true else { return check }
            var check = check
            check.event = event(check)
            return check
        }
    }

    /// The runs whose jobs the rollup lists under the same name as those of another run.
    static func ambiguousRuns(_ checks: [CICheck]) -> Set<URL> {
        var runs: [CheckKey: Set<URL>] = [:]
        for check in checks {
            if let run = check.detailsURL.flatMap(runPage(of:)) { runs[CheckKey(check), default: []].insert(run) }
        }
        return runs.values.filter { $0.count > 1 }.reduce(into: []) { $0.formUnion($1) }
    }

    /// `https://github.com/<owner>/<repo>/actions/runs/<run>` for the page of one of its jobs.
    static func runPage(of url: URL) -> URL? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let host = url.host(), parts.count >= 5, parts[2] == "actions", parts[3] == "runs", !parts[4].isEmpty,
              parts[4].allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return URL(string: "https://\(host)/" + parts.prefix(5).joined(separator: "/"))
    }

    /// Lines of a run's page and its event.
    static func runEvents(_ output: String) -> [URL: String] {
        var events: [URL: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ")
            if parts.count == 2, let page = URL(string: String(parts[0])).flatMap(runPage(of:)) { events[page] = String(parts[1]) }
        }
        return events
    }

    static func checkRunStatus(status: String?, conclusion: String?) -> CICheck.Status {
        if let status, status.uppercased() != "COMPLETED" { return .pending }
        switch conclusion?.uppercased() ?? "" {
        case "": return .pending
        case "FAILURE", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED", "CANCELLED": return .failed
        case "SKIPPED": return .skipped
        // SUCCESS and NEUTRAL, and anything GitHub adds later: a finished check with a conclusion we
        // do not know is far more likely harmless than a failure, and calling it one would send an
        // agent off to fix nothing.
        default: return .passed
        }
    }

    static func statusContextStatus(_ state: String?) -> CICheck.Status {
        switch state?.uppercased() {
        case "SUCCESS": .passed
        case "ERROR", "FAILURE": .failed
        // PENDING and EXPECTED, and a missing state, which has not reported a result either.
        default: .pending
        }
    }

    /// The job id in an Actions job page, `https://github.com/<owner>/<repo>/actions/runs/<run>/job/<job>`.
    /// The host is not checked, so GitHub Enterprise addresses work too.
    static func jobID(from url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count >= 7, parts[2] == "actions", parts[3] == "runs", parts[5] == "job" else { return nil }
        let job = parts[6]
        guard !job.isEmpty, job.allSatisfy(\.isASCII), job.allSatisfy(\.isNumber) else { return nil }
        return job
    }

    /// Strips what `gh run view --log-failed` puts before every line, `<job>\t<step>\t<timestamp> `,
    /// leaving the job's own output. A line in another shape is kept as it is.
    static func cleanedLog(_ log: String) -> String {
        // \r\n is a single character to Swift, so splitting on \n alone would leave Windows runner logs whole.
        log.replacing("\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).compactMap { line -> Substring? in
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { return line }
            var text = fields[2]
            // Actions logs often start with a byte order mark, which ends up right before the timestamp.
            if text.first == "\u{FEFF}" { text = text.dropFirst() }
            if let match = text.prefixMatch(of: timestamp) { text = text[match.range.upperBound...] }
            // Fold markers for the web log view; to the agent they are lines of budget spent on nothing.
            if text.hasPrefix("##[endgroup]") { return nil }
            if text.hasPrefix("##[group]") { text = text.dropFirst("##[group]".count) }
            return text
        }.joined(separator: "\n")
    }

    nonisolated(unsafe) private static let timestamp = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z ?/

    struct PullRequestAddress: Equatable {
        var host: String
        var owner: String
        var name: String
    }

    /// Where a pull request lives, from its page `https://<host>/<owner>/<repo>/pull/<number>`.
    static func pullRequestAddress(_ url: URL) -> PullRequestAddress? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let host = url.host(), parts.count >= 4, parts[2] == "pull", Int(parts[3]) != nil else { return nil }
        return PullRequestAddress(host: host, owner: parts[0], name: parts[1])
    }

    static let reviewThreadsQuery = """
        query($owner:String!,$name:String!,$number:Int!,$after:String){repository(owner:$owner,name:$name){pullRequest(number:$number){\
        reviewThreads(first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{id isResolved isOutdated path line originalLine \
        comments(first:20){nodes{author{login} body url createdAt}}}}}}}
        """

    private struct ThreadsResponse: Decodable {
        struct Data: Decodable { var repository: Repository? }
        struct Repository: Decodable { var pullRequest: PullRequest? }
        struct PullRequest: Decodable { var reviewThreads: Nodes<Thread> }
        struct Nodes<Node: Decodable>: Decodable {
            var nodes: [Node?]?
            var pageInfo: PageInfo?
        }
        struct PageInfo: Decodable {
            var hasNextPage: Bool?
            var endCursor: String?
        }
        struct Thread: Decodable {
            var id: String?
            var isResolved: Bool
            var isOutdated: Bool
            var path: String
            var line: Int?
            var originalLine: Int?
            var comments: Nodes<Comment>?
        }
        struct Comment: Decodable {
            struct Author: Decodable { var login: String? }
            var author: Author?
            var body: String?
            var url: String?
            var createdAt: String?
        }
        var data: Data?
    }

    /// Decodes the answer to `reviewThreadsQuery`, keeping the threads still waiting on the author.
    /// `next` is where the next page begins, nil on the last one.
    static func unresolvedReviewThreads(_ json: Data) throws -> (threads: [ReviewThread], next: String?) {
        let response: ThreadsResponse
        do {
            response = try JSONDecoder().decode(ThreadsResponse.self, from: json)
        } catch {
            throw GitError(message: String(localized: "Unexpected output from gh: \(error.localizedDescription)"))
        }
        guard let pullRequest = response.data?.repository?.pullRequest else {
            throw GitError(message: String(localized: "gh did not return the pull request's review threads"))
        }
        let dates = ISO8601DateFormatter()
        let threads = (pullRequest.reviewThreads.nodes ?? []).compactMap { $0 }.filter { !$0.isResolved }.map { thread in
            ReviewThread(
                id: thread.id ?? "", path: thread.path, line: thread.line ?? thread.originalLine, isOutdated: thread.isOutdated,
                comments: (thread.comments?.nodes ?? []).compactMap { $0 }.map { comment in
                    ReviewThread.Comment(
                        // GitHub reports a deleted account as no author at all and shows it as "ghost".
                        author: comment.author?.login ?? "ghost", body: comment.body ?? "",
                        url: comment.url.flatMap(URL.init(string:)), createdAt: comment.createdAt.flatMap(dates.date(from:))
                    )
                }
            )
        }
        let page = pullRequest.reviewThreads.pageInfo
        return (threads, page?.hasNextPage == true ? page?.endCursor : nil)
    }

    static let resolveThreadMutation = "mutation($id:ID!){resolveReviewThread(input:{threadId:$id}){thread{id isResolved}}}"

    /// The `gh` arguments that resolve `thread`. Throws for a thread without an id, which GitHub
    /// would answer with an error anyway, and for a pull request whose host cannot be read.
    static func resolveThreadArguments(_ thread: ReviewThread, of request: GitPullRequest) throws -> [String] {
        guard !thread.id.isEmpty else {
            throw GitError(message: String(localized: "GitHub didn't give this review thread an id, so it can't be resolved from here."))
        }
        guard let address = pullRequestAddress(request.url) else {
            throw GitError(message: String(localized: "Not a GitHub pull request address: \(request.url.absoluteString)"))
        }
        return [
            "api", "graphql", "--hostname", address.host,
            "-f", "query=\(resolveThreadMutation)", "-f", "id=\(thread.id)",
        ]
    }

    private struct ResolveResponse: Decodable {
        struct Data: Decodable { var resolveReviewThread: Payload? }
        struct Payload: Decodable { var thread: Thread? }
        struct Thread: Decodable { var isResolved: Bool? }
        var data: Data?
    }

    /// Checks the answer to `resolveThreadMutation`. Only an explicit true counts: the caller has
    /// already hidden the thread, and an answer of any other shape would leave it hidden while it
    /// is still open on GitHub.
    static func confirmResolved(_ json: Data) throws {
        let response = try? JSONDecoder().decode(ResolveResponse.self, from: json)
        guard response?.data?.resolveReviewThread?.thread?.isResolved == true else {
            throw GitError(message: String(localized: "GitHub didn't confirm that the review thread was resolved."))
        }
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
