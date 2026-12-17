import Foundation

public enum IssueSources {
    /// Picks the tracker for a project. There is only GitHub so far, and gh itself decides whether
    /// it knows the origin's host, so GitHub Enterprise works without being listed here.
    ///
    /// `searchPATH` is only asked for once a tool has to run: it can come from a login shell that is
    /// slow to answer, and recognising a typed issue must not wait for that.
    public static func source(forOrigin origin: String?, searchPATH: @escaping @Sendable () async -> String) -> any IssueSource {
        GitHubIssueSource(searchPATH: searchPATH)
    }
}
