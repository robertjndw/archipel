import Foundation

/// Where a project's issues come from. Each tracker gets one adapter, usually around its command
/// line tool. To add a tracker, write an adapter and pick it in `IssueSources`.
///
/// Errors thrown are `IssueSourceError`, except `CancellationError`, which passes through as is.
public protocol IssueSource: Sendable {
    /// The tracker's name for texts such as "Issues from …".
    var platformName: String { get }

    /// Open issues of the repository in `folder`, most recently updated first, without bodies.
    func issues(in folder: URL) async throws -> [Issue]

    /// One issue with its current body, open or closed.
    func issue(_ id: Issue.ID, in folder: URL) async throws -> Issue

    /// The issue someone means by what they typed into a search field, or nil when it does not
    /// clearly name one. `origin` is the project's origin URL, which a link must belong to.
    func issueID(fromTyped text: String, origin: String?) -> Issue.ID?

    /// A shell command an agent can run to read the whole issue, or nil when there is none.
    func readMoreCommand(for id: Issue.ID) -> String?
}

/// Why issues could not be read. The help texts come from the adapter, since only it knows its
/// tool, and are complete sentences ready to show.
public enum IssueSourceError: LocalizedError, Equatable, Sendable {
    /// The tracker's tool is not installed.
    case toolMissing(help: String)
    /// The tool is installed but has no account to ask with.
    case signedOut(help: String)
    /// The repository is not one this tracker knows, or it has issues turned off.
    case unsupportedRepository(help: String)
    /// The repository is on another machine, and this Mac has not been allowed yet to sign in where it says
    /// that its remote is.
    case addressNotApproved(GitRelayApproval)
    /// Anything else, with the message to show.
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case let .addressNotApproved(approval): GitRelayError.addressNotApproved(approval).errorDescription
        case let .toolMissing(help), let .signedOut(help), let .unsupportedRepository(help), let .failed(help): help
        }
    }
}
