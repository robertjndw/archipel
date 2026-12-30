import Foundation

/// A remote as the repository has it configured.
struct GitConfiguredRemote: Equatable, Sendable {
    var name: String
    /// Where a push goes, with the user's `insteadOf` rules applied. Nil for a remote without an address.
    var pushURL: String?
}

extension GitParser {
    /// Parses `git remote -v`: `origin<tab>address (fetch)`, then the same with `(push)`.
    static func remotes(_ output: String) -> [GitConfiguredRemote] {
        var remotes: [GitConfiguredRemote] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(columns[0])
            if remotes.last?.name != name { remotes.append(GitConfiguredRemote(name: name)) }
            // With several addresses the first one stands for the remote.
            if columns.count == 2, columns[1].hasSuffix(" (push)"), remotes[remotes.count - 1].pushURL == nil {
                remotes[remotes.count - 1].pushURL = String(columns[1].dropLast(" (push)".count))
            }
        }
        return remotes
    }

    /// `main` from `refs/remotes/origin/main`, which is what `origin/HEAD` stands for.
    static func defaultBranch(_ symbolicRef: String) -> String? {
        let ref = symbolicRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "refs/remotes/origin/"
        return ref.hasPrefix(prefix) && ref.count > prefix.count ? String(ref.dropFirst(prefix.count)) : nil
    }
}

extension GitClient {
    /// Throws when git can't be asked, which says nothing about the remotes.
    func configuredRemotes(in folder: URL) async throws -> [GitConfiguredRemote] {
        GitParser.remotes(try await run(["remote", "-v"], in: folder, reach: .anyMachine))
    }

    /// The branch `origin/HEAD` stands for. Nil when the clone doesn't know.
    func originDefaultBranch(in folder: URL) async -> String? {
        (try? await run(["symbolic-ref", "-q", "refs/remotes/origin/HEAD"], in: folder, reach: .anyMachine)).flatMap(GitParser.defaultBranch)
    }
}
