import Foundation
import RemoteFolderKit

/// What stands between a branch and the base of its change request, as git sees it in a checkout.
public struct BranchConflicts: Equatable, Sendable {
    public var remote: String
    /// The base branch, without the remote.
    public var branch: String
    /// Paths that conflict, relative to the repository's top. Empty when the checkout merges cleanly.
    public var files: [String]
    /// False when the base branch could not be fetched first, so `files` may be about an older one.
    public var isCurrent: Bool

    public init(remote: String, branch: String, files: [String], isCurrent: Bool = true) {
        self.remote = remote
        self.branch = branch
        self.files = files
        self.isCurrent = isCurrent
    }

    /// The remote-tracking branch, such as `origin/main`.
    public var ref: String { "\(remote)/\(branch)" }
}

extension GitClient {
    /// A dead connection should not hold up the prompt the user is waiting for.
    static let conflictFetchTimeout = Duration.seconds(20)

    /// The files that conflict when `branch` of the base remote is merged into what is checked
    /// out, after fetching that branch. Hosts say that a change request conflicts but not where,
    /// and their answer is about the pushed head, so this is the checkout's own answer: commits not
    /// pushed yet count, which is what an agent working here will meet.
    ///
    /// On another machine the fetch may fail, as its address may not be approved. The answer is then
    /// about the base branch as the repository there last saw it.
    public func conflicts(withBase branch: String, in folder: URL) async throws -> BranchConflicts {
        try await conflicts(withBase: branch, in: folder, fetchTimeout: Self.conflictFetchTimeout)
    }

    func conflicts(withBase branch: String, in folder: URL, fetchTimeout: Duration) async throws -> BranchConflicts {
        guard let remote = await baseRemote(in: folder) else {
            throw GitError(message: String(localized: "This repository has no remote to fetch \(branch) from."))
        }
        var isCurrent = true
        do {
            try await fetch(branch: branch, from: remote, in: folder, timeout: fetchTimeout)
        } catch where folder.isRemote && !(error is CancellationError) {
            isCurrent = false
        }
        let files = try await conflictingFiles(merging: "refs/remotes/\(remote)/\(branch)", in: folder)
        return BranchConflicts(remote: remote, branch: branch, files: files, isCurrent: isCurrent)
    }

    /// The files that conflict when `ref` is merged into HEAD. Nothing is checked out, staged or
    /// committed: git merges in memory, so this is safe while an agent works in the folder.
    public func conflictingFiles(merging ref: String, in folder: URL) async throws -> [String] {
        let arguments = ["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", "HEAD", ref]
        let result = try await GitProcess.run(arguments, in: folder, readOnly: true, reach: .anyMachine)
        // Git before 2.38 prints its usage, which explains nothing.
        if folder.isRemote, result.status == 129 {
            throw GitError(message: String(localized: "Git on the machine is too old to look for conflicts. It takes version 2.38 or newer."))
        }
        guard let files = Self.conflictingFiles(status: result.status, output: result.stdout) else {
            throw GitError(command: "git merge-tree", output: result)
        }
        return files
    }

    /// Reads `git merge-tree --write-tree --name-only -z`: the merged tree's id, then the paths
    /// that conflict. Nil when git did not merge at all. The exit status alone can't tell, since
    /// git also exits with 1 for a ref it does not know.
    static func conflictingFiles(status: Int32, output: String) -> [String]? {
        var fields = output.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        guard let tree = fields.first, tree.count >= 40, tree.allSatisfy(\.isHexDigit) else { return nil }
        fields.removeFirst()
        switch status {
        case 0: return []
        case 1:
            // A path is listed once per conflict stage.
            var seen = Set<String>()
            return fields.filter { seen.insert($0).inserted }
        default: return nil
        }
    }

    /// The remote that holds a change request's base branch. `gh` marks it when it was told which
    /// repository to work against. Without that, a remote called `upstream` is by convention the
    /// repository a fork sends its pull requests to, and otherwise it is `origin`.
    func baseRemote(in folder: URL) async -> String? {
        let remotes = await remoteNames(in: folder)
        let resolved = (try? await run(["config", "--get-regexp", #"^remote\..*\.gh-resolved$"#], in: folder, acceptedExitCodes: [0, 1], reach: .anyMachine)) ?? ""
        return Self.baseRemote(among: remotes, ghResolved: resolved)
    }

    static func baseRemote(among remotes: [String], ghResolved: String = "") -> String? {
        for line in ghResolved.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[1] == "base", parts[0].hasPrefix("remote."), parts[0].hasSuffix(".gh-resolved") else { continue }
            let name = String(parts[0].dropFirst("remote.".count).dropLast(".gh-resolved".count))
            if remotes.contains(name) { return name }
        }
        return ["upstream", "origin"].first(where: remotes.contains) ?? remotes.first
    }
}
